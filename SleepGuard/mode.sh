#!/bin/zsh -f
# Sets or shows the keep-awake mode. Usage: mode.sh [auto|on|off|status]
zmodload zsh/datetime
STATE_DIR=${MPS_STATE_DIR:-/var/db/macpocket-sleep}

case ${1:-status} in
    auto|on|off)
        print -r -- $1 >| $STATE_DIR/mode || exit 1
        # Wait for the background job to act on it.
        for attempt in {1..30}; do
            [[ $(<$STATE_DIR/status) == *"|$1|"* ]] 2>/dev/null && break
            sleep 0.5
        done ;;
    status) ;;
    *) print -u2 "Usage: $0 [auto|on|off|status]"; exit 2 ;;
esac

IFS='|' read -r checked mode awake reason < $STATE_DIR/status 2>/dev/null || {
    print "The keep-awake job has not run yet."
    exit 1
}
case $mode in
    auto) print "Mode: auto" ;;
    on) print "Mode: always awake (nosleep)" ;;
    off) print "Mode: normal sleep (yessleep)" ;;
esac
(( awake )) && print "Keeping the Mac awake: yes ($reason)" || print "Keeping the Mac awake: no ($reason)"
if (( EPOCHSECONDS - checked > 60 )); then
    print "Warning: last checked $(( EPOCHSECONDS - checked ))s ago; the job may not be running."
fi
