# MiniServ can load these libraries before it knows the current user.
# Load settings and permissions in server-manager-lib.pl for each request.
use strict;
use warnings;
use File::Basename ();
our $module_root_directory;
local $module_root_directory = File::Basename::dirname(__FILE__);

require "$module_root_directory/cloudmin-license-lib.pl";
require "$module_root_directory/server-manager-lib-funcs.pl";
require "$module_root_directory/cloudmin-pages.pl";
require "$module_root_directory/cloudmin-lib.pl";
require "$module_root_directory/cloudmin-tab-lib.pl";
require "$module_root_directory/cloudmin-notifications-lib.pl";

1;
