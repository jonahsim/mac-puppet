#!/bin/zsh -f
# Runs as root. Decides whether the Mac must stay awake (pmset disablesleep),
# from the chosen mode, the phone session, battery and internet reachability.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
zmodload zsh/datetime

STATE_DIR=${MPS_STATE_DIR:-/var/db/macpocket-sleep}

INTERVAL=10         # seconds between checks
GRACE=300           # seconds after losing the phone or internet
STOP_AT=40          # on battery alone, stop at this percentage...
RESUME_AT=45        # ...and start again at this one
CHARGING_ABOVE=10   # while charging, stay awake above this percentage

# MARK: The Mac (replaced by fakes in test.sh)

# Anyone but root may have written the mode file: accept three words only.
read_mode() {
    local word=
    read -r word < $STATE_DIR/mode 2>/dev/null
    case $word in
        on|off|auto) mode=$word ;;
        *) mode=auto ;;
    esac
}

# "charging" is what macOS reports, not merely being plugged in.
read_power() { parse_power "$(pmset -g batt)" }

parse_power() {
    [[ $1 =~ '([0-9]+)%; ([^;]+);' ]] || return 1
    percent=$match[1]
    [[ $match[2] == (charging|finishing charge) ]] && charging=1 || charging=0
}

check_online() {
    [[ $(curl -s -m 5 http://captive.apple.com/hotspot-detect.html) == *'<TITLE>Success</TITLE>'* ]]
}

# ScreenWake holds this assertion for authenticated Video and Trackpad sessions
# on every route. Ignore the separate, short-lived UserIsActive assertion.
phone_connected() {
    pmset -g assertions | grep -Eq '\(Mac Puppet Helper\): .*PreventUserIdle(Display|System)Sleep named: "Mac Puppet phone connected"'
}

lid_shut() { ioreg -r -k AppleClamshellState -d 4 | grep -q '"AppleClamshellState" = Yes' }
sleep_disabled() { pmset -g | grep -Eq 'SleepDisabled[[:space:]]+1' }
set_sleep_disabled() { pmset -a disablesleep $1 }
sleep_now() { pmset sleepnow >/dev/null }
log() { print -r -- "$(strftime '%Y-%m-%d %H:%M:%S' $EPOCHSECONDS) $*" }

# MARK: Decision

reset_state() {
    percent=0 charging=0 high= last_online=0 previous=0 phone=0 disconnected=0
}

# One check at time $1 (seconds since 1970).
step() {
    local now=$1 current=0 want=0 online=0 reason
    sleep_disabled && current=1

    # Just started, or the Mac slept in between: if it is being held awake,
    # give the network the full grace period to come back.
    if (( previous == 0 || now - previous > 30 )); then
        (( previous )) && log "Resumed after $(( now - previous ))s"
        (( current )) && last_online=$now
    fi
    previous=$now

    read_mode
    if read_power; then
        (( percent <= STOP_AT )) && high=0
        (( percent >= RESUME_AT )) && high=1
        [[ -n $high ]] || high=$(( percent > STOP_AT ))
    fi

    # Never block a connection on a network probe. Recheck after a slow
    # probe before letting a shut Mac sleep.
    if phone_connected; then
        phone=1
    else
        if (( phone )); then
            phone=0 disconnected=$now
        fi
        check_online && last_online=$now
        phone_connected && phone=1
        read_mode
    fi
    (( last_online && now - last_online < GRACE )) && online=1

    case $mode in
        on) want=1 reason="always awake" ;;
        off) want=0 reason="normal sleep" ;;
        auto)
            if (( phone )); then
                want=1 reason="phone connected"
            elif (( disconnected && now - disconnected < GRACE )); then
                want=1 reason="waiting for phone to reconnect"
            elif (( ! online )); then
                reason="offline"
            elif (( charging && percent > CHARGING_ABOVE )); then
                want=1 reason="online, charging at $percent%"
            elif (( ${high:-0} )); then
                want=1 reason="online, battery $percent%"
            else
                reason="battery too low ($percent%)"
            fi ;;
    esac

    if (( want != current )); then
        if set_sleep_disabled $want; then
            log "Keep awake $( (( want )) && print on || print off ): $mode mode, $reason"
            # Releasing a Mac that is already shut doesn't by itself sleep it.
            if (( ! want )) && lid_shut; then
                log "Lid is shut: sleeping now"
                sleep_now
            fi
        else
            log "Could not change disablesleep"
            want=$current
        fi
    fi

    print -r -- "$now|$mode|$want|$reason" > $STATE_DIR/status
}

# MARK: Loop

[[ -n $MPS_TEST ]] && return

reset_state
log "Started"
while true; do
    step $EPOCHSECONDS
    # React promptly to a new session or a mode change.
    seen=$mode
    for (( waited = 0; waited < INTERVAL; waited += 2 )); do
        sleep 2
        read_mode
        [[ $mode == $seen ]] || break
        if phone_connected; then
            (( phone )) || break
        else
            (( phone )) && break
        fi
    done
done
