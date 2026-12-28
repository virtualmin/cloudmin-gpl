# Common Cloudmin module setup and public functions.

# Make WebminCore available when the CGI runs from this module's directory.

BEGIN
{
push(@INC, '..');
}

use strict;
use warnings;
no warnings 'once';
use WebminCore;

our (%access, %config, %text);
our ($module_config_directory, $module_name, $module_root_directory,
     $module_var_directory);

# Load Webmin's configuration, language, and module access controls.
init_config();
%access = get_module_acl();
$config{'libvirt_uri'} ||= 'qemu:///system';

require "$module_root_directory/cloudmin-core.pl";
# Set up output callbacks and the backup SSH directory for this request.
require "$module_root_directory/cloudmin-print.pl";
require "$module_root_directory/cloudmin-backups-lib.pl";

1;
