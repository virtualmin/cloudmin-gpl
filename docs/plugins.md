# Cloudmin 10 plugin API

A Cloudmin plugin is a Webmin module with a `cloudmin_feature.pl` file. Webmin loads the file in the module's Perl package. Define `plugin_desc` and at least one extension hook. The `features` API lists each module’s supported extension points in `hooks`. End the file with `1;`. Use Webmin's module library for its configuration, language and permissions.

The [hook reference](../cloudmin_feature_api.pl) lists the arguments and return values for each function. Implement only the hooks you need. Plugins run with the privileges of the Cloudmin process. Install only trusted modules.

## Try the example

The [CPU policy example](../examples/cpu-policy/cloudmin_feature.pl) limits the initial CPU count for new machines and clones. Existing machines and later hardware edits are unaffected.

Copy the entire [cpu-policy directory](../examples/cpu-policy) alongside `server-manager` in the Webmin installation. Give the host administrator access to the `cpu-policy` module. Run these commands on the Cloudmin host with a valid plan ID.

```sh
cloudmin list-features
cloudmin modify-feature --feature plugin:cpu-policy --enabled yes
cloudmin get-plan-features --plan PLAN_ID
cloudmin modify-plan-features --plan PLAN_ID --plugin-field cpu-policy:max=4
```

On a host with at least five logical CPUs, a creation preview requesting five CPUs reports the plan's four-CPU limit. On smaller hosts, Cloudmin reports the host's CPU limit first.

Setting `cpu-policy:max` to zero removes the plan's limit. Disabling the plugin suspends enforcement and keeps the saved values. See the [machine API](machine_creation_api.md) for JSON requests and grants.

## Discovery and settings

| Hook | Contract |
| --- | --- |
| `plugin_desc()` | Required. Return a plain-text name. |
| `plugin_check()` | Called when enabling the plugin. Return an error message to reject the entire save or `undef` to allow it. |
| `feature_vms()` | Return a list of assigned VM UUIDs. Cloudmin counts each existing machine once, including stopped machines. Without this hook the count is zero. |
| `settings_links()` | Return a list of hash references with `title` and `link` for host administrators. |
| `server_actions($server)` | Return a list of hash references with `desc` and `link` for the selected VM. |
| `theme_sections()` | Return a list of dashboard sections with `name`, `title`, `html` and audience flags `for_master` or `for_owner`. |

Discovery and usage queries work while a plugin is disabled. Keep them free of side effects. Disabling a plugin stops its other callbacks and keeps its assignments. The plugin maintains its own assignment data.

If an enabled plugin fails to compile, Cloudmin blocks new VMs and clones. Its machine count is unavailable until it loads again. An administrator with module access can clear its checkbox or run `cloudmin modify-feature --feature plugin:MODULE --enabled no` to disable it.

Cloudmin checks Webmin module access before showing links, dashboard sections and plan controls. Delegated users see only owner sections and actions for VMs they can view. Each linked CGI must check its own permissions and the VM assignment again. Enabling a plugin never adds it to a customer's Webmin modules.

Use plain text for titles and descriptions. Dashboard HTML and form rows are trusted markup. Escape user data with Webmin's UI helpers.

## Navigation links

Use `settings_links` for host settings. Administrators who can edit features see these links even when the host has no VMs. Use `server_actions` for the selected VM. Cloudmin calls it again when the selection changes. Return one hash reference per link, or an empty list to hide the links.

Links open in Cloudmin by default. Set `target => '_blank'` to open a new tab. Cloudmin also accepts `_new`. A relative path such as `report.cgi` resolves inside the plugin module. The Cloudmin 9 paths `/my-module/report.cgi` and `../my-module/report.cgi` also work. External URLs and links to other modules are ignored.

```perl
sub settings_links
{
return { title => 'Report settings', link => 'edit_config.cgi' };
}

sub server_actions
{
my ($server) = @_;
my $id = $server->{'uuid'};
return { desc => 'VM report', link => "report.cgi?id=$id" },
       { desc => 'Print report', link => "print.cgi?id=$id", target => '_blank' };
}
```

## Resource plans

The plan argument is a private hash of the plugin's settings. Use scalar values and prefix form input names with the module name to avoid collisions. The same record backs the browser, local CLI and HTTP API. Do not store secrets in plan fields.

| Hook | Contract |
| --- | --- |
| `show_plan_inputs($plan, $new)` | Return Webmin table rows for the plugin's section. |
| `parse_plan_inputs($plan, $new, $input)` | Validate the form and update the supplied hash. Raise an error to cancel the save. Define both form hooks together. |
| `list_plan_fields($plan)` | Return a list of hash references with `id`, `desc`, `value` and `vdesc`. Use a unique field ID within your module. |
| `save_plan_fields($plan, $fields)` | Apply changes to fields published by `list_plan_fields`. Return an error message on failure or `undef` on success. Omit this hook for read-only fields. |

Cloudmin uses the two form hooks together. Both receive `$new`, which is true when creating or copying a plan. New plans inherit the default plan's plugin values. A copy inherits the source plan's values.

The CLI and HTTP API edit existing plans. Only fields published by `list_plan_fields` can be changed. An account with the corresponding host-wide plan grant can use these fields without an interactive module login.

Keep parsing and validation free of external writes. Cloudmin validates all fields before saving the plan and includes plugin values in the revision check. A failed save leaves the old settings in place.

## VM validation and events

Host hooks run for enabled plugins across the browser, CLI, API and workers. They apply even when the caller has no interactive access to the plugin.

- `validate_new_server($server, $plan)` checks a request to create or clone a VM before submission. The plan contains this plugin's settings for the selected plan or the host default. Return a message to reject the request or `undef` to accept it. The preview and submission can both run this check. Do not allocate resources here.
- `on_server_operation_success($operation, $server, $job_id)` runs when an operation succeeds. A worker supplies a job ID. Immediate changes have no job ID. Keep callbacks short and avoid starting another operation from inside a callback.

A failed callback leaves the completed operation intact. For immediate changes, the CLI prints a warning to standard error when it has a terminal. Webmin suppresses warnings for commands run without a terminal. Detached workers discard standard error.

Every hook gets a fresh VM record. A stored VM has `uuid` and the matching `id`. Creation checks can run before an ID exists. When available, `name` and `host` identify the VM by name. `manager` is `kvm`. Inventory records include `state`, `status`, `active`, `vcpus` and `memory_kib`. Creation records include `cpus`, `memory_mib`, `disk_gib`, `template` and `plan` when available. Clones include `source_uuid`. The record excludes passwords, hashes, SSH keys, setup scripts and domain XML.

| Operation | When the plugin runs |
| --- | --- |
| `create`, `clone`, `restore`, `delete` | Once the worker records success. Cancelling before creation commits sends neither `create` nor `delete`. Removing the VM during subsequent software setup sends `delete`. |
| `software` | Optional software setup completes after creation. |
| `update`, disk, interface and media operations, `power_cycle` | The job completes. A batch of hardware changes produces one `update` event. |
| `snapshot_create`, `snapshot_restore`, `snapshot_delete`, `backup`, `capture_image` | The corresponding job completes. |
| `start`, `shutdown`, `reboot`, `suspend`, `resume`, `force_off`, `reset`, `autostart` | The hypervisor accepts the request. The hook receives the previous VM state. For example, a guest may still be running when the hook reports `shutdown`. |
| `reset_password` | The guest accepts a password change. |
| `create_webmin_login`, `reset_webmin_login`, `remove_webmin_login` | Each event includes `uuid` and `webmin_user`. Create and remove events report access to one VM, even when the login is shared. A rollback can remove that access before VM creation finishes. Resetting a shared login's password triggers one event with the VM UUID from the request. |

Notifications are best effort. Retrying an accepted job reuses it. Cloudmin does not replay missed notifications after a crash or while a plugin is disabled. Use the VM UUID, operation and job ID to identify an event. Keep persistent assignment data in the module and reconcile it against the host inventory as needed.

## Porting from Cloudmin 9

Remove the `$new` argument from `list_plan_fields` and `save_plan_fields`. The field array is now the second argument to `save_plan_fields`. Keep `$new` in both form hooks.

The settings, actions, dashboard and plan hooks retain their names. VM IDs are libvirt UUIDs. Check the current power state instead of the old Webmin connectivity statuses. Cloudmin groups links by VM or host and ignores old category and icon hints. Move plugin-specific plan values into the supplied hash. Cloudmin does not import old plan or owner files.

In Cloudmin 10, one Webmin login can give a customer access to several VMs on the same host. Webmin controls which modules the customer can use. Use plan validation for provisioning rules and login events for account notifications.

Cloudmin 10 has no system-owner editor or master replication service, so it never calls the Cloudmin 9 hooks `owner_modules`, `show_owner_inputs`, `parse_owner_inputs`, `list_owner_fields`, `save_owner_fields`, `apply_owner_plan`, `replication_dirs` or `replication_files`.
