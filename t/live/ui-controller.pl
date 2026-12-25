#!/usr/bin/perl
# Exercise the controller used by the UI under a live test user's Webmin ACL.
use strict;
use warnings;
use FindBin qw($Bin);
use Cwd qw(abs_path);

die "Run locally as root on a Linux test host\n"
	if $^O ne 'linux' || $< || $ENV{'GATEWAY_INTERFACE'} ||
	   $ENV{'REQUEST_METHOD'};
my $user = shift // '';
die "Invalid fixture username\n"
	unless $user =~ /\Acloudmin-(?:ui|frame|spa|terminal)-check(?:-[a-f0-9]{8})?\z/;
$ENV{'WEBMIN_CONFIG'} ||= '/etc/webmin';
$ENV{'WEBMIN_VAR'} ||= '/var/webmin';
$ENV{'REMOTE_USER'} = $user;
my $module = abs_path("$Bin/../..");
chdir($module) or die $!;
$0 = "$module/ui-controller.pl";
require './server-manager-lib.pl';
my %modules;
read_acl(\%modules, undef, [ $user ]);
die "No module access for fixture user\n"
	unless $modules{$user, 'server-manager'} && !webmin_user_api_only();

my $input = convert_from_json(do { local $/; <STDIN> });
my $action = $input->{'action'};
my $result = eval { call_vm_api(1, $action, $input) };
my $error = $@;
# Supply a fixture token for local admin operations. Tests of token issuance
# read the actual Webmin form or API response.
if (!$error && $action eq 'options' && can_access('manage')) {
	$result->{'token'} = get_image_jobs()->form_token($user);
	}
# The Python caller reads UTF-8. Webmin's JSON encoder defaults to Latin-1.
print convert_to_json($error ? { error => error_message($error) }
			     : { result => $result }, 0, 1);
