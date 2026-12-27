#!/usr/local/bin/perl
# List the virtual machines using one installed feature or plugin.
use strict;
use warnings;
our (%in, %text);
require './server-manager-lib.pl';
error($text{'acl_denied'}) unless can_edit_features();
ReadParse();
my ($feature) = grep { $_->{'key'} eq ($in{'field'} // '') } vm_features();
error($text{'features_unknown'}) unless $feature && ($in{'what'} // '') eq '1';
my $machines = eval { feature_machines($feature, get_libvirt()->list_domains(1)) };
error(html_escape(error_message($@))) unless $machines;
ui_print_header(undef, text('features_results', html_escape($feature->{'name'})), '');
my @rows = map {
	[ ui_link('machine.cgi?id='.urlize($_->{'uuid'}), html_escape($_->{'name'})),
	  $text{'index_state_'.$_->{'state'}} || $text{'index_state_unknown'} ]
	} @$machines;
print ui_columns_table([ @text{qw(index_name index_state)} ], 100, \@rows,
		       undef, 0, undef, $text{'features_none'}, 1);
ui_print_footer('edit_newfeatures.cgi', $text{'features_return'});
