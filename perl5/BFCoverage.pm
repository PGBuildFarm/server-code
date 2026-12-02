package BFCoverage;

=comment

Copyright (c) 2003-2026, Andrew Dunstan

See accompanying License file for license details

=cut

# Which farm members run each optional buildfarm module and each
# PG_TEST_EXTRA test suite, per branch, based on the config each member
# reported with its latest run on that branch in the last 30 days. Shared by
# show_coverage.pl and the coverage resource of bfapi.pl.

use strict;
use warnings;

use Exporter qw(import);
use BFUtils;

our @EXPORT_OK = qw(coverage_data);

# Gather the coverage data. $db is a connection made with
# pg_expand_array => 0. Options:
#   branches        => arrayref of branches to restrict to (internal names)
#   local_git_clone => repo to read each branch's documented PG_TEST_EXTRA
#                      values from
# Returns a hashref:
#   branches          => [ branch, ... ] HEAD first, then newest first
#   members_reporting => { branch => count }
#   test_extra        => { suite => { branch => [ member, ... ] } }
#   modules           => { module => { branch => [ member, ... ] } }
#   documented        => { branch => { suite => 1 } } for each branch whose
#                        documented values could be read
# where each member is { sysname, stage, snapshot } and member lists are
# sorted by name. Branches are reported by their internal name (HEAD).
sub coverage_data
{
	my ($db, %opts) = @_;

	my %wanted;
	%wanted = map { $_ => 1 } @{ $opts{branches} } if $opts{branches};

	# dashboard_mat already holds the latest run of each approved member on
	# each branch reported on in the last 30 days.
	my $statement = q{

	  select d.sysname, d.branch, d.stage, d.snapshot, b.frozen_conf
	  from dashboard_mat d
		   join build_status_raw b using (sysname, snapshot)

	};

	my (%reporting, %modules, %extras);

	my $sth = $db->prepare($statement);
	$sth->execute();
	while (my $row = $sth->fetchrow_hashref)
	{
		my $branch = $row->{branch};
		next if $opts{branches} && !$wanted{$branch};

		my $conf   = thaw_frozen_conf($row->{frozen_conf});
		my $member = {
			sysname  => $row->{sysname},
			stage    => $row->{stage},
			snapshot => $row->{snapshot},
		};

		$reporting{$branch}++;

		my @mods =
		  ref $conf->{modules} eq 'ARRAY' ? @{ $conf->{modules} } : ();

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

	foreach my $by_branch (values %modules, values %extras)
	{
		$_ = sort_members($_) foreach values %$by_branch;
	}

	my @branches = sort branch_order keys %reporting;

	my %documented;
	foreach my $branch (@branches)
	{
		my @known = documented_test_extra($opts{local_git_clone}, $branch);
		$documented{$branch} = { map { $_ => 1 } @known } if @known;
	}

	return {
		branches          => \@branches,
		members_reporting => \%reporting,
		test_extra        => \%extras,
		modules           => \%modules,
		documented        => \%documented,
	};
}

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
	my ($clone, $branch) = @_;

	return () unless $clone && -d $clone;
	return () unless $branch =~ /^[A-Za-z0-9_.-]+$/;

	my $ref = $branch eq 'HEAD' ? 'master' : $branch;

	local $ENV{GIT_DIR} = $clone;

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

1;
