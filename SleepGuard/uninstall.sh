#!/bin/zsh -f
# Removes the keep-awake job and returns the Mac to normal sleep: sudo ./uninstall.sh
if (( EUID != 0 )); then
    print -u2 "Run with sudo: sudo $0"
    exit 1
fi
label=dev.personal.macpocket.sleep
launchctl bootout system/$label 2>/dev/null
rm -f /Library/LaunchDaemons/$label.plist /var/log/macpocket-sleep.log
rm -rf "/Library/Application Support/MacPocketSleep" /var/db/macpocket-sleep
pmset -a disablesleep 0
print "Removed; sleep is back to normal. Also remove the sleep aliases from ~/.zshrc."
