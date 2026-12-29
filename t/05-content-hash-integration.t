#!/usr/bin/perl

use Modern::Perl;

use Test::More tests => 2;
use Test::MockModule;

use File::Temp qw(tempdir);
use YAML::XS   qw(Dump);

use Koha::Database;
use Koha::Encryption;
use t::lib::TestBuilder;

use Koha::Plugin::Com::ByWaterSolutions::PatronsImporterAdvanced;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

my @import_calls;
my $invalid = 0;
my $mock_import = Test::MockModule->new('Koha::Patrons::Import');
$mock_import->mock(
    'import_patrons',
    sub {
        push @import_calls, 1;
        return { feedback => [], errors => [], imported => 1, overwritten => 0, already_in_db => 0, invalid => $invalid };
    }
);

subtest 'unchanged file content is skipped on a second run, changed content is re-imported' => sub {
    plan tests => 3;

    $schema->storage->txn_begin;

    my $remote_dir = tempdir( CLEANUP => 1 );
    open my $fh, '>', "$remote_dir/patrons.csv" or die $!;
    print $fh "cardnumber,surname\n1234,Smith\n";
    close $fh;

    my $transport = $builder->build_object(
        {
            class => 'Koha::File::Transports',
            value => {
                transport => 'local', download_directory => $remote_dir, upload_directory => '',
                host => '', port => 22, user_name => undef, password => undef, key_file => undef, passive => 1,
            },
        }
    );

    my $plugin = Koha::Plugin::Com::ByWaterSolutions::PatronsImporterAdvanced->new( { enable_plugins => 1 } );
    $plugin->store_data(
        {
            configuration => Koha::Encryption->new->encrypt_hex(
                Dump(
                    [
                        {
                            name              => 'Frequent job',
                            file_transport_id => $transport->id,
                            filename          => 'patrons.csv',
                            parameters        => { matchpoint => 'cardnumber' },
                            columns           => [
                                { output => 'cardnumber', input => 'cardnumber' },
                                { output => 'surname',    input => 'surname' },
                            ],
                        },
                    ]
                )
            ),
        }
    );

    @import_calls = ();
    $plugin->cronjob_nightly();
    is( scalar @import_calls, 1, 'first run imports' );

    # Same content, simulating a second cron tick minutes later with no new file yet.
    @import_calls = ();
    $plugin->cronjob_nightly();
    is( scalar @import_calls, 0, 'second run with unchanged content is skipped' );

    # File updated with new content, simulating a new export landing.
    open my $fh2, '>', "$remote_dir/patrons.csv" or die $!;
    print $fh2 "cardnumber,surname\n5678,Jones\n";
    close $fh2;

    @import_calls = ();
    $plugin->cronjob_nightly();
    is( scalar @import_calls, 1, 'third run with changed content imports again' );

    $schema->storage->txn_rollback;
};

subtest 'a run that did not import everything is not remembered' => sub {
    plan tests => 6;

    $schema->storage->txn_begin;

    my $directory = tempdir( CLEANUP => 1 );
    open my $fh, '>', "$directory/patrons.csv" or die $!;
    print $fh "cardnumber,surname\n1234,Smith\n";
    close $fh;

    my $transport = $builder->build_object(
        {
            class => 'Koha::File::Transports',
            value => {
                transport => 'local', download_directory => "$directory/", upload_directory => '',
                host => '', port => 22, user_name => undef, password => undef, key_file => undef, passive => 1,
            },
        }
    );

    my $plugin = Koha::Plugin::Com::ByWaterSolutions::PatronsImporterAdvanced->new( { enable_plugins => 1 } );
    $plugin->store_data( { import_log => undef } );

    my %job = (
        name              => 'Retried job',
        file_transport_id => $transport->id,
        filename          => 'patrons.csv',
        parameters        => { matchpoint => 'cardnumber', dry_run => 1 },
        columns           => [ { output => 'cardnumber', input => 'cardnumber' } ],
    );
    my $runs = sub {
        $plugin->save_configuration( Dump( [ \%job ] ) );
        @import_calls = ();
        $plugin->cronjob_nightly();
        return scalar @import_calls;
    };

    $runs->();
    $job{parameters}->{dry_run} = 0;
    is( $runs->(), 1, 'the real run goes ahead after a dry run' );
    is( $runs->(), 0, 'and is then remembered' );

    $job{columns} = [ { output => 'surname', input => 'surname' } ];
    is( $runs->(), 1, 'changed job settings import the same file again' );

    $invalid = 1;
    $job{parameters}->{overwrite_cardnumber} = 1;
    is( $runs->(), 1, 'a run with invalid rows' );
    is( $runs->(), 1, 'is tried again' );

    $invalid = 0;
    delete $job{parameters}->{overwrite_cardnumber};
    is( $runs->(), 1, 'going back to the earlier settings is not mistaken for already imported' );

    $schema->storage->txn_rollback;
};
