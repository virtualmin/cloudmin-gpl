#!/usr/local/bin/perl
use strict;
use warnings;
no warnings 'once';
our (%in, $api_account);
$main::allow_api_only = 'server-manager/api.cgi';
# Direct API requests have no referrer. Check any referrer that was sent.
our $trust_unknown_referers = 2;
require './server-manager-lib.pl';
require './lib/Cloudmin/CLI.pm';
my ($result, $error);
my $ok = eval {
	# MiniServ requires HTTP Basic authentication only on the exact path.
	die "Extra path after api.cgi is not supported\n"
		if length($ENV{'PATH_INFO'} // '');
	local $api_account = request_api_account();
	# Bound memory use before either JSON or form parsing reads the body.
	die "Request is too large\n"
		if (($ENV{'CONTENT_LENGTH'} || 0) > 131072);
	if (($ENV{'CONTENT_TYPE'} || '') =~ m{^application/json(?:;|$)}i) {
		# JSON callers supply one bounded object, never an
		# arbitrary list or scalar.
		my $body = '';
		my $length = $ENV{'CONTENT_LENGTH'} || 0;
		die "Incomplete JSON request\n"
			if (read_fully(\*STDIN, \$body, $length) != $length);
		my $input = convert_from_json($body);
		die "Request must be a JSON object\n"
			if (ref($input) ne 'HASH');
		%in = %$input;
		# A help flag in the URL must also stop a JSON submission.
		if ($ENV{'QUERY_STRING'}) {
			my %query;
			ReadParse(\%query, 'GET');
			%in = (%in, %query) if exists $query{'help'};
			}
		}
	else {
		# Retain Webmin form parsing for browser and
		# form-encoded API callers.
		ReadParse();
		}
	# Only requests that omit the version default to v1.
	my $version = exists($in{'version'}) ? $in{'version'} : '1';
	die "Unsupported API version\n"
		unless defined($version) && !ref($version) && $version eq '1';
	# Help describes even POST actions without running them or issuing a token.
	if (exists $in{'help'}) {
		$result = api_action_help($in{'action'});
		return 1;
		}
	my $action = $in{'action'} || 'options';
	my %read = map { $_ => 1 } Cloudmin::CLI::read_actions();
	die "Use POST for virtual machine changes\n"
		if !$read{$action} && ($ENV{'REQUEST_METHOD'} || '') ne 'POST';
	$result = call_vm_api($version, $action, \%in);
	# Issue a token only for grants that need one. A token never
	# replaces the action's grant.
	if ($action eq 'options' && !is_readonly_mode()) {
		$read{$_} = 1 for qw(capabilities images networks pools
				     host_statistics host_notifications
				     host_snapshots delete_disks);
		$result->{'token'} =
			get_image_jobs()->form_token(api_job_owner())
				if grep { !$read{$_} }
					split(' ', $api_account->{'api_actions'});
		}
	1;
	};
$error = error_message($@) if (!$ok);
print "Cache-Control: no-store\r\n";
# Indent and sort help for browsers. Keep normal API responses compact.
print_json({ version => 1, $ok ? ( result => $result ) : ( error => $error ) },
	   exists($in{'help'}), 1);
