#!/usr/bin/perl

# What upgrade() does to a configuration somebody typed or pasted in

use Modern::Perl;
use utf8;

use Test::More tests => 10;
use Test::MockModule;

use CGI;
use Encode qw(encode);

use Koha::Database;
use Koha::Encryption;
use Koha::File::Transport;
use Koha::File::Transports;

use Koha::Plugin::Com::ByWaterSolutions::PatronsImporterAdvanced;

use t::lib::Mocks;

binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);

my $class  = 'Koha::Plugin::Com::ByWaterSolutions::PatronsImporterAdvanced';
my $schema = Koha::Database->new->schema;

# Storing a transport queues a connection test, which needs the message broker
my $test_transport = Test::MockModule->new('Koha::BackgroundJob::TestTransport');
$test_transport->mock( enqueue => sub { return 1 } );

subtest 'comments, order, quoting and line endings survive the upgrade' => sub {
    plan tests => 3;
    $schema->storage->txn_begin;
    my $plugin = _plugin();

    my $before = <<'YAML';
---
# Nightly student load - ask IT before changing
- name: Students
  run_on_dow: 1,2,3,4,5
  sftp:
    host: sftp.example.org
    username: koha
    password: example-password
    # where the SIS drops it
    directory: /incoming
    filename: "students.csv" # exported at 2am
  parameters:
    matchpoint: cardnumber
  columns:
    - output: cardnumber   # padded barcode
      input: Id

# - name: Staff   (parked until spring)
#   sftp:
#     host: sftp.example.org
YAML
    $plugin->save_configuration( $before =~ s/\n/\r\n/gr );

    ok( $plugin->upgrade, 'upgrade succeeds' );

    my $id = $plugin->get_configuration->[0]->{file_transport_id};
    my $expected = <<"YAML";
---
# Nightly student load - ask IT before changing
- name: Students
  run_on_dow: 1,2,3,4,5
  file_transport_id: $id
  # where the SIS drops it
  filename: "students.csv" # exported at 2am
  parameters:
    matchpoint: cardnumber
  columns:
    - output: cardnumber   # padded barcode
      input: Id

# - name: Staff   (parked until spring)
#   sftp:
#     host: sftp.example.org
YAML
    is( $plugin->_configuration_text, $expected =~ s/\n/\r\n/gr, 'only the sftp block was rewritten' );
    is( Koha::File::Transports->find($id)->download_directory, '/incoming/', 'the directory moved to the transport' );

    $schema->storage->txn_rollback;
};

subtest 'non-ASCII text is read, shown and migrated unchanged' => sub {
    plan tests => 5;
    $schema->storage->txn_begin;
    my $plugin = _plugin();

    my $yaml = <<'YAML';
---
# Zürich – Süd
- name: Schüler – Süd
  local:
    directory: /tmp
    filename: a.csv
  columns:
    - output: city
      static: "Zürich"
YAML
    $plugin->save_configuration($yaml);
    is( $plugin->_configuration_text, $yaml, 'the saved text reads back as typed' );
    is( $plugin->get_configuration->[0]->{columns}->[0]->{static}, 'Zürich', 'values are not double encoded' );

    ok( $plugin->upgrade, 'upgrade succeeds' );
    my $jobs = $plugin->get_configuration;
    is( $jobs->[0]->{name}, 'Schüler – Süd', 'job name intact after the upgrade' );
    like( $plugin->_configuration_text, qr/^# Zürich – Süd$/m, 'comment intact after the upgrade' );

    $schema->storage->txn_rollback;
};

subtest 'a configuration stored as latin-1 by an older version is still readable' => sub {
    plan tests => 1;
    $schema->storage->txn_begin;
    my $plugin = _plugin();

    my $latin1 = encode( 'ISO-8859-1', "- name: S\x{fc}d\n" );
    $plugin->store_data( { configuration => Koha::Encryption->new->encrypt_hex($latin1) } );
    is( $plugin->get_configuration->[0]->{name}, 'Süd' );

    $schema->storage->txn_rollback;
};

subtest 'a templated sftp directory becomes the job path' => sub {
    plan tests => 3;
    $schema->storage->txn_begin;
    my $plugin = _plugin();

    # sftp is also the first key, so it shares a line with the list dash
    $plugin->save_configuration(<<'YAML');
- sftp:
    host: sftp.example.org
    username: koha
    password: example-password
    directory: "in/[% USE date %][% date.format(date.now, '%Y') %]"
    filename: students.csv
  name: Students
YAML
    ok( $plugin->upgrade, 'upgrade succeeds' );
    my $job = $plugin->get_configuration->[0];
    is( $job->{path}, "in/[% USE date %][% date.format(date.now, '%Y') %]", 'kept as the job path, which is rendered' );
    ok( !Koha::File::Transports->find( $job->{file_transport_id} )->download_directory, 'not stored unrendered' );

    $schema->storage->txn_rollback;
};

subtest 'long job names are truncated and numbered' => sub {
    plan tests => 4;
    $schema->storage->txn_begin;
    my $plugin = _plugin();

    my $name = 'Elementary and Middle School students - nightly SIS export';
    $plugin->save_configuration( join q{}, map { "- name: \"$name\"\n  local:\n    directory: /tmp\n    filename: $_.csv\n" } 1 .. 3 );

    ok( $plugin->upgrade, 'upgrade succeeds' );
    my @names = map { Koha::File::Transports->find( $_->{file_transport_id} )->name } @{ $plugin->get_configuration };
    my $full = "PatronsImporterAdvanced: $name";
    is( $names[0], substr( $full, 0, 80 ), 'truncated to the column width' );
    is( $names[1], substr( $full, 0, 78 ) . '_1', 'first duplicate numbered' );
    is( $names[2], substr( $full, 0, 78 ) . '_2', 'second duplicate numbered' );

    $schema->storage->txn_rollback;
};

subtest 'the old configuration is kept and shown on the configure page' => sub {
    plan tests => 4;
    $schema->storage->txn_begin;
    my $plugin = _plugin();

    my $before = "# keep me: Süd\n- name: A\n  local:\n    directory: /tmp\n    filename: a.csv\n";
    $plugin->save_configuration($before);
    $plugin->upgrade;

    my $backups = $plugin->_configuration_backups;
    is( scalar @$backups, 1, 'one backup' );
    is( $backups->[0]->{configuration}, $before, 'holding the configuration as it was' );

    $plugin->upgrade;
    $plugin->upgrade;
    is( scalar @{ $plugin->_configuration_backups }, 2, 'each distinct configuration is kept once' );

    like( _render($plugin), qr/# keep me: S(?:ü|&uuml;)d/, 'the backup is on the configure page' );

    $schema->storage->txn_rollback;
};

subtest 'a configuration that cannot be rewritten safely is left alone' => sub {
    plan tests => 2;

    my %cannot = (
        'two YAML documents' =>
          "---\n- name: A\n  local:\n    directory: /tmp\n    filename: a.csv\n---\n- name: B\n  local:\n    directory: /tmp\n    filename: b.csv\n",
        'flow style' => "- name: A\n  local: { directory: /tmp, filename: a.csv }\n",
    );

    for my $case ( sort keys %cannot ) {
        subtest $case => sub {
            plan tests => 5;
            $schema->storage->txn_begin;
            my $plugin = _plugin();

            $plugin->save_configuration( $cannot{$case} );
            ok( !$plugin->upgrade, 'upgrade reports failure, so Koha tries again later' );
            is( $plugin->_configuration_text, $cannot{$case}, 'configuration untouched' );
            is( Koha::File::Transports->search->count, 0, 'no transports created' );
            like(
                $plugin->retrieve_data('migration_problem'),
                $case eq 'flow style' ? qr/job 'A' has a local block/ : qr/more than one YAML document/,
                'the reason is recorded'
            );
            like( _render($plugin), qr/could not be upgraded/, 'and shown on the configure page' );

            $schema->storage->txn_rollback;
        };
    }
};

subtest 'an existing transport with a directory is not imposed on a job without one' => sub {
    plan tests => 2;
    $schema->storage->txn_begin;
    my $plugin = _plugin();

    my $existing = Koha::File::Transport->new(
        {
            name               => 'Someone else\'s',
            transport          => 'sftp',
            host               => 'sftp.example.org',
            port               => 22,
            user_name          => 'koha',
            password           => 'example-password',
            auth_mode          => 'password',
            download_directory => '/elsewhere',
        }
    )->store;

    $plugin->save_configuration(
        "- name: A\n  sftp:\n    host: sftp.example.org\n    username: koha\n    password: example-password\n    filename: a.csv\n"
    );
    ok( $plugin->upgrade, 'upgrade succeeds' );
    isnt( $plugin->get_configuration->[0]->{file_transport_id}, $existing->id, 'a separate transport is used' );

    $schema->storage->txn_rollback;
};

subtest 'jobs sharing a connection, only one with a directory' => sub {
    plan tests => 4;
    $schema->storage->txn_begin;
    my $plugin = _plugin();

    my $connection = "  sftp:\n    host: sftp.example.org\n    username: koha\n    password: example-password\n";
    $plugin->save_configuration(
        "- name: A\n$connection    directory: /a\n    filename: a.csv\n- name: B\n$connection    filename: b.csv\n");
    ok( $plugin->upgrade, 'upgrade succeeds' );
    my $jobs = $plugin->get_configuration;
    ok( !Koha::File::Transports->find( $jobs->[0]->{file_transport_id} )->download_directory, 'not on the transport' );
    is( $jobs->[0]->{path}, '/a', 'the job with a directory keeps it' );
    ok( !exists $jobs->[1]->{path}, 'the other one does not inherit it' );

    $schema->storage->txn_rollback;
};

subtest 'a successful upgrade clears an earlier problem' => sub {
    plan tests => 2;
    $schema->storage->txn_begin;
    my $plugin = _plugin();

    $plugin->save_configuration("- name: A\n  local: { directory: /tmp, filename: a.csv }\n");
    $plugin->upgrade;
    $plugin->save_configuration("- name: A\n  local:\n    directory: /tmp\n    filename: a.csv\n");
    ok( $plugin->upgrade, 'upgrade succeeds once the configuration is fixed' );
    ok( !$plugin->retrieve_data('migration_problem'), 'the problem is cleared' );

    $schema->storage->txn_rollback;
};

sub _plugin {
    my $plugin = $class->new( { enable_plugins => 1 } );

    # Start from nothing, whatever the database already holds
    $schema->resultset('PluginData')->search(
        { plugin_class => $class, plugin_key => { -in => [qw(configuration migration_problem)] } } )->delete;
    $schema->resultset('PluginData')->search(
        { plugin_class => $class, plugin_key => { -like => 'configuration_backup_%' } } )->delete;
    Koha::File::Transports->search->delete;

    return $plugin;
}

sub _render {
    my ($plugin) = @_;

    t::lib::Mocks::mock_userenv();
    t::lib::Mocks::mock_preference( 'SessionStorage', 'tmp' );
    $plugin->{cgi} = CGI->new( { method => 'configure' } );

    my $output = q{};
    {
        local *STDOUT;
        open( STDOUT, '>:encoding(UTF-8)', \$output ) or die $!;
        $plugin->configure();
        close STDOUT;
    }
    return Encode::decode( 'UTF-8', $output );
}
