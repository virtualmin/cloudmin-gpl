package Cloudmin::Snapshots;

# Disk snapshots use libvirt's tree and the existing durable VM job journal.
use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use File::Basename qw(dirname);
require(dirname(__FILE__).'/VMManage.pm');

# new(class, jobs => store, images => store, adapter => factory, [readonly =>
# bool]) Shares VM locks, immutable-image protection and per-user job history.
sub new
{
my ($class, %options) = @_;
return bless(\%options, $class);
}

# manager(self) Reuses managed-volume and guest identity checks without
# the no-snapshots rule.
sub manager
{
my ($self) = @_;
return Cloudmin::VMManage->new(%$self);
}

# record(self, domain, snapshot, [size_cache]) Exposes safe display fields;
# ownership requires the original creation journal.
sub record
{
my ($self, $domain, $snapshot, $size_cache) = @_;
# Trust display labels and preparation mode only when the
# journal owns the snapshot.
my $xml = $snapshot->get_xml_description(0);
my $doc = Cloudmin::Libvirt::parse_xml_document($xml);
my $name = $snapshot->get_name();
my $job = $name =~ /\Acloudmin-([a-f0-9]{32})\z/
	? $self->{'jobs'}->get($1)
	: undef;
my $r = $job ? $job->{'request'} : { };
my $owned = ($r->{'operation'} || '') eq 'snapshot_create' &&
	    ($r->{'uuid'} || '') eq $domain->get_uuid_string() &&
	    ($r->{'snapshot'} || '') eq $name;
return { id => $name, uuid => $domain->get_uuid_string(), vm =>
								  $domain->get_name(),
	 label => $owned ? $r->{'label'} : $name,
	 description => $doc->findvalue('/domainsnapshot/description'),
	 created => 0 + $doc->findvalue('/domainsnapshot/creationTime'),
	 state => $doc->findvalue('/domainsnapshot/state'),
	 parent => $doc->findvalue('/domainsnapshot/parent/name'),
	 current => $snapshot->is_current() ? 1 : 0, managed => $owned ? 1 : 0,
	 mode => $owned ? $r->{'mode'} : 'external',
	 native_lvm => $owned && $r->{'native_lvm'} ? 1 : 0,
	 pending => $doc->exists('//snapshotDeleteInProgress') ? 1 : 0,
	 disks =>
		 0 + $doc->findvalue(
			 'count(/domainsnapshot/disks/disk[@snapshot="external" or @snapshot="manual"])'),
	 (defined($size_cache)
		 ? ( allocation => disk_allocation($doc, $size_cache) )
		 : ()),
	 revision => sha256_hex($xml) };
}

# disk_allocation(document, cache) Reads allocated blocks in saved disk files
# without opening or scanning images. Shared backing files are excluded;
# deletion may merge these blocks elsewhere.
sub disk_allocation
{
my ($doc, $cache) = @_;
my @external =
	$doc->findnodes('/domainsnapshot/disks/disk[@snapshot="external"]');
return undef if (!@external);
my %disks = map { $_->findvalue('target/@dev') => $_ }
	    $doc->findnodes('/domainsnapshot/domain/devices/disk');
my ($total, %seen) = (0);
foreach my $external (@external) {
	# The snapshot domain holds the saved files; /disks
	# holds later write layers.
	my $disk = $disks{$external->getAttribute('name')};
	return undef if (!$disk || $disk->getAttribute('type') ne 'file');
	my $path = $disk->findvalue('source/@file');
	return undef if (!$path);
	if (!exists($cache->{$path})) {
		# Cache missing files as well, and never substitute
		# apparent file length.
		my @stat = stat($path);
		$cache->{$path} = @stat && -f _ && defined($stat[12])
			? { identity => "$stat[0]:$stat[1]", bytes =>
								     $stat[12] * 512 }
			: undef;
		}
	my $size = $cache->{$path};
	return undef if (!$size);
	$total += $size->{'bytes'} if (!$seen{$size->{'identity'}}++);
	}
return $total;
}

# find_snapshot(domain, name) Listing distinguishes a missing snapshot from a
# failed libvirt connection.
sub find_snapshot
{
my ($domain, $name) = @_;
return (grep { $_->get_name() eq $name } $domain->list_all_snapshots(0))[0];
}

# revision(domain, [offline]) Binds forms to current state; offline omits power
# state for planned shutdowns.
sub revision
{
my ($domain, $offline) = @_;
my $live = '';
if (!$offline && $domain->is_active()) {
	# Status collection changes only the live balloon sampling interval.
	my $doc =
		Cloudmin::Libvirt::parse_xml_document(
			$domain->get_xml_description(1));
	$_->unbindNode() foreach $doc->findnodes(
		'/domain/devices/memballoon/stats');
	$_->unbindNode() foreach $doc->findnodes(
		'/domain/devices/memballoon/text()[normalize-space(.)=""]');
	$live = $doc->toString();
	}
return sha256_hex(join("\0", $domain->get_xml_description(3),
		       $live,
		       map { $_->get_xml_description(0) }
		       sort { $a->get_name() cmp $b->get_name() }
		       $domain->list_all_snapshots(0)));
}

# check_guest(domain, document, [copy_tpm]) Refuses state that disk-only
# operations cannot restore or safely coordinate. copy_tpm defaults to false;
# only cloning passes a validated TPM descriptor.
sub check_guest
{
# Exclude saved runtime state and devices the disk-only snapshot cannot restore.
my ($domain, $doc, $copy_tpm) = @_;
die "Remove the managed save before using snapshots\n"
	if ($domain->has_managed_save_image(0));
my @checkpoints = $domain->list_all_checkpoints(0);
die "Remove backup checkpoints before using snapshots\n" if (@checkpoints);
# A validated TPM copy exempts only that device from the shared rejection.
die "Snapshots do not support shared folders, passthrough devices, TPMs or persistent memory\n"
	if (
		$doc->exists(
			'/domain/devices/filesystem | /domain/devices/hostdev | /domain/devices/memory | /domain/devices/interface[@type="hostdev"]') ||
		!$copy_tpm && $doc->exists('/domain/devices/tpm'));
my ($state) = $domain->get_state();
die "The virtual machine must be running or shut off\n"
	if ($state != 1 && $state != 2 && $state != 5);
my $info = $domain->is_active() ? $domain->get_job_info() : { };
die "Wait for the current libvirt operation to finish\n" if ($info->{'type'});
}

# check_agent(domain) Checks the actual guest before journalling a possible
# freeze, never catalogue flags.
sub check_agent
{
my ($domain) = @_;
# Keep the shared guest agent timeout used by status and external clients.
my $info = eval { $domain->get_guest_info(2, 0) };
die "QEMU Guest Agent is not responding. Allow a clean shutdown before the snapshot, or install and start the guest agent inside the virtual machine\n"
	if (ref($info) ne 'HASH' || !keys(%$info));
}

# check_history_storage(self, adapter, domain, [resuming_delete]) Another VM or
# imported image may have adopted a saved base since creation.
sub check_history_storage
{
my ($self, $adapter, $domain, $resuming_delete) = @_;
my $manager = $self->manager();
my @xml = ( $domain->get_xml_description(2),
	    map { $_->get_xml_description(0) } $domain->list_all_snapshots(0) );
my %paths;
foreach my $xml (@xml) {
	my $doc = Cloudmin::Libvirt::parse_xml_document($xml);
	# These are the VM's writable tops and libvirt's own
	# snapshot/revert layers.
	$paths{$_->getValue()} =
		1 foreach $doc->findnodes(
			'/domain/devices/disk[not(readonly)]/source/@file | '.
			'/domain/devices/disk[not(readonly)]/source/@dev | '.
			'/domainsnapshot/domain/devices/disk[not(readonly)]/source/@file | '.
			'/domainsnapshot/domain/devices/disk[not(readonly)]/source/@dev');
	# Libvirt can retain names of discarded working layers after a revert.
	foreach my $source (
		$doc->findnodes(
			'/domainsnapshot/disks/disk[@snapshot="external"]/source[@file] | '.
			'/domainsnapshot/revertDisks/disk/source[@file]')) {
		my $path = $source->getAttribute('file');
		$paths{$path} = 1 if (-e $path);
		}
	}
my (undef, $volumes) = $manager->storage($adapter);
# Libvirt may spell an LV as /dev/VG/LV or /dev/mapper/VG-LV.
%paths = map { (Cwd::abs_path($_) || $_) => 1 } keys %paths;
my %aliases = %paths;
my @owned =
	grep { exists($aliases{Cwd::abs_path($_->{'path'}) ||
			       $_->{'path'}}) } @$volumes;
my %owned = map { $_->{'key'} => 1 } @owned;
my $refs =
	Cloudmin::Images::volume_references($adapter->connect(),
					    $domain->get_uuid_string());
# A chain's own backing links are expected; references from other VMs or volumes
# are still checked against every layer, including indirect sharing.
my %native_paths;
# Owned native restore points are expected origin references, just like the
# backing links of owned file snapshots. Keep foreign references in the check.
foreach my $snapshot ($domain->list_all_snapshots(0)) {
	my $row = $self->record($domain, $snapshot);
	next if (!$row->{'native_lvm'});
	foreach my $item ($self->native_volumes($adapter, $snapshot,
						$resuming_delete)) {
		$native_paths{Cwd::abs_path($item->[1]->get_path()) ||
			      $item->[1]->get_path()} = 1;
		}
	}
my @foreign = grep { (!defined($_->{'key'}) || !$owned{$_->{'key'}}) &&
	!($_->{'path'} &&
	  $native_paths{Cwd::abs_path($_->{'path'}) ||
			$_->{'path'}}) } @$refs;
my $images = $manager->imported_file_ids($adapter);
foreach my $volume (@owned) {
	die "Imported images cannot be changed by snapshot operations\n"
		if ($images->{$volume->{'identity'}});
	my $reason =
		Cloudmin::Images::volume_use(\@foreign,
					     @$volume{qw(path pool_name name key)});
	die "$reason\n" if ($reason);
	delete($paths{Cwd::abs_path($volume->{'path'}) || $volume->{'path'}});
	}
if ($resuming_delete) {
	# A native partial merge may already have removed a
	# completed disk layer.
	delete($paths{$_}) foreach grep { !-e $_ && !-l $_ } keys %paths;
	}
die "Snapshot storage is missing or outside active managed pools\n"
	if (keys %paths);
}

# disks(self, adapter, domain, document, [allow_blocks]) Includes every writable
# disk and verifies exclusive, managed storage. allow_blocks defaults off;
# native snapshots and copies enable managed raw LVs. Each entry records the
# disk format from the VM's driver.
sub disks
{
my ($self, $adapter, $domain, $doc, $allow_blocks) = @_;
my $manager = $self->manager();
my @disks;
foreach my $disk ($doc->findnodes('/domain/devices/disk')) {
	my $target = $disk->findvalue('target/@dev');
	die "Invalid disk device in virtual machine configuration\n"
		if ($target !~ /\A[a-zA-Z0-9_-]+\z/);
	# Libvirt opens a disk without a driver type as raw.
	my $driver = $disk->findvalue('driver/@type') || 'raw';
	if ($disk->exists('readonly') || !$disk->exists('source')) {
		# Read-only media and empty drives need no writable overlay.
		# Keep their driver type for any later media copy.
		push(@disks, { target => $target, readonly => 1,
			       driver => $driver });
		next;
		}
	die "Snapshots require private raw or QCOW2 files, or managed raw LVM disks\n" if (
		($disk->getAttribute('type') ne 'file' &&
		 !($allow_blocks &&
		   $disk->getAttribute('type') eq 'block' &&
		   $disk->findvalue('driver/@type') eq 'raw')) ||
		$disk->getAttribute('device') ne 'disk' ||
		$disk->findvalue('driver/@type') !~ /\A(?:raw|qcow2)\z/ ||
		$disk->exists('shareable | source/dataStore | encryption'));
	my $volume = $manager->volume_for($adapter, $disk);
	my $job = $domain->is_active()
		? $domain->get_block_job_info($target, 0)
		: undef;
	die "Wait for the disk operation on $target to finish\n"
		if ($job && $job->{'type'});
	push(@disks, { target => $target, volume => $volume,
		       driver => $driver });
	}
die "The virtual machine has no writable disks to snapshot\n"
	if (!grep { !$_->{'readonly'} } @disks);
return \@disks;
}

# inventory(self, [uuid]) Returns per-VM history or a host overview without
# exporting guest XML.
sub inventory
{
my ($self, $uuid) = @_;
my $adapter = $self->{'adapter'}->();
my @domains = $uuid
	? (($self->manager()->get_guest($uuid, 1))[1])
	: $adapter->connect()->list_all_domains();
my (@rows, @guests, @errors, %sizes);
# Collect each guest independently so one libvirt failure leaves
# other history usable.
foreach my $domain (sort { $a->get_name() cmp $b->get_name() } @domains) {
	my $ok = eval {
		my @snapshots =
			map { $self->record($domain, $_,
					    \%sizes) } $domain->list_all_snapshots(0);
		push(@rows, @snapshots);
		push(@guests,
		     { uuid => $domain->get_uuid_string(), name =>
								   $domain->get_name(),
		       count => scalar(@snapshots),
		       active => $domain->is_active() ? 1 : 0 });
		1;
		};
	push(@errors, $domain->get_name().': '.$@) if (!$ok);
	}
my %parents = map { $_->{'uuid'}.':'.($_->{'parent'} || '') => 1 } @rows;
my (%recovery, %pending_guests);
foreach my $job (@{$self->{'jobs'}->list_recovery()}) {
	# Native metadata cannot report a failed freeze,
	# restart, or refused merge.
	my $r = $job->{'request'};
	next
		if (($r->{'operation'} || '') !~ /\Asnapshot_/ ||
		    ($uuid && $uuid ne $r->{'uuid'}));
	$recovery{$r->{'uuid'}.':'.$r->{'snapshot'}} = 1;
	$pending_guests{$r->{'uuid'}} = 1;
	}
foreach my $row (@rows) {
	# Libvirt cannot merge the current restore point while
	# it has child branches.
	$row->{'delete_blocked'} = $row->{'current'} &&
				   $parents{$row->{'uuid'}.':'.$row->{'id'}}
					   ? 1
					   : 0;
	my $key = $row->{'uuid'}.':'.$row->{'id'};
	$row->{'pending'} = 1 if ($recovery{$key});
	if ($row->{'pending'}) {
		# Count each affected restore point once across
		# metadata and the journal.
		$recovery{$key} = $pending_guests{$row->{'uuid'}} = 1;
		}
	}
my $data =
	{ snapshots =>
		  [ sort { $b->{'created'} <=> $a->{'created'} ||
			$a->{'id'} cmp $b->{'id'} } @rows ],
	  guests => \@guests, errors => \@errors, recovery_count =>
							  scalar(keys %recovery),
	  pending_guests => [ sort keys %pending_guests ] };
if ($uuid && @guests) {
	# Viewing history needs neither protected XML nor a guest-agent command.
	$data->{'guest'} = $guests[0];
	}
if ($uuid && @guests && !$self->{'readonly'}) {
	# Availability is advisory; submission and execution repeat all checks.
	my $domain = $domains[0];
	$data->{'revision'} = revision($domain);
	my $ok = eval {
		my $doc =
			Cloudmin::Libvirt::parse_xml_document(
				$domain->get_xml_description(3));
		check_guest($domain, $doc);
		$self->{'jobs'}->assert_guest_available($uuid);
		die "Manage snapshots created outside Cloudmin with their original tool\n"
			if (grep { !$_->{'managed'} } @rows);
		1;
		};
	$data->{'unavailable'} = "$@" if (!$ok);
	if ($ok && $domain->is_active()) {
		# This probe never freezes filesystems; it only offers
		# the downtime fallback.
		$data->{'preparation_available'} =
			eval { check_agent($domain); 1 } ? 1 : 0;
		}
	}
return $data;
}

# prepare(self, action, input, job_id) Validates a submitted operation before
# reserving the VM in the job store.
sub prepare
{
my ($self, $action, $input, $id) = @_;
local $self->{'storage_cache'} = { };
die "Unknown snapshot action\n"
	if ($action !~ /\Asnapshot_(?:create|restore|delete)\z/);
my ($adapter, $domain, $doc) = $self->manager()->get_guest($input->{'id'});
# Require the submitted guest and snapshot revisions before reserving storage.
check_guest($domain, $doc);
my $revision = revision($domain);
die "The virtual machine or its snapshots changed; reload the page\n"
	if (!defined($input->{'revision'}) ||
	    $input->{'revision'} ne $revision);
my @snapshots = $domain->list_all_snapshots(0);
foreach my $snapshot (@snapshots) {
	my $row = $self->record($domain, $snapshot);
	die "Manage snapshots created outside Cloudmin with their original tool\n"
		if (!$row->{'managed'});
	die "Finish the interrupted snapshot deletion before continuing\n"
		if ($row->{'pending'});
	}
# Record disk identity and both live and offline revisions
# for later revalidation.
my $r =
	{ operation => $action, uuid => $domain->get_uuid_string(), name =>
									    $domain->get_name(),
	  revision => $revision, config_revision =>
					 sha256_hex($domain->get_xml_description(3)),
	  offline_revision => revision($domain, 1),
	  disks => $self->disks($adapter, $domain, $doc, 1),
	  active => $domain->is_active() ? 1 : 0 };
my @writable = grep { !$_->{'readonly'} } @{$r->{'disks'}};
# One capture must use a single coordination method for all writable disks.
$r->{'native_lvm'} = grep { $_->{'volume'}->{'block'} } @writable;
die "Snapshots cannot combine file-backed and LVM disks\n"
	if ($r->{'native_lvm'} && grep { !$_->{'volume'}->{'block'} } @writable);
$r->{'native_lvm'} = $r->{'native_lvm'} ? 1 : 0;
# Power changes require an explicit choice, independent of snapshot preparation.
foreach my $field (qw(shutdown restart)) {
	die "Invalid $field option\n" if (defined($input->{$field}) &&
					  (ref($input->{$field}) || $input->{$field} !~ /\A[01]\z/));
	}
$r->{'shutdown'} = $r->{'active'} && $input->{'shutdown'} &&
		   $action ne 'snapshot_delete' ? 1 : 0;
$r->{'restart'} = $input->{'restart'} && ($action eq 'snapshot_restore' ||
					  ($action eq 'snapshot_create' && $r->{'shutdown'}))
						  ? 1
						  : 0;
$self->check_history_storage($adapter, $domain, $action eq 'snapshot_delete');
if ($action eq 'snapshot_create') {
	# Names shown to users stay independent of immutable
	# libvirt identifiers.
	my $label = $input->{'label'} // '';
	my $description = $input->{'description'} // '';
	die "Enter a snapshot name of 1 to 80 characters\n"
		if (ref($label) || $label !~ /\S/ || length($label) > 80 ||
		    $label =~ /[\x00-\x1f]/);
	die "Snapshot notes must be at most 2000 characters\n"
		if (ref($description) || length($description) > 2000 ||
		    $description =~ /[\x00-\x08\x0b\x0c\x0e-\x1f]/);
	die "Delete an older snapshot before creating another (maximum 20 per virtual machine)\n"
		if (@snapshots >= 20);
	my $mode = $input->{'mode'} || 'prepared';
	die "Select how to prepare the snapshot\n"
		if ($mode !~ /\A(?:prepared|unprepared)\z/);
	if ($r->{'active'} && $mode eq 'prepared') {
		# Keep the VM running if the guest agent responds, even when
		# shutdown is allowed.
		my $prepared = eval { check_agent($domain); 1 };
		my $error = $@;
		die $error if (!$prepared && !$r->{'shutdown'});
		if ($prepared) {
			# A successful probe removes downtime consent from
			# the executable request.
			$r->{'shutdown'} = $r->{'restart'} = 0;
			}
		}
	$r->{'mode'} = $r->{'active'} && !$r->{'shutdown'} ? $mode : 'stopped';
	$r->{'label'} = $label;
	$r->{'description'} = $description;
	$r->{'snapshot'} = 'cloudmin-'.$id;
	foreach my $disk (@{$r->{'disks'}}) {
		next if ($disk->{'readonly'} || $r->{'native_lvm'});
		# Reserve unique overlay names without creating or
		# overwriting disk files.
		$disk->{'overlay'} =
			dirname($disk->{'volume'}->{'path'}).
			'/cloudmin-snapshot-'.$id.'-'.$disk->{'target'}.
			'.qcow2';
		die "Snapshot disk already exists\n"
			if (-e $disk->{'overlay'} || -l $disk->{'overlay'});
		}
	}
else {
	# Restore discards changes since the snapshot; deletion
	# keeps current VM data.
	die "Confirm the snapshot action\n"
		if (($input->{'confirm'} || '') ne '1');
	my $snapshot = find_snapshot($domain, $input->{'snapshot'} || '') ||
		       die "Snapshot not found\n";
	my $row = $self->record($domain, $snapshot);
	check_delete($domain, $snapshot) if ($action eq 'snapshot_delete');
	die "Confirm shutdown before restoring a running virtual machine\n"
		if ($action eq 'snapshot_restore' && $r->{'active'} &&
		    !$r->{'shutdown'});
	@$r{qw(snapshot label snapshot_revision)} =
		@$row{qw(id label revision)};
	$r->{'before_revert'} = revert_disks($snapshot);
	}
return $r;
}

# check_delete(domain, snapshot) Refuses libvirt's unsupported current-parent
# merge before a job is reserved.
sub check_delete
{
my ($domain, $snapshot) = @_;
return if (!$snapshot->is_current());
foreach my $child ($domain->list_all_snapshots(0)) {
	my $doc =
		Cloudmin::Libvirt::parse_xml_document(
			$child->get_xml_description(0));
	die "Delete the child snapshots before deleting the current restore point\n"
		if (
			$doc->findvalue(
				'/domainsnapshot/parent/name') eq
			$snapshot->get_name());
	}
}

# snapshot_xml(request) Explicitly excludes memory and read-only media, and
# includes every other disk.
sub snapshot_xml
{
my ($r) = @_;
my $escape = \&Cloudmin::Libvirt::xml_escape;
return '<domainsnapshot><name>'.$escape->($r->{'snapshot'}).
       '</name><description>'.
       $escape->($r->{'description'}).
       '</description><memory snapshot="no"/><disks>'.
       join('',
	    map { '<disk name="'.$escape->($_->{'target'}).'" snapshot="'.
			($_->{'readonly'}
				? 'no"/>'
				: $r->{'native_lvm'}
					? 'manual"/>'
					: 'external"><driver type="qcow2"/><source file="'.
			 $escape->($_->{'overlay'}).
			 '"/></disk>') } @{$r->{'disks'}}).
       '</disks></domainsnapshot>';
}

# revert_disks(snapshot) Libvirt records fresh overlay paths after a
# successful external restore.
sub revert_disks
{
my ($snapshot) = @_;
my $doc =
	Cloudmin::Libvirt::parse_xml_document($snapshot->get_xml_description(
		0));
return join(
	'',
	map { $_->toString() } $doc->findnodes('/domainsnapshot/revertDisks'));
}

# native_volumes(self, adapter, snapshot, [deleting]) Resolves logical volumes
# recorded in the journal. Native metadata alone never authorizes access
# to a logical volume.
sub native_volumes
{
my ($self, $adapter, $snapshot, $deleting) = @_;
my $name = $snapshot->get_name();
die "Unmanaged LVM snapshot\n" if ($name !~ /\Acloudmin-([a-f0-9]{32})\z/);
my $job = $self->{'jobs'}->get($1) || die "LVM snapshot journal is missing\n";
die "The LVM snapshot is incomplete\n"
	if (!$job->{'resources'}->{'native_complete'});
my @volumes;
foreach my $saved (@{$job->{'resources'}->{'native_volumes'} || [ ]}) {
	my (undef, $volume) = $adapter->volume(@$saved{qw(pool name key)});
	# Deletion can resume after removing some LVs, and may
	# discard unhealthy ones.
	next if (!$volume && $deleting);
	die "An LVM snapshot disk is missing\n" if (!$volume);
	$volume->snapshot_health() if (!$deleting);
	push(@volumes, [ $saved, $volume ]);
	}
die "The LVM snapshot has no disks\n" if (!@volumes && !$deleting);
return @volumes;
}

# resume_native(self, id, domain) Releases the snapshot pause recorded by this
# job. Only the running guest paused by this job is resumed;
# stopped guests stay off.
sub resume_native
{
my ($self, $id, $domain) = @_;
my $job = $self->{'jobs'}->get($id);
if ($job->{'resources'}->{'native_pause'}) {
	# Clear pause ownership only after resume succeeds or no pause remains.
	my ($state) = $domain->get_state();
	$domain->resume() if ($state == 3);
	$self->{'jobs'}->update($id,
				sub { delete($_[0]->{'resources'}->{'native_pause'}); });
	}
$self->thaw($id, $domain);
}

# apply_native(self, id, adapter, domain, [snapshot], [capture]) handles LVM
# copies. Guest-agent freeze and a CPU pause coordinate native disk snapshots.
# Restores copy into the original LVs, preserving their UUIDs and other
# snapshots. snapshot supplies existing metadata for restore/delete; capture
# defaults false and creates temporary copies for cloning, backup or
# reusable-image capture.
sub apply_native
{
my ($self, $id, $adapter, $domain, $snapshot, $capture) = @_;
my $jobs = $self->{'jobs'};
my $job = $jobs->get($id);
my $r = $job->{'request'};
if ($capture || $r->{'operation'} eq 'snapshot_create') {
	# Permanent restore points and temporary captures share
	# allocation ordering.
	die "An interrupted LVM snapshot needs recovery\n" if ($snapshot);
	my @disks = grep { !$_->{'readonly'} } @{$r->{'disks'}};
	if ($domain->is_active()) {
		# Host snapshots cannot flush QEMU's writeback cache. Live
		# capture needs direct I/O or synchronous caching; other cache
		# modes require shutdown.
		my $live =
			Cloudmin::Libvirt::parse_xml_document(
				$domain->get_xml_description(0));
		foreach my $disk (@disks) {
			my ($node) =
				grep { $_->findvalue(
					'target/@dev') eq $disk->{'target'} }
				$live->findnodes('/domain/devices/disk');
			die "Shut down the virtual machine before snapshotting disks with pending attachment changes or a writeback cache\n"
				if (!$node ||
				    $node->findvalue(
					    'driver/@cache') !~ /\A(?:none|directsync|writethrough)\z/ ||
				    Cloudmin::VMManage::file_identity(
					    $node->findvalue(
						    'source/@dev')) ne $disk->{'volume'}->{'identity'});
			}
		}
	my @intents = map { { pool => $_->{'volume'}->{'pool'},
			      name => "cloudmin-$id-".$_->{'target'}, target =>
									      $_->{'target'},
			      origin => $_->{'volume'} } } @disks;
	# Save every destination before libvirt or LVM can change anything.
	$jobs->update($id, sub {
		$_[0]->{'resources'}->{'native_volumes'} = \@intents;
		$_[0]->{'resources'}->{'native_pause'} = $domain->is_active()
			? 1
			: 0;
		$_[0]->{'resources'}->{'quiescing'} = 1
			if ($r->{'mode'} eq 'prepared');
		});
	my $ok = eval {
		# LVM drains each origin's block I/O during the snapshot. Freeze
		# filesystems before pausing so the guest agent can finish
		# flushing writes.
		if ($domain->is_active()) {
			$domain->fs_freeze([ ], 0)
				if ($r->{'mode'} eq 'prepared');
			$domain->suspend();
			}
		foreach my $i (0 .. $#intents) {
			# Revalidate each origin and record its copy's UUID
			# before the next disk.
			my $intent = $intents[$i];
			my $origin = $intent->{'origin'};
			my (undef, $volume) =
				$adapter->volume(@$origin{qw(pool name key)});
			die "An LVM snapshot source is missing\n" if (!$volume);
			$volume->snapshot($intent->{'name'}, sub {
				my ($copy) = @_;
				$jobs->update($id, sub {
					$_[0]->{'resources'}->{'native_volumes'}->[$i]->{'key'} = $copy->get_key();
					});
				});
			}
		if (!$snapshot) {
			# LVM already took the snapshots. Publish only libvirt
			# history metadata, including the saved definition and
			# current parent for later restore.
			my $xml = snapshot_xml($r);
			my $details =
				'<state>disk-snapshot</state><creationTime>'.
				time().'</creationTime>'.
				$domain->get_xml_description(3);
			my ($parent) = grep { $_->is_current() }
				       $domain->list_all_snapshots();
			$details .= '<parent><name>'.
				    Cloudmin::Libvirt::xml_escape(
					    $parent->get_name()).
				    '</name></parent>' if ($parent);
			$xml =~ s{</domainsnapshot>\z}{$details</domainsnapshot>};
			$snapshot =
				$domain->create_snapshot($xml,
					1 | 2);    # REDEFINE | CURRENT
			}
		$jobs->update($id,
			      sub { $_[0]->{'resources'}->{'native_complete'} = 1; });
		1;
		};
	my $error = $@;
	if (!$ok) {
		# A failed multi-disk capture is never offered as a
		# valid restore point.
		my $clean = eval {
			$self->remove_native($id, $adapter, $domain);
			1;
			};
		$error .= "LVM snapshot cleanup failed: $@" if (!$clean);
		}
	my $resumed = eval { $self->resume_native($id, $domain); 1 };
	$error .= "Could not release the snapshot pause: $@" if (!$resumed);
	die $error if (!$ok || !$resumed);
	return;
	}
die "Snapshot not found\n" if (!$snapshot);
die "Snapshot ownership changed\n"
	if (!$self->record($domain, $snapshot)->{'managed'});
my @copies =
	$self->native_volumes($adapter, $snapshot,
			      $r->{'operation'} eq 'snapshot_delete');
if ($r->{'operation'} eq 'snapshot_restore') {
	# Restoring bytes in place preserves origin identities
	# and other snapshots.
	die "Shut down the virtual machine before restoring an LVM snapshot\n"
		if ($domain->is_active());
	require File::Temp;
	foreach my $item (@copies) {
		my ($saved, $copy) = @$item;
		my $origin = $saved->{'origin'};
		my (undef, $volume) =
			$adapter->volume(@$origin{qw(pool name key)});
		die "An LVM snapshot origin is missing\n" if (!$volume);
		my $work =
			File::Temp->newdir('cloudmin-lvm-restore-XXXXXXXX',
					   DIR =>
						   '/var/tmp');
		# Stage each full saved disk privately before
		# writing back to its origin.
		my $path = "$work/disk.raw";
		Cloudmin::LVM::copy_to_file($copy->get_path(), $path,
					    $copy->get_info()->{'capacity'});
		$volume->write_file($path);
		unlink($path) or
			die "Cannot remove restored disk staging file\n";
		}
	# Restore the saved hardware as well as its disks,
	# without changing identity.
	my $saved =
		Cloudmin::Libvirt::parse_xml_document(
			$snapshot->get_xml_description(1));
	my ($definition) = $saved->findnodes('/domainsnapshot/domain');
	die "Saved LVM snapshot configuration is missing\n" if (!$definition ||
								$definition->findvalue('uuid') ne $domain->get_uuid_string());
	$adapter->connect()->define_domain($definition->toString());
	# Record restore completion before making this point
	# current or restarting.
	$jobs->update($id, sub {
		$_[0]->{'resources'}->{'native_restored'} = 1;
		$_[0]->{'resources'}->{'native_restore_revision'} =
			revision($domain, 1);
		});
	$domain->create_snapshot($snapshot->get_xml_description(1),
				 1 | 2);    # REDEFINE | CURRENT
	}
else {
	# Deleting native copies leaves the guest's current
	# logical volumes intact.
	foreach my $item (reverse(@copies)) {
		my ($pool) = $adapter->volume(@{$item->[0]}{qw(pool name key)});
		Cloudmin::Images::assert_unused(undef, $adapter->connect(),
						$pool, $item->[1]);
		$item->[1]->delete();
		}
	$snapshot->delete(2);    # METADATA_ONLY; do not ask libvirt to merge
	# raw LVs.
	}
}

# remove_native(self, id, adapter, domain) Removes only snapshot volumes
# recorded in the journal. A lost allocation reply without a saved UUID requires
# inspection, not guessing.
sub remove_native
{
my ($self, $id, $adapter, $domain) = @_;
my $job = $self->{'jobs'}->get($id);
foreach my $saved (reverse(@{$job->{'resources'}->{'native_volumes'} || [ ]})) {
	# A retry may find completed removals; a surviving LV
	# needs its saved UUID.
	my ($pool, $volume) = $adapter->volume(@$saved{qw(pool name key)});
	next if (!$volume);
	die "An LVM snapshot allocation has no saved identity; inspect it before recovery\n"
		if (!$saved->{'key'});
	Cloudmin::Images::assert_unused(undef, $adapter->connect(), $pool,
					$volume);
	$volume->delete();
	}
my $snapshot = find_snapshot($domain, $job->{'request'}->{'snapshot'});
$snapshot->delete(2) if ($snapshot);
$self->{'jobs'}->update($id,
			sub { delete($_[0]->{'resources'}->{'native_volumes'}); });
}

# thaw(self, id, domain) Clears a journalled quiesce attempt only after thaw
# succeeds or the VM stops.
sub thaw
{
my ($self, $id, $domain) = @_;
my $job = $self->{'jobs'}->get($id);
return if (!$job->{'resources'}->{'quiescing'});
# A stopped guest has no running filesystems left to thaw.
if ($domain->is_active()) {
	my $ok = eval { $domain->fs_thaw([ ], 0); 1 };
	my $error = $@;
	die "Could not confirm that guest filesystems are thawed: $error"
		if (!$ok);
	}
$self->{'jobs'}->update($id,
			sub { delete($_[0]->{'resources'}->{'quiescing'}); });
}

# phase(self, id, step, state) Keeps stable progress rows when shutdown,
# snapshot and start span a retry.
sub phase
{
my ($self, $id, $step, $state) = @_;
return $self->{'jobs'}->update($id, sub {
	my ($job) = @_;
	die "Snapshot operation was cancelled\n"
		if ($job->{'cancel'} && !$job->{'resources'}->{'started'});
	$job->{'state'} = 'running';
	$job->{'phase'} = $step;
	$job->{'resources'}->{'started'} = 1;
	my ($event) = grep { $_->{'step'} eq $step } @{$job->{'events'} || [ ]};
	if ($event) {
		# Reopen the failed phase in place so progress
		# does not jump backwards.
		$event->{'state'} = $state;
		}
	# Append a new phase only once; retries update the
	# existing progress row.
	else {
		push(@{$job->{'events'}}, { step => $step, state => $state });
		}
	});
}

# shutdown_guest(self, id, domain) Waits for a normal guest shutdown; never
# falls back to forced power-off.
sub shutdown_guest
{
my ($self, $id, $domain) = @_;
my $jobs = $self->{'jobs'};
my $job = $jobs->get($id);
$self->phase($id, 'snapshot_shutdown', 'running');
if (!$job->{'resources'}->{'shutdown_requested'}) {
	# Persist the deadline before sending the asynchronous power request.
	$job = $jobs->update($id, sub {
		$_[0]->{'resources'}->{'shutdown_requested'} = 1;
		$_[0]->{'resources'}->{'shutdown_deadline'} =
			time() + ($self->{'shutdown_timeout'} // 120);
		});
	Cloudmin::Libvirt::log_call('Sys::Virt::Domain::shutdown',
				    { uuid => $job->{'request'}->{'uuid'} });
	$domain->shutdown();
	}
while ($domain->is_active()) {
	# A timeout ends this request; a delayed guest
	# shutdown may still finish.
	if (time() >= $job->{'resources'}->{'shutdown_deadline'}) {
		$jobs->update($id,
			      sub { $_[0]->{'resources'}->{'shutdown_aborted'} = 1; });
		die "The virtual machine did not shut down within two minutes. No snapshot change was made. It may still finish shutting down; check its power state\n";
		}
	sleep(1);
	}
my ($state, $reason) = $domain->get_state();
if ($state != 5 || $reason != 1) { # SHUTOFF / SHUTOFF_SHUTDOWN
	# An unrelated crash or force-off cannot count as a clean shutdown.
	$jobs->update($id,
		      sub { $_[0]->{'resources'}->{'shutdown_aborted'} = 1; });
	die "The virtual machine stopped without a clean shutdown. No snapshot change was made\n";
	}
$jobs->update($id, sub { $_[0]->{'resources'}->{'shutdown_complete'} = 1; });
$self->phase($id, 'snapshot_shutdown', 'done');
}

# restart_guest(self, id, domain) Starts only the completed result, including
# recovery after a lost start reply.
sub restart_guest
{
my ($self, $id, $domain) = @_;
my $jobs = $self->{'jobs'};
my $job = $jobs->get($id);
return
	if (!$job->{'request'}->{'restart'} ||
	    $job->{'resources'}->{'restart_complete'});
die "The saved configuration or snapshot history changed before restart. Inspect the virtual machine before recovering this job\n"
	if (revision($domain, 1) ne $job->{'resources'}->{'result_revision'});
$self->phase($id, 'snapshot_restart', 'running');
if (!$domain->is_active()) {
	# Never repeat snapshot creation or restore just
	# because starting failed.
	$jobs->update($id,
		      sub { $_[0]->{'resources'}->{'restart_requested'} = 1; });
	Cloudmin::Libvirt::log_call('Sys::Virt::Domain::create',
				    { uuid => $job->{'request'}->{'uuid'} });
	$domain->create();
	}
$jobs->update($id, sub { $_[0]->{'resources'}->{'restart_complete'} = 1; });
$self->phase($id, 'snapshot_restart', 'done');
}

# run(self, id) Records each planned libvirt change and checks its
# result after a lost reply.
sub run
{
my ($self, $id) = @_;
local $self->{'storage_cache'} = { };
my $jobs = $self->{'jobs'};
return if ($jobs->busy($id));
return $jobs->run_worker($id, sub {
	my $job = $jobs->get($id) || die "Job not found\n";
	return if ($job->{'state'} =~ /\A(?:complete|failed|cancelled)\z/);
	(sub {
		$job = $jobs->get($id);
		# Honor cancellation only before any journalled
		# operation has begun.
		if ($job->{'cancel'} && !$job->{'resources'}->{'started'}) {
			$jobs->update($id,
				      sub { $_[0]->{'state'} = 'cancelled'; });
			return;
			}
		my ($domain, $adapter);
		my $ok = eval {
			local $SIG{'TERM'} =
				sub {
					die "Snapshot operation was interrupted\n" };
			local $SIG{'ALRM'} =
				sub {
					die "Snapshot operation timed out; check Active Jobs\n" };
			alarm(3600);
			$job = $jobs->get($id);
			my $r = $job->{'request'};
			my $doc;
			($adapter, $domain, $doc) =
				$self->manager()->get_guest($r->{'uuid'});
			# Release only our recorded pause before
			# checking the guest's state.
			$self->resume_native($id, $domain)
				if ($r->{'native_lvm'});
			check_guest($domain, $doc);
			$self->thaw($id, $domain);
			if ($r->{'native_lvm'} &&
			    $r->{'operation'} eq 'snapshot_create' &&
			    $job->{'resources'}->{'native_volumes'} &&
			    !$job->{'resources'}->{'native_complete'}) {
				# An interrupted multi-disk capture must
				# be removed as a whole.
				$self->remove_native($id, $adapter, $domain);
				}
			my $snapshot = find_snapshot($domain,
						     $r->{'snapshot'});
			my $done = 0;
			if ($job->{'resources'}->{'snapshot_complete'}) {
				# A restart failure must not replay a
				# completed disk operation.
				die "The saved configuration or snapshot history changed; inspect the virtual machine before recovery\n"
					if (revision($domain,
						     1) ne $job->{'resources'}->{'result_revision'});
				$done = 1;
				}
			elsif ($job->{'resources'}->{'started'}) {
				# A lost reply after copying disks must not copy
				# them a second time just because the final
				# current-snapshot marker was not committed.
				if ($r->{'native_lvm'} &&
				    $r->{'operation'} eq 'snapshot_restore' &&
				    $job->{'resources'}->{'native_restored'} && $snapshot &&
				    !$domain->is_active() && !$snapshot->is_current()) {
					die "The restored virtual machine changed before recovery\n"
						if (revision($domain,
							     1) ne ($job->{'resources'}->{'native_restore_revision'} || ''));
					$domain->create_snapshot($snapshot->get_xml_description(1), 1 | 2);
					}
				# Libvirt history confirms file operations. LVM
				# also needs its durable copy/restore completion
				# marker before recovery can finish.
				$done = $snapshot && $self->record($domain,
								   $snapshot)->{'managed'} &&
					(!$r->{'native_lvm'} || $job->{'resources'}->{'native_complete'}) if ($r->{'operation'} eq 'snapshot_create');
				$done =
					!$snapshot if (
						$r->{'operation'} eq 'snapshot_delete');
				$done = $snapshot && !$domain->is_active() &&
					$snapshot->is_current() &&
					($r->{'native_lvm'}
						? $job->{'resources'}->{'native_restored'}
						: revert_disks($snapshot) ne ($r->{'before_revert'} || '')) if ($r->{'operation'} eq 'snapshot_restore');
				}
			if (!$done) {
				# Only a native partial-deletion marker permits
				# changed metadata. A refused merge must still
				# reject later out-of-band changes.
				my $retry_delete =
					$job->{'resources'}->{'started'} &&
					$r->{'operation'} eq 'snapshot_delete' &&
					$snapshot && $self->record($domain,
								   $snapshot)->{'pending'};
				my $stopping =
					$job->{'resources'}->{'shutdown_requested'};
				die "The virtual machine or snapshot history changed; reload the page\n" if (!$retry_delete &&
													     revision($domain, $stopping) ne ($stopping
														     ? $r->{'offline_revision'}
														     : $r->{'revision'}));
				$self->disks($adapter, $domain, $doc, 1);
				$self->check_history_storage($adapter, $domain,
							     $retry_delete || $r->{'operation'} eq 'snapshot_delete');
				if ($r->{'operation'} eq 'snapshot_create' &&
				    $r->{'shutdown'} &&
				    !$job->{'resources'}->{'started'} && eval { check_agent($domain); 1 }) {
					# The guest agent may have started while
					# this job was queued.
					$job = $jobs->update($id, sub {
						@{$_[0]->{'request'}}{qw(shutdown restart mode)} = ( 0, 0, 'prepared' );
						});
					$r = $job->{'request'};
					}
				check_agent($domain) if (
					$r->{'operation'} eq 'snapshot_create' && $r->{'mode'} eq 'prepared');
				if ($r->{'shutdown'}) {
					# Revalidate saved disks and hardware
					# after the guest finishes stopping.
					$self->shutdown_guest($id, $domain);
					die "The virtual machine or snapshot history changed during shutdown; no snapshot change was made\n"
						if (revision($domain,
							     1) ne $r->{'offline_revision'});
					$doc = Cloudmin::Libvirt::parse_xml_document($domain->get_xml_description(3));
					check_guest($domain, $doc);
					# Shutdown can take minutes; never reuse
					# the pre-shutdown inventory.
					%{$self->{'storage_cache'}} = ();
					$self->disks($adapter, $domain, $doc,
						     1);
					$self->check_history_storage($adapter,
								     $domain);
					}
				# Restore requires stopped disks even if an
				# outside client changed power state.
				if ($r->{'operation'} eq 'snapshot_restore') {
					die "Shut down the virtual machine before restoring a snapshot\n" if ($domain->is_active());
					}
				check_delete($domain,
					     $snapshot) if (
						     $r->{'operation'} eq 'snapshot_delete' && $snapshot);
				# Durable intent also prevents cancellation and
				# conflicting VM changes. Let libvirt report
				# actual support or permission failures here;
				# version numbers do not account for
				# distribution backports.
				$self->phase($id, $r->{'operation'}, 'running');
				$job = $jobs->update($id,
						     sub {
						$_[0]->{'resources'}->{'snapshot_started'} = 1; });
				if ($r->{'native_lvm'}) {
					# LVM keeps writes on the origin; no
					# external overlay merge applies.
					$self->apply_native($id, $adapter,
							    $domain, $snapshot);
					}
				elsif ($r->{'operation'} eq 'snapshot_create') {
					# Verify source identity again
					# immediately before libvirt
					# creates overlays.
					foreach my $disk (@{$r->{'disks'}}) {
						next if ($disk->{'readonly'});
						die "A snapshot source disk was replaced\n" if (Cloudmin::VMManage::file_identity($disk->{'volume'}->{'path'}) ne $disk->{'volume'}->{'identity'});
						die "An unfinished snapshot disk needs inspection; no disk was overwritten\n" if (-e $disk->{'overlay'} || -l $disk->{'overlay'});
						}
					# DISK_ONLY | ATOMIC
					my $flags = 16 | 128;
					if ($r->{'mode'} eq 'prepared') {
						# Libvirt uses the guest agent
						# to freeze and thaw filesystems
						# around the snapshot.
						$jobs->update($id,
							      sub { $_[0]->{'resources'}->{'quiescing'} = 1; });
						# QUIESCE; never retry
						# without preparation
						$flags |= 64;
						}
					Cloudmin::Libvirt::log_call('Sys::Virt::Domain::create_snapshot', { uuid => $r->{'uuid'}, name => $r->{'snapshot'}, flags => $flags });
					$domain->create_snapshot(snapshot_xml($r), $flags);
					# A successful quiesced call includes
					# libvirt's thaw. Keep the recovery
					# marker only when the reply
					# fails or is interrupted.
					$jobs->update($id,
						      sub { delete($_[0]->{'resources'}->{'quiescing'}); });
					}
				else {
					# Deleting a snapshot must merge its
					# data, never just its metadata.
					die "Snapshot not found\n" if (!$snapshot);
					die "Snapshot ownership changed\n" if (!$self->record($domain, $snapshot)->{'managed'});
					my $method = $r->{'operation'} eq 'snapshot_delete'
						? 'delete'
						: 'revert_to';
					Cloudmin::Libvirt::log_call('Sys::Virt::DomainSnapshot::'.$method, { uuid => $r->{'uuid'}, name => $r->{'snapshot'}, flags => 0 });
					$snapshot->$method(0);
					}
				}
			if (!$job->{'resources'}->{'snapshot_complete'}) {
				# Record completion before booting; restore is
				# destructive if repeated.
				my $result_revision = revision($domain, 1);
				$jobs->update($id, sub {
					$_[0]->{'resources'}->{'snapshot_complete'} = 1;
					$_[0]->{'resources'}->{'result_revision'} = $result_revision;
					});
				}
			$self->phase($id, $r->{'operation'}, 'done');
			$self->restart_guest($id, $domain);
			alarm(0);
			$self->complete($id);
			1;
			};
		my $error = $@;
		alarm(0);
		if (!$ok) {
			# Preserve uncertain state and the reservation until
			# recovery confirms it.
			my $thawed =
				eval { $self->resume_native($id, $domain)
					if ($domain); 1 };
			$error .= $@ if (!$thawed);
			$job = $jobs->get($id);
			my $resources = $job->{'resources'};
			my $pending = $resources->{'started'} ? 1 : 0;
			if ($pending && $domain && $thawed) {
				# An unchanged failed create with no overlays
				# has nothing to recover.
				my $r = $job->{'request'};
				my $unchanged =
					eval {
						$r->{'operation'} eq 'snapshot_create' &&
							!@{$resources->{'native_volumes'} || [ ]} &&
							sha256_hex($domain->get_xml_description(3)) eq $r->{'config_revision'} &&
							!find_snapshot($domain,
								       $r->{'snapshot'}) &&
							!grep { !$_->{'readonly'} && $_->{'overlay'} && (-e $_->{'overlay'} || -l $_->{'overlay'}) } @{$r->{'disks'}} };
				$pending = 0 if ($unchanged &&
						 (!$resources->{'shutdown_requested'} ||
						  $resources->{'shutdown_complete'} || $resources->{'shutdown_aborted'}));
				}
			# A refused or timed-out shutdown made no
			# disk change to recover.
			$pending = 0
				if ($resources->{'shutdown_aborted'} &&
				    !$resources->{'snapshot_started'});
			$pending = 0
				if ($resources->{'shutdown_complete'} &&
				    !$resources->{'snapshot_started'} && $thawed);
			$error .= "The snapshot change completed, but the virtual machine could not be started. Use recovery to retry starting it\n"
				if ($resources->{'snapshot_complete'} &&
				    $job->{'request'}->{'restart'} &&
				    !$resources->{'restart_complete'});
			$error .= "The virtual machine is stopped. Review the error before starting it\n"
				if ($resources->{'shutdown_complete'} &&
				    !$resources->{'snapshot_complete'} &&
				    $domain && !$domain->is_active());
			my $failed = $jobs->update($id, sub {
				$_[0]->{'state'} = 'failed'; $_[0]->{'error'} =
					"$error";
				$_[0]->{'cleanup_pending'} = $pending;
				my ($event) =
					grep { $_->{'state'} eq 'running' } @{$_[0]->{'events'} || [ ]};
				# Mark the phase that failed without losing
				# completed progress rows.
				if ($event) { $event->{'state'} = 'failed'; }
				# Failures before a phase starts still need a
				# visible progress entry.
				else {
					push(@{$_[0]->{'events'}},
					     { step => $_[0]->{'phase'} ||
						       $_[0]->{'request'}->{'operation'},
					       state => 'failed' });
					}
				});
			eval { $jobs->audit('manage_failed', $failed); };
			}
		})->();
	});
}

# complete(self, id) Commits the result before audit output, so logging failure
# cannot undo success.
sub complete
{
my ($self, $id) = @_;
my $job = $self->{'jobs'}->update($id, sub {
	$_[0]->{'state'} = 'complete'; $_[0]->{'cleanup_pending'} = 0;
	$_->{'state'} = 'done' foreach @{$_[0]->{'events'}};
	delete($_[0]->{'error'});
	});
my $ok =
	eval { $self->{'jobs'}->audit($job->{'request'}->{'operation'},
				      $job); 1 };
$self->{'jobs'}->update($id,
			sub { $_[0]->{'audit_warning'} =
		'Could not write the completion audit log'; }) if (!$ok);
return 1;
}

1;
