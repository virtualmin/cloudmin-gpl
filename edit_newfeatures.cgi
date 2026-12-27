#!/usr/local/bin/perl
# Configure host features and plugins and show which machines use them.
use strict;
use warnings;
our (%config, %text, $remote_user);
require './server-manager-lib.pl';
error($text{'acl_denied'}) unless can_edit_features();

my @rows;
foreach my $feature (feature_inventory()) {
	my $key = $feature->{'id'};
	my $plugin = $feature->{'source'} eq 'plugin';
	my $enabled = $feature->{'enabled'};
	my $name = html_escape($feature->{'name'});
	$name = text('features_load_failed', $name) if $feature->{'unavailable'};
	# A count of zero still allows a search. Hide the link only if the
	# count failed.
	my @actions;
	push(@actions, ui_link('search.cgi?field='.urlize($key, 1).'&amp;what=1',
			       $text{'features_show'})) if defined $feature->{'machines'};
	push(@actions, ui_link($feature->{'configure_url'}, $text{'features_configure'}))
		if $feature->{'configure_url'};
	push(@actions, ui_link($feature->{'open_url'}, $text{'features_open'}))
		if $feature->{'open_url'};
	# Only Webmin login has a default. Plugins show a disabled checkbox.
	push(@rows, [
		{ type => 'checkbox', name => 'enabled', value => $key,
		  checked => $enabled, disabled => $feature->{'unavailable'} && !$enabled,
		  $plugin ? () : ( tags => 'onchange="this.form.webmin_login_default.disabled = !this.checked"' ) },
		$name, $text{$plugin ? 'features_plugin' : 'features_core'},
		html_escape($feature->{'version'}), $feature->{'machines'} // $text{'vm_usage_unavailable'},
		$plugin ? { type => 'checkbox', name => 'plugin_default', value => $key, disabled => 1 }
		     : { type => 'checkbox', name => 'webmin_login_default',
			 value => 1, checked => $feature->{'default'}, disabled => !$enabled },
		@actions ? ui_links_row(\@actions) : '' ]);
	}
ui_print_header(undef, $text{'features_title'}, '', 'features');
print ui_p($text{'features_intro'});
print ui_form_columns_table('save_newfeatures.cgi',
	[ [ 'save', $text{'catalogue_save'} ] ], 0, undef,
	[ [ 'token', get_image_jobs()->form_token($remote_user) ],
	  [ 'revision', feature_revision(\%config) ] ],
	[ '', @text{qw(features_name features_source features_version features_machines
		      features_default features_actions)} ],
	100, \@rows, undef, 0, undef, undef, 0, 1);
ui_print_footer('index.cgi', $text{'vm_return'});
