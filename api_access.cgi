#!/usr/local/bin/perl
# List the logins restricted to Cloudmin's API.
use strict;
use warnings;
our (%text, $module_root_directory, $remote_user);
require './server-manager-lib.pl';
require "$module_root_directory/api-access-admin-lib.pl";
my $accounts = eval { list_api_accounts() };
error($@) if $@;
ui_print_header(undef, $text{'apiaccess_title'}, '', 'api_access');
if (@$accounts) {
	print ui_p($text{'apiaccess_intro'});
	my $show_desc = grep { $_->{'desc'} =~ /\S/ } @$accounts;
	my $show_creator = grep { $_->{'parent'} } @$accounts;
	my %names = map { $_->{'id'} => $_->{'name'} } @$accounts;
	my @catalog = api_action_catalog();
	my @rows;
	foreach my $account (sort { $a->{'name'} cmp $b->{'name'} }
			     @$accounts) {
		# Expand the count to show the same action names as the editor.
		my @actions = map { html_escape($text{'apiaccess_action_'.$_->{'id'}}) }
			grep { api_has($account->{'actions'}, $_->{'id'}) } @catalog;
		my $count = scalar(@actions);
		my $actions = $count ? ui_details({ title => $count, html => 1,
			class => 'inline inlined',
			content => join('<br>', @actions) }) : 0;
		push(@rows, [
			{ type => 'checkbox', name => 'd',
			  value => $account->{'id'} },
			ui_link('edit_api_access.cgi?name='.
				urlize($account->{'name'}),
				html_escape($account->{'name'})),
			$show_desc ? ( html_escape($account->{'desc'}) ) : (),
			$show_creator ? ( $account->{'parent'} ?
				html_escape($names{$account->{'parent'}} //
					    $text{'apiaccess_deleted_creator'}) :
				$text{'apiaccess_host_admin'} ) : (),
			$text{$account->{'enabled'} ? 'apiaccess_enabled'
						    : 'apiaccess_disabled'},
			{ type => 'string', value => $actions,
			  td => "data-order='$count'" } ]);
		}
	print ui_form_columns_table('save_api_access.cgi',
		[ [ 'delete', $text{'apiaccess_delete_selected'} ] ], 1,
		[ [ 'edit_api_access.cgi', $text{'apiaccess_add'} ] ],
		[ [ 'bulk', 1 ],
		  [ 'token', get_image_jobs()->form_token($remote_user) ] ],
		[ '', $text{'apiaccess_name'},
		  $show_desc ? ( $text{'apiaccess_desc'} ) : (),
		  $show_creator ? ( $text{'apiaccess_creator'} ) : (),
		  @text{qw(apiaccess_state apiaccess_actions)} ],
		100, \@rows, undef, 0, undef, undef, 0, 1);
	}
else {
	# Keep creation available when there are no accounts yet.
	print ui_page_assets({ nojs => 1 });
	print ui_empty_state({ icon => 'key', title => $text{'apiaccess_empty'},
		desc => $text{'apiaccess_intro'}, actions =>
			ui_link_button('edit_api_access.cgi',
				       $text{'apiaccess_add'}) });
	}
ui_print_footer('index.cgi', $text{'vm_return'});
