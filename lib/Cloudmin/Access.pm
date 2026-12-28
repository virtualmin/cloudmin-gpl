package Cloudmin::Access;

# Module permissions are independent of Webmin rendering and libvirt access.
use strict;
use warnings;

# edit_grants() lists the independent permissions for the VM editor.
sub edit_grants
{
return qw(edit_cpus edit_memory edit_disk edit_description edit_boot edit_link);
}

# grants() lists the permissions Webmin can delegate for assigned machines.
sub grants
{
return (qw(power force console terminal password guest_keys), edit_grants());
}

# login_permissions([saved]) fills in every VM permission. Plans and jobs
# without saved settings use the built-in defaults. In a saved hash, omitted
# permissions are off, so an empty hash allows viewing only.
sub login_permissions
{
my ($saved) = @_;
$saved //= { map { $_ => 1 } qw(power force console terminal password guest_keys edit_description) };
my %permissions = map { $_ => 0 } grants();
die "Invalid Webmin login permissions\n" unless ref($saved) eq 'HASH';
foreach my $grant (keys %$saved) {
	die "Unknown Webmin login permission\n" unless exists $permissions{$grant};
	my $value = $saved->{$grant};
	die "Invalid Webmin login permission for $grant\n"
		unless defined($value) && !ref($value) && $value =~ /\A[01]\z/;
	$permissions{$grant} = 0 + $value;
	}
return \%permissions;
}

# new(class, acl, [readonly]) builds the effective permissions. Missing
# administrator settings preserve access for existing module users. readonly
# defaults to false; true blocks changes, consoles and terminals.
sub new
{
my ($class, $acl, $readonly) = @_;
# Assignments accept complete UUIDs only; names and wildcard
# entries grant nothing.
my %vms = map { lc($_) => 1 } grep {
	/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i
	} split(/\s+/, $acl->{'vms'} || '');
# Only an explicit 1 enables a delegated grant; omitted grants stay disabled.
return bless { admin => !defined($acl->{'admin'}) || $acl->{'admin'} eq '1',
	       readonly => $readonly ? 1 : 0, vms => \%vms,
	       grants => { map { $_ => ($acl->{$_} || '') eq '1' ? 1 : 0 }
			   grants() } },
       $class;
}

# allows(self, action, [uuid]) checks a known permission and exact VM
# assignment. Read-only administrators can view host inventory but cannot make
# changes. Delegated VM permissions require uuid;
# administrators need no assignment.
sub allows
{
my ($self, $action, $id) = @_;
# host_command is set only after authorizing a host-wide API action.
my $host = $self->{'admin'} || $self->{'host_command'};
return $host ? 1 : 0 if ($action eq 'host');
return $host && !$self->{'readonly'} ? 1 : 0
	if ($action eq 'recover' || $action eq 'manage');
# Unknown actions are denied for everyone, including administrators.
return 0 unless $action eq 'view' || $action eq 'edit' ||
		exists $self->{'grants'}->{$action};
# Each delegated operation requires an assignment, regardless of its grant.
my $visible = $self->{'admin'} || (defined($id) && !ref($id) &&
				   $self->{'vms'}->{lc($id)});
return 0 if (!$visible);
# Assignment alone allows viewing; changes and connections need explicit grants.
return 1 if ($action eq 'view');
return 0 if $self->{'readonly'};
return 1 if $self->{'admin'};
# Any edit permission opens the resource editor. Saving changes still
# requires permission for each field.
return scalar(grep { $self->{'grants'}->{$_} } edit_grants()) ? 1 : 0
	if $action eq 'edit';
return $self->{'grants'}->{$action};
}

1;
