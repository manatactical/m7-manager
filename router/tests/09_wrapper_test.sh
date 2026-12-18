#!/bin/sh
# SSH wrapper: whitelist, and a successful command's output is passed through before the status.
. "$(dirname "$0")/lib.sh"

# Fake glbattlimit that echoes its arguments, in place of /usr/bin/glbattlimit.
printf '#!/bin/sh\necho "ran: $*"\n' > "$root/fake"; chmod +x "$root/fake"
sed "s#^G=.*#G=$root/fake#" "$here/../glbattlimit-ssh" > "$root/wrap"
wrap() { SSH_ORIGINAL_COMMAND=$1 $SH "$root/wrap"; }

expect "drain on output then status" "$(wrap 'drain on')" "ran: drain on
ran: status"
expect "uninstall: exec, no status" "$(wrap uninstall)" "ran: uninstall"
expect "full off passes" "$(wrap 'full off')" "ran: full off
ran: status"
expect "status only" "$(wrap status)" "ran: status"
expect "rejected" "$(wrap 'on 100; reboot')" "ERROR: command not allowed"
expect "rejected glob" "$(wrap 'on 5* gui')" "ERROR: command not allowed"

printf '#!/bin/sh\necho "refused: $*"; exit 1\n' > "$root/fake"
expect "failure prints output only" "$(wrap off)" "refused: off"

finish 09_wrapper_test
