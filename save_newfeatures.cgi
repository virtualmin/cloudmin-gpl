#!/usr/local/bin/perl
# Save the host's enabled features and plugins.
use strict;
use warnings;
our (%in, %text, $remote_user);
require './server-manager-lib.pl';
error_setup($text{'features_error'});
error($text{'acl_denied'}) unless can_edit_features();
ReadParse();
eval {
	die "Use POST to save features\n" unless $ENV{'REQUEST_METHOD'} eq 'POST';
	get_image_jobs()->check_token($remote_user, $in{'token'});
	save_features(\%in);
	};
error(html_escape(error_message($@))) if $@;
webmin_log('save', 'features', undef, {});
redirect('index.cgi?refresh=all');
