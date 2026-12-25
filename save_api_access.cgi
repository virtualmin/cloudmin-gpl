#!/usr/local/bin/perl
# Save or delete API accounts from the form, with the same checks as the CLI.
use strict;
use warnings;
our (%in, %text, $remote_user, $module_root_directory);
require './server-manager-lib.pl';
require "$module_root_directory/api-access-admin-lib.pl";
ReadParse();
error_setup($text{$in{'delete'} ? 'apiaccess_delete_err'
				: 'apiaccess_save_err'});
my $saved = eval {
	api_account_admin();
	die "Use POST to change an API account\n"
		unless $ENV{'REQUEST_METHOD'} eq 'POST';
	get_image_jobs()->check_token($remote_user, $in{'token'});
	if ($in{'delete'}) {
		my @ids = split(/\0/, $in{'d'} // '');
		return save_api_account('delete', $in{'bulk'} ? \@ids : \%in)
			if $in{'confirm'};
		# Keep the same IDs when the administrator confirms the names.
		my @names = $in{'bulk'}
			? map { $_->{'name'} } selected_api_accounts(\@ids)
			: ($in{'name'});
		my $button = $text{$in{'bulk'} ? 'apiaccess_delete_selected'
					      : 'apiaccess_delete'};
		ui_print_header(undef, $button, '');
		# No revision on purpose: a later edit does not stop deletion.
		print ui_confirmation_form('save_api_access.cgi',
			$text{$in{'bulk'} ? 'apiaccess_confirm_selected'
					  : 'apiaccess_confirm'},
			[ [ 'token', $in{'token'} ], [ 'delete', 1 ],
			  $in{'bulk'}
			  ? ( [ 'bulk', 1 ], map { [ 'd', $_ ] } @ids )
			  : ( [ 'name', $in{'name'} ], [ 'id', $in{'id'} ] ) ],
			[ [ 'confirm', $button ] ],
			join(', ', map { html_escape($_) } @names));
		ui_print_footer('api_access.cgi', $text{'apiaccess_title'});
		return;
		}
	die "Select a list action\n" if $in{'bulk'};
	# Browsers omit an unchecked toggle. Only the form treats that as off.
	$in{'enabled'} //= 0;
	if ($in{'id'} && defined($in{'password_def'})) {
		# Keeping the password ignores anything a browser filled in.
		# Replacing it needs a value, so an empty box is refused.
		$in{'password'} //= '';
		delete $in{'password'} if $in{'password_def'};
		}
	# The switch submits both address lists. Use the selected one.
	my $list = ($in{'ip_mode'} // '').'_ips';
	$in{'ips'} = $in{$list} if exists($in{$list});
	if (exists($in{'vm_mode'}) && $in{'vm_mode'} ne 'all') {
		# An empty VM selection clears the previous assignment.
		$in{'vms'} //= '';
		die "Invalid virtual machine selection\n"
			unless $in{'vm_mode'} eq 'selected' &&
			       $in{'vms'} ne '*';
		}
	foreach my $kind (qw(vm template plan)) {
		# The hidden selection is ignored only when All is explicit.
		$in{$kind.'s'} = '*' if ($in{$kind.'_mode'} // '') eq 'all';
		}
	save_api_account($in{'id'} ? 'modify' : 'create', \%in);
	};
error(error_html(error_message($@))) if $@;
redirect('api_access.cgi') if $saved;
