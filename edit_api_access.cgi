#!/usr/local/bin/perl
# Show the form to create or edit one API login, its actions and resources.
use strict;
use warnings;
our (%in, %text, $module_root_directory, $remote_user, $cloudmin_last_error);
require './server-manager-lib.pl';
require "$module_root_directory/api-access-admin-lib.pl";
ReadParse();
my $account = eval {
	api_account_admin();
	$in{'name'} ? (api_account_record(acl::get_user($in{'name'})) ||
		die "$text{'apiaccess_gone'}\n") : { enabled => 1, vms => '*' };
	};
error($@) if $@;
ui_print_header(undef,
	$text{$account->{'id'} ? 'apiaccess_edit' : 'apiaccess_add'}, '');
print ui_form_start('save_api_access.cgi', 'post', undef,
		    'id="api-access-form"');
print ui_hidden('token', get_image_jobs()->form_token($remote_user));
if ($account->{'id'}) {
	print ui_hidden('id', $account->{'id'});
	# The form sends every setting, including the ones the user did not edit.
	foreach my $field (qw(desc enabled ip_mode ips actions vms templates template plans plan)) {
		print ui_hidden("original_$field", sha256_hex($account->{$field}));
		}
	}
print ui_hidden_table_start($text{'apiaccess_account'}, 'width=100%', 2,
	'account', 1);
print ui_table_row(hlink($text{'apiaccess_name'}, 'api_access_user'),
	$account->{'id'}
		? html_escape($account->{'name'}).
		  ui_hidden('name', $account->{'name'})
		: ui_textbox('name', '', 32));
print ui_table_row(hlink($text{'apiaccess_desc'}, 'api_access_desc'),
	ui_textbox('desc', $account->{'desc'}, 48));
print ui_table_row(hlink($text{'apiaccess_enabled'}, 'api_access_enabled'),
	ui_toggle({ name => 'enabled', value => 1, checked => $account->{'enabled'},
		state => 'primary', round => 1,
		attrs => { 'aria-label' => html_escape($text{'apiaccess_enabled'}) } }));
print ui_table_row(hlink($text{'apiaccess_password'}, 'api_access_password'),
	$account->{'id'}
		? ui_opt_textbox('password', '', 30,
			$text{'apiaccess_keep_password'},
			$text{'apiaccess_set_password'}, undef, undef, undef,
			'autocomplete="new-password"', 'password')
		: ui_textbox('password', generate_random_password(), 30, undef,
			undef, 'data-password autocomplete="new-password"'));
my $ip_mode = $account->{'ip_mode'} || 'all';
print ui_table_row(hlink($text{'apiaccess_network'}, 'api_access_ips'),
	ui_select_switch('ip_mode', $ip_mode, [
		{ value => 'all', label => $text{'apiaccess_ip_all'} },
		map { { value => $_, label => $text{'apiaccess_ip_'.$_},
			desc_html => ui_textarea($_.'_ips', $_ eq $ip_mode
				? join("\n", split(' ', $account->{'ips'}))
				: '',
				3, 40) } } qw(allow deny)
	], { class => 'api_access_ips' }));
# Show only the selected address list, at full width below the selector.
print ui_tag('style',
	'.ui_select_switch.api_access_ips { row-gap: var(--ui-inset, 5px); } '.
	'.api_access_ips select { min-width: 0; max-width: 100%; } '.
	'.api_access_ips .ui_select_switch_panel[hidden] { display: none; } '.
	'.api_access_ips div:not([hidden]) { all: unset; '.
	'justify-self: stretch; } '.
	'.api_access_ips textarea { width: 100%; box-sizing: border-box; }');
print ui_hidden_table_end();
print ui_hidden_table_start($text{'apiaccess_permissions'}, 'width=100%', 2,
	'permissions', 1);
my @actions = map { {
	value => $_->{'id'}, label => $text{'apiaccess_action_'.$_->{'id'}},
	group => { label => $text{'apiaccess_group_'.$_->{'feature'}} },
	tag => 'Cloudmin', level => $_->{'parent'} ? 1 : 0,
	badges => [
		($_->{'parent'}
			? [ $text{'apiaccess_extra'}, 'warning' ] : ()),
		($_->{'scope'} eq 'host'
			? [ $text{'apiaccess_hostwide'}, 'warning' ] : ()),
		($_->{'pro'} ? [ $text{'apiaccess_pro'}, 'warning' ] : ()) ],
	} } api_action_catalog();
print ui_table_row(hlink($text{'apiaccess_actions'}, 'api_access_actions'),
	ui_multi_select_list('actions',
		[ split(' ', $account->{'actions'} // '') ],
		\@actions, { search => 1, height => '305px' }),
	undef, undef, undef, 1);
print ui_hidden_table_end();
print ui_hidden_table_start($text{'apiaccess_resources'}, 'width=100%', 2,
	'resources', 1);
my @machines = map { [ $_->{'uuid'}, $_->{'name'} ] }
	list_managed_servers_sorted();
error($cloudmin_last_error) if $cloudmin_last_error;
my $assigned = $account->{'vms'} // '';
my $vm_modes = { name => 'vm_mode',
	value => $assigned eq '*' ? 'all' : 'selected',
	options => [ [ 'selected', $text{'apiaccess_selected_vms'} ],
		     [ 'all', $text{'apiaccess_all_vms'} ] ],
	hide => [ 'all' ] };
# Keep saved assignments editable even after the last VM is removed.
# With no VMs or assignments, still offer both modes.
print ui_table_row(hlink($text{'apiaccess_vms'}, 'api_access_vms'),
	(@machines || ($assigned ne '' && $assigned ne '*'))
	? ui_multi_select_list('vms', $assigned eq '*' ? [ ] :
		[ split(' ', $assigned) ], \@machines, { modes => $vm_modes })
	: ui_select('vm_mode', $vm_modes->{'value'}, $vm_modes->{'options'}).
		ui_hidden('vms', ''),
	undef, undef, undef, 1);
# The list grants presets. The dropdown picks the one used when a request
# names none.
foreach my $kind (qw(template plan)) {
	print ui_table_hr() if $kind eq 'plan';
	my $field = $kind.'s';
	my $data = api_account_presets($kind);
	my $allowed = $account->{'id'} ? $account->{$field} // '' : '*';
	my $default = $account->{'id'} ? $account->{$kind} : $data->{'default'};
	my (@options, @defaults);
	foreach my $entry (@{$data->{'entries'}}) {
		my ($id, $name, $error) = @{$entry}{qw(id name api_error)};
		my $saved = $error && api_has($allowed, $id);
		push(@options, { value => $id,
			label => $saved
				? text('presets_unavailable', $name)
				: $name,
			disabled => $error && !$saved,
			attrs => $error ? { title => $error } : { } });
		push(@defaults, [ $id, $name ]) unless $error;
		}
	my $no_templates = $kind eq 'template' && !@defaults;
	if ($default && !grep { $_->[0] eq $default } @defaults) {
		# Keep a saved default until the administrator clears or
		# replaces it.
		if ($account->{'id'}) {
			my ($old) = grep { $_->{'id'} eq $default }
				    @{$data->{'entries'}};
			push(@defaults, [ $default, text('presets_unavailable',
				$old ? $old->{'name'} : $default) ]);
			}
		else {
			$default = '';
			}
		}
	print ui_table_row(
		hlink($text{'apiaccess_'.$field}, 'api_access_'.$field),
		ui_multi_select_list($field, $allowed eq '*' ? [ ] :
			[ split(' ', $allowed) ], \@options, { modes => {
				name => $kind.'_mode',
				value => $allowed eq '*' ? 'all' : 'selected',
				options => [
					[ 'selected', $text{'apiaccess_selected'} ],
					[ 'all', $text{'apiaccess_all'} ] ],
				hide => [ 'all' ] } }));
	if ($allowed ne '*') {
		# Keep the other choices for when the administrator changes
		# the grant.
		$_->[2] = 'hidden disabled'
			for grep { !api_has($allowed, $_->[0]) } @defaults;
		$default = '' unless api_has($allowed, $default);
		}
	my $picker = $no_templates && !@defaults ? ui_hidden($kind, '') :
		ui_select($kind, $default // '',
			[ [ '', $text{'apiaccess_no_default'} ], @defaults ], 1);
	if ($no_templates) {
		$picker .= text('apiaccess_no_templates',
			ui_link('edit_newtmpl.cgi',
				$text{'presets_templates'}));
		}
	print ui_table_row(hlink($text{'apiaccess_default_'.$kind},
				 'api_access_default'.$kind), $picker);
	}
print ui_hidden_table_end();
my @save = ( [ undef, $text{'save'} // 'Save' ] );
my @delete = $account->{'id'} ? ( [ 'delete', $text{'apiaccess_delete'} ] ) : ();
print ui_form_grouped_buttons([ \@save, \@delete ]);
print ui_form_end();
print <<'EOF';
<script>
(() => {
	const form = document.getElementById('api-access-form');
	if (!form || form.dataset.presetsReady) return;
	form.dataset.presetsReady = '1';
	for (const kind of ['template', 'plan']) {
		const picker = form.elements[kind];
		if (picker.tagName !== 'SELECT') continue;
		const mode = form.elements[kind + '_mode'];
		const field = form.elements[kind + 's'];
		const options = Array.from(picker.options);
		let previous;
		function sync() {
			const grant = mode.value === 'all' ? '*' : field.value;
			if (grant === previous) return;
			const selected = new Set(grant.split('\n'));
			const value = picker.value;
			const choices = options.filter(option =>
				!option.value || grant === '*' || selected.has(option.value));
			for (const option of choices) option.hidden = option.disabled = false;
			picker.replaceChildren(...choices);
			// Keep a valid default, or use the sole newly allowed choice.
			picker.value = choices.some(option => option.value === value) ? value : '';
			if (!picker.value && previous !== undefined && grant !== '*' && choices.length === 2) {
				picker.value = choices[1].value;
			}
			previous = grant;
		}
		// Webmin updates the submitted field for individual and bulk selections.
		new MutationObserver(sync).observe(field, { attributes: true, attributeFilter: ['value'] });
		mode.addEventListener('change', sync);
		sync();
	}
})();
</script>
EOF
ui_print_footer('api_access.cgi', $text{'apiaccess_title'});
