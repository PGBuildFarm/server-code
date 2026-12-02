#!/usr/bin/perl

=comment

Copyright (c) 2003-2022, Andrew Dunstan

See accompanying License file for license details

=cut

# Show which farm members run each optional buildfarm module and each
# PG_TEST_EXTRA test suite, per branch, based on the config each member
# reported with its latest run on that branch in the last 30 days.

use strict;
use warnings;

BEGIN
{
	$ENV{BFConfDir} ||= $ENV{BFCONFDIR};
	$ENV{BFCONFDIR} ||= $ENV{BFConfDir};
}
use lib "$ENV{BFConfDir}/perl5";
use BFUtils;
use BFCoverage qw(coverage_data);

use DBI;
use Template;
use CGI;

use vars qw($dbhost $dbname $dbuser $dbpass $dbport $template_dir
  $ignore_branches_of_interest $local_git_clone $email_only);

setup_die_handler();

require "$ENV{BFConfDir}/BuildFarmWeb.pl";

check_email_only();

my $query = CGI->new;

my $dsn = "dbi:Pg:dbname=$dbname";
$dsn .= ";host=$dbhost" if $dbhost;
$dsn .= ";port=$dbport" if $dbport;

my $db = DBI->connect($dsn, $dbuser, $dbpass, { pg_expand_array => 0 })
  or die "database connection failed: $DBI::errstr";

my @branches_of_interest;
if (!$ignore_branches_of_interest)
{
	open(my $brhandle, "<", "../htdocs/branches_of_interest.txt")
	  || die "opening branches_of_interest.txt: $!";
	@branches_of_interest = <$brhandle>;
	close($brhandle);
	chomp(@branches_of_interest);
}

my $cov = coverage_data(
	$db,
	(@branches_of_interest ? (branches => \@branches_of_interest) : ()),
	local_git_clone => $local_git_clone
);

$db->disconnect;

my @branches   = @{ $cov->{branches} };
my %documented = %{ $cov->{documented} };
my %extras     = %{ $cov->{test_extra} };
my %modules    = %{ $cov->{modules} };

# Show every documented suite, so we can see ones nobody runs at all
foreach my $doc (values %documented)
{
	$extras{$_} ||= {} foreach keys %$doc;
}

my $extra_rows = [];
foreach my $extra (sort keys %extras)
{
	my $undocumented = 1;
	my @cells;
	foreach my $branch (@branches)
	{
		my $doc     = $documented{$branch};
		my $members = $extras{$extra}->{$branch};

		# show who uses it even if it isn't documented on the branch
		my $applies = !$doc || $doc->{$extra} || $members;
		$undocumented = 0 if $doc && $doc->{$extra};
		push @cells,
		  {
			applies => $applies,
			members => $members || [],
		  };
	}
	$undocumented = 0 unless %documented;
	push @$extra_rows,
	  { name => $extra, undocumented => $undocumented, cells => \@cells };
}

my $module_rows = [];
foreach my $mod (sort { lc($a) cmp lc($b) } keys %modules)
{
	my @cells =
	  map { { applies => 1, members => $modules{$mod}->{$_} || [] } } @branches;
	push @$module_rows, { name => $mod, cells => \@cells };
}

my $template_opts =
  { INCLUDE_PATH => $template_dir, VARIABLES => { livery => livery() } };
my $template = Template->new($template_opts);

print "Content-Type: text/html\n\n";

$template->process(
	'coverage.tt',
	{
		branches    => [ map { $_ eq 'HEAD' ? 'master' : $_ } @branches ],
		animals     => [ map { $cov->{members_reporting}->{$_} } @branches ],
		extra_rows  => $extra_rows,
		module_rows => $module_rows,
	}
);

exit;
