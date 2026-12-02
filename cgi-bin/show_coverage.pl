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

# dashboard_mat already holds the latest run of each approved member on
# each branch reported on in the last 30 days.
my $statement = q{

  select d.sysname, d.branch, d.stage, d.snapshot, b.frozen_conf
  from dashboard_mat d
       join build_status_raw b using (sysname, snapshot)

};

my %branches;
my %animals;    # branch => count of members reporting
my %modules;    # module => branch => [ member, ... ]
my %extras;     # test suite => branch => [ member, ... ]

my $sth = $db->prepare($statement);
$sth->execute();
while (my $row = $sth->fetchrow_hashref)
{
	my $branch = $row->{branch};
	next
	  if (@branches_of_interest
		&& !(grep { $_ eq $branch } @branches_of_interest));

	my $conf   = thaw_frozen_conf($row->{frozen_conf});
	my $member = {
		sysname  => $row->{sysname},
		stage    => $row->{stage},
		snapshot => $row->{snapshot},
	};

	$branches{$branch} = 1;
	$animals{$branch}++;

	my @mods = ref $conf->{modules} eq 'ARRAY' ? @{ $conf->{modules} } : ();

	# the client skips TestDecoding, it's now redundant
	my %seen;
	foreach my $mod (grep { $_ ne 'TestDecoding' && !$seen{$_}++ } @mods)
	{
		push @{ $modules{$mod}->{$branch} }, $member;
	}

	%seen = ();
	foreach my $extra (grep { !$seen{$_}++ } test_extra($conf))
	{
		push @{ $extras{$extra}->{$branch} }, $member;
	}
}
$sth->finish;

$db->disconnect;

my @branches = sort branch_order keys %branches;

# The documented PG_TEST_EXTRA values for each branch, so we can tell a gap in
# coverage apart from a suite that doesn't exist on that branch, and show
# suites nobody runs at all.
my %documented;
foreach my $branch (@branches)
{
	my @known = documented_test_extra($branch);
	next unless @known;
	$documented{$branch} = { map { $_ => 1 } @known };
	$extras{$_} ||= {} foreach @known;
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
			members => sort_members($members),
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
	  map { { applies => 1, members => sort_members($modules{$mod}->{$_}) } }
	  @branches;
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
		animals     => [ map { $animals{$_} } @branches ],
		extra_rows  => $extra_rows,
		module_rows => $module_rows,
	}
);

exit;

# HEAD first, then stable branches newest first, then anything else
sub branch_order
{
	my ($va) = $a =~ /^REL_?(\d+(?:_\d+)?)/;
	my ($vb) = $b =~ /^REL_?(\d+(?:_\d+)?)/;
	return
		 ($b eq 'HEAD') <=> ($a eq 'HEAD')
	  || defined($vb)   <=> defined($va)
	  || (defined $va && version_cmp($vb, $va))
	  || $a cmp $b;
}

sub version_cmp
{
	my ($x, $y) = @_;
	my @x = split(/_/, $x);
	my @y = split(/_/, $y);
	return $x[0] <=> $y[0] || ($x[1] // 0) <=> ($y[1] // 0);
}

sub sort_members
{
	my $members = shift || [];
	my @sorted  = sort { lc($a->{sysname}) cmp lc($b->{sysname}) } @$members;
	return \@sorted;
}

# Work out the PG_TEST_EXTRA setting the member's tests ran with, following
# the client's rules: a setting in the environment overrides the one given
# at configure / meson setup time, and the last setup time setting wins.
sub test_extra
{
	my $conf = shift;

	my $extra =
	  ref $conf->{build_env} eq 'HASH'
	  ? $conf->{build_env}->{PG_TEST_EXTRA}
	  : undef;

	if (!defined $extra)
	{
		my @opts;
		if ($conf->{using_meson})
		{
			push @opts,
			  map { /^-DPG_TEST_EXTRA=(.*)/s ? $1 : () }
			  @{ $conf->{meson_opts} }
			  if ref $conf->{meson_opts} eq 'ARRAY';
		}
		elsif (ref $conf->{config_opts} eq 'ARRAY')
		{
			push @opts,
			  map { /^PG_TEST_EXTRA=(.*)/s ? $1 : () }
			  @{ $conf->{config_opts} };
		}
		($extra = $opts[-1]) =~ s/^(["'])(.*)\1$/$2/s if @opts;
	}

	return () unless defined $extra;
	return grep { length } split(/\s+/, $extra);
}

# Get the PG_TEST_EXTRA values documented in regress.sgml on the branch, from
# our local clone of the repo. Returns an empty list if we can't tell.
sub documented_test_extra
{
	my $branch = shift;

	return () unless $local_git_clone && -d $local_git_clone;
	return () unless $branch =~ /^[A-Za-z0-9_.-]+$/;

	my $ref = $branch eq 'HEAD' ? 'master' : $branch;

	local $ENV{GIT_DIR} = $local_git_clone;

	# a missing ref isn't worth cluttering the server log
	open(my $olderr, ">&", \*STDERR)    || return ();
	open(STDERR,     ">",  "/dev/null") || return ();
	my $ok =
	  open(my $git, "-|", "git", "show", "$ref:doc/src/sgml/regress.sgml");
	open(STDERR, ">&", $olderr) || die "restoring STDERR: $!";
	return () unless $ok;
	my @lines = <$git>;
	close($git) || return ();

	# the values are the terms of the variablelist following the first
	# mention of PG_TEST_EXTRA
	my (@known, $found);
	foreach (@lines)
	{
		$found = 1 if /PG_TEST_EXTRA/;
		next unless $found;
		last if m{</variablelist>};
		push @known, m{<term><literal>(\w+)</literal></term>};
	}
	return @known;
}
