#!/bin/zsh -f
# Checks the decisions in daemon.sh against a pretend Mac. Changes nothing.
export MPS_TEST=1 MPS_STATE_DIR=$(mktemp -d)
source ${0:A:h}/daemon.sh

failures=0

# MARK: Reading real command output (before the fakes replace the readers)
reads() {  # status text from pmset, expected percent and charging
    local line=" -InternalBattery-0 (id=1)\t$1 present: true"
    percent=- charging=-
    parse_power "Now drawing from 'AC Power'"$'\n'"$line"
    if [[ "$percent $charging" == "$2 $3" ]]; then
        print "ok    reads '$1'"
    else
        print "FAIL  reads '$1': got $percent $charging, expected $2 $3"
        (( failures += 1 ))
    fi
}
reads '45%; charging; 1:20 remaining' 45 1
reads '99%; finishing charge; 0:10 remaining' 99 1
reads '80%; AC attached; not charging' 80 0
reads '50%; discharging; 3:00 remaining' 50 0
reads '100%; charged; 0:00 remaining' 100 0

check() {  # name, wanted exit status, command
    local got=0
    $3 || got=1
    if (( got == $2 )); then print "ok    $1"; else print "FAIL  $1"; (( failures += 1 )); fi
}
ioreg() { print "  |   \"AppleClamshellState\" = $fake_text" }
fake_text=Yes; check "reads lid shut" 0 lid_shut
fake_text=No; check "reads lid open" 1 lid_shut
pmset() { print " SleepDisabled\t\t$fake_text" }
fake_text=1; check "reads disablesleep 1" 0 sleep_disabled
fake_text=0; check "reads disablesleep 0" 1 sleep_disabled
pmset() { print -r -- "   pid 123(Mac Puppet Helper): [0x0123] 00:02:05 $fake_text named: \"Mac Puppet phone connected\"  " }
fake_text=PreventUserIdleDisplaySleep; check "recognizes display assertion" 0 phone_connected
fake_text=PreventUserIdleSystemSleep; check "recognizes system assertion" 0 phone_connected
fake_text=UserIsActive; check "ignores wake event" 1 phone_connected
unfunction ioreg pmset

# MARK: Pretend Mac
read_power() { percent=$fake_percent; charging=$fake_charging }
check_online() { (( during_probe )) && fake_phone=1; (( fake_online )) }
phone_connected() { (( fake_phone )) }
lid_shut() { (( fake_lid )) }
sleep_disabled() { (( fake_disabled )) }
set_sleep_disabled() { fake_disabled=$1 }
sleep_now() { (( slept += 1 )) }
log() { : }

fresh() {  # a newly started job on a healthy Mac
    reset_state
    fake_phone=0 during_probe=0
    clock=1000 fake_percent=80 fake_charging=0 fake_online=1 fake_lid=0 fake_disabled=0 slept=0
    print auto > $MPS_STATE_DIR/mode
}
after() { (( clock += $1 )); step $clock }  # advance and check
run_for() { local t; for (( t = 0; t < $1; t += 10 )); do after 10; done }
expect() {  # name, keep-awake, times put to sleep
    if (( fake_disabled == $2 && slept == $3 )); then
        print "ok    $1"
    else
        print "FAIL  $1: awake=$fake_disabled slept=$slept, expected $2 $3"
        (( failures += 1 ))
    fi
}

fresh; after 10; expect "online on battery at 80%" 1 0
fresh; fake_percent=39; after 10; expect "39% not charging" 0 0
fresh; fake_percent=39 fake_charging=1; after 10; expect "39% charging" 1 0
fresh; fake_percent=11 fake_charging=1; after 10; expect "11% charging" 1 0
fresh; fake_percent=10 fake_charging=1; after 10; expect "10% charging" 0 0
fresh; fake_percent=42; after 10; expect "starting at 42%" 1 0
fresh; fake_percent=40; after 10; expect "starting at 40%" 0 0

fresh; after 10; fake_percent=41; after 10; expect "falling to 41%" 1 0
fake_percent=40; after 10; expect "falling to 40%" 0 0
fake_percent=44; after 10; expect "back to 44% stays off" 0 0
fake_percent=45; after 10; expect "back to 45% resumes" 1 0

fresh; fake_lid=1; after 10; fake_percent=40; after 10; expect "lid shut, battery runs low: sleeps" 0 1
after 10; expect "does not ask twice" 0 1

fresh; fake_lid=1; after 10; fake_online=0; run_for 290; expect "offline under 5 minutes" 1 0
after 10; expect "offline 5 minutes, lid shut" 0 1
fake_online=1; after 600; expect "back online at a later wake" 1 1

fresh; fake_phone=1 fake_online=0 fake_lid=1 fake_percent=25
run_for 900; expect "direct Wi-Fi stays awake offline even on low battery" 1 0
fake_phone=0; after 10; run_for 290; expect "five-minute reconnect window" 1 0
fake_phone=1; after 10; expect "reconnect before sleep" 1 0
fake_phone=0; after 10; run_for 300; expect "shut lid sleeps five minutes after last disconnect" 0 1

fresh; fake_phone=1; after 10; fake_phone=0; run_for 360; expect "online rules continue after disconnect" 1 0
fresh; fake_lid=1; after 10; fake_online=0; run_for 290
during_probe=1; after 10; expect "phone connected during network check" 1 0
print off > $MPS_STATE_DIR/mode; after 10; expect "explicit normal sleep overrides session" 0 1

fresh; fake_online=0; after 10; expect "starts offline, not held awake" 0 0
fresh; fake_online=0 fake_disabled=1 fake_lid=1; after 10; expect "starts offline while held awake: grace" 1 0
fresh; after 10; fake_online=0; after 3600; expect "held awake across a gap: grace again" 1 0

fresh; print on > $MPS_STATE_DIR/mode; fake_percent=3 fake_online=0; after 10; expect "nosleep ignores battery and network" 1 0
fresh; after 10; print off > $MPS_STATE_DIR/mode; after 10; expect "yessleep, lid open" 0 0
fresh; fake_lid=1; after 10; print off > $MPS_STATE_DIR/mode; after 10; expect "yessleep, lid shut" 0 1
fresh; print 'rm -rf /' > $MPS_STATE_DIR/mode; after 10; expect "junk in mode file means auto" 1 0

rm -rf $MPS_STATE_DIR
(( failures == 0 )) && print "All passed." || { print "$failures failed."; exit 1 }
