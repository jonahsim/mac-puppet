#!/bin/zsh -f
# Installs or updates the keep-awake job. Run from your own account: sudo ./install.sh
set -e
if (( EUID != 0 )) || [[ -z $SUDO_USER ]]; then
    print -u2 "Run with sudo from your own account: sudo $0"
    exit 1
fi
source_dir=${0:A:h}
program_dir="/Library/Application Support/MacPocketSleep"
state_dir=/var/db/macpocket-sleep
label=dev.personal.macpocket.sleep
plist=/Library/LaunchDaemons/$label.plist

# Everything root runs or writes lives where only root can change it. The one
# exception is the mode file, which you may edit but not replace.
install -d -o root -g wheel -m 755 "$program_dir" $state_dir
install -o root -g wheel -m 755 $source_dir/daemon.sh $source_dir/mode.sh "$program_dir"
install -o root -g wheel -m 644 $source_dir/$label.plist $plist
[[ -f $state_dir/mode ]] || print auto > $state_dir/mode
chown $SUDO_USER $state_dir/mode
chmod 644 $state_dir/mode

launchctl bootout system/$label 2>/dev/null || true
# Unloading takes a moment, and loading fails until it has finished.
for attempt in {1..10}; do
    launchctl bootstrap system $plist 2>/dev/null && break
    sleep 1
done
launchctl print system/$label >/dev/null
sleep 8
"$program_dir/mode.sh" status
