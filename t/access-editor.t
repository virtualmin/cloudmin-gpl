use strict;
use warnings;
no warnings 'once';
use FindBin qw($Bin);
use lib "$Bin/lib";
use CloudminTest;
use WebminCore;
use Test::More;
use File::Temp qw(tempdir);
our (%in, %text);
# Load the real editor hooks with Webmin widgets, without initializing a host.
$INC{'server-manager-lib.pl'} = 1;
require "$Bin/../cloudmin-access-lib.pl";
require "$Bin/../acl_security.pl";
my $id = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee';
my $stale = '11111111-2222-3333-4444-555555555555';
no warnings 'redefine';
# error(message) throws so the test can check rejected submissions.
local *main::error = sub { die $_[0]; };
my $inventory = bless({ }, 'EditorInventory');
# get_libvirt() returns a host inventory fixture without connecting to libvirt.
local *main::get_libvirt = sub { return $inventory; };
# has_ssh_key_manager() simulates whether the Pro key manager is installed.
my $keys = 1;
local *main::has_ssh_key_manager = sub { $keys };
# list_domains(self) supplies a guest name that must be escaped in the editor.
local *EditorInventory::list_domains = sub {
	return [ { uuid => $id, name => '<script>guest</script>' } ];
	};
# list_managed_servers_sorted() catches accidental use of the editor's VM scope.
local *main::list_managed_servers_sorted = sub {
	die 'The ACL editor must not use the editor\'s filtered VM list';
	};
$text{'acl_invalid_vm'} = 'Invalid VM';
# Saving reads Webmin's shared form input, lowercases UUIDs
# and removes duplicates.
my %saved;
%in = ( admin => 0, vms => uc($id)."\0$id", power => 1, console => 1 );
acl_security_save(\%saved);
is_deeply(\%saved, { admin => 0, vms => $id, power => 1, force => 0,
		     console => 1, terminal => 0, password => 0, guest_keys => 0,
		     (map { $_ => 0 } Cloudmin::Access::edit_grants()),
		     noconfig => 1 },
	  'editor saves explicit grants and forbids host configuration');
# Password reset can be delegated without granting power controls.
%in = ( admin => 0, vms => $id, password => 1 );
acl_security_save(\%saved);
is($saved{'password'}, 1, 'password reset has its own saved grant');
is($saved{'power'}, 0, 'password reset does not grant power controls');
# Only the host administrator role permits module configuration.
%in = ( admin => 1 );
acl_security_save(\%saved);
is($saved{'noconfig'}, 0, 'administrator can configure module');
# Names, wildcards and path-like values must not become assignments.
for my $value ( '*', 'guest-name', "$id\0../host", 'id='.$id ) {
	%in = ( admin => 0, vms => $value );
	ok(!eval { acl_security_save(\%saved); 1 },
	   'invalid assignment is refused');
	like($@, qr/Invalid VM/, 'invalid assignment has clear error');
	}
# Webmin rebuilds a module ACL from scratch when saving permission edits.
{
	local *main::get_module_acl = sub { ( login_job => 'b' x 32, vms => $id ) };
	local %in = ( _acl_user => 'customer', admin => 1, vms => "$id $stale", power => 1 );
	my %updated;
	$in{'edit_memory'} = 1;
	acl_security_save(\%updated);
	ok($updated{'edit_memory'} && !$updated{'edit_cpus'},
	   'a dedicated login can receive just the memory grant');
	delete $in{'edit_memory'};
	acl_security_save(\%updated);
	is($updated{'edit_memory'}, 0, 'an omitted grant is revoked');
	is($updated{'vms'}, $id, 'a provisioned login keeps exactly its own VM');
	is($updated{'login_job'}, 'b' x 32, 'ownership survives permission edits');
	ok(!$updated{'admin'} && $updated{'noconfig'} && $updated{'power'} &&
	   !$updated{'console'}, 'only individual grants can change');
	my %shared = ( login_id => 'a' x 32, login_job => ('b' x 32).' '.('c' x 32),
		       vms => "$id $stale" );
	local *main::get_module_acl = sub { %shared };
	$in{'vms'} = $id;
	acl_security_save(\%updated);
	is_deeply([ @updated{sort keys %shared} ], [ @shared{sort keys %shared} ],
		  'saving permissions preserves the login ID, VM IDs and job IDs');
}
# Webmin saves user and group permissions separately, even for the same name.
{
	local $main::module_name = 'server-manager';
	local $main::no_miniserv_userdb = 1;
	local $WebminCore::config_directory = tempdir(CLEANUP => 1);
	local @WebminCore::root_directories = ($WebminCore::config_directory);
	for my $type (qw(user group)) {
		my $save = $type eq 'user' ? \&save_module_acl : \&save_group_module_acl;
		for my $old (1, 0) {
			$save->({ guest_keys => $old }, 'customer', $main::module_name, 1);
			local %in = ( "_acl_$type" => 'customer', vms => $id, power => 1 );
			my %updated;
			$keys = 0;
			# Omit the hidden field when access is on.
			# When access is off, try to turn it on.
			$in{guest_keys} = 1 unless $old;
			acl_security_save(\%updated);
			is_deeply([ @updated{qw(power guest_keys)} ], [ 1, $old ],
				  "$type guest SSH key access stays at $old");
			$keys = 1;
			$in{guest_keys} = 1 - $old;
			acl_security_save(\%updated);
			is($updated{guest_keys}, $in{guest_keys},
			   "Pro saves $type SSH key access as $in{guest_keys}");
			}
		}
}
# Keep assignments to missing VMs and escape VM names when rendering the form.
my $html;
open(my $out, '>', \$html) or die $!;
{
	local *STDOUT = $out;
	print ui_table_start(undef, undef, 4);
	acl_security_form({ admin => 0, vms => "$id $stale", power => 1 });
	}
like($html, qr/\Q$id\E/, 'current VM can be assigned');
like($html, qr/\Q$stale\E/, 'missing VM assignment survives unrelated edits');
for my $grant (qw(guest_keys edit_cpus edit_memory edit_disk edit_description edit_boot edit_link)) {
	like($html, qr/name="\Q$grant\E"/, "$grant appears in Webmin permissions");
	}
unlike($html, qr/<script>/,
       'VM names cannot inject HTML into permission editor');
done_testing();
