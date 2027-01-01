#!/bin/sh
# Runs port-update.sh against stand-ins for curl, nc, sleep and date (tests/bin) and checks
# what it logs and what it asked for. No network, no Gluetun, no Transmission, and no real
# waiting: the stand-ins keep a pretend clock that sleep moves on.
#
#     sh tests/run.sh                  the script in this checkout
#     TEST_SHELL=dash sh tests/run.sh   under another shell (the image runs busybox sh)
#
# A scenario is a list of VPN servers, one word each:
#     port:forwarding-address:egress-address:port-test-results
# The stand-ins serve the first one until Gluetun accepts a stop and a start, then the
# next. Port-test results are t (open) or f (closed), one per test, slash-separated, the
# last one repeating. The checkout must be somewhere programs may run (not a noexec mount).
set -u
here=$(cd "$(dirname "$0")" && pwd)
script="$here/../port-update.sh"
shell=${TEST_SHELL:-sh}
T=$(mktemp -d) || { echo "mktemp failed"; exit 2; }
trap 'rm -rf "$T"' EXIT
failed=0

# The stand-ins must really run. From a folder mounted noexec the shell skips them without
# a word and finds the real curl and sleep further along PATH: a test of nothing, on the
# real network, at the speed of the real thing.
echo 0 > "$T/clock"; echo 1 > "$T/server"
for standin in sleep date curl nc; do
    if ! FAKE_STATE="$T" FAKE_ROUNDS=99 FAKE_SERVERS=1:1.1.1.1:1.1.1.1:t "$here/bin/$standin" 0 < /dev/null > /dev/null 2>&1; then
        echo "tests/bin/$standin cannot be executed here (a noexec mount?): copy the checkout somewhere it can"
        exit 2
    fi
done

# run <name> <rounds> [VAR=value ...]: one run of the script with nothing in its
# environment but what is listed here, its log in $T/<name>.log. A run stops by itself
# after <rounds> sleeps; one that has not after 20 real seconds is stuck and is killed.
run() {
    name=$1; rounds=$2; shift 2
    state="$T/$name.state"; mkdir -p "$state"
    echo 1 > "$state/server"; echo 1000000 > "$state/clock"; : > "$state/calls"
    env -i PATH="$here/bin:$PATH" FAKE_STATE="$state" FAKE_ROUNDS="$rounds" \
        GLUETUN_API_KEY=k TRANSMISSION_RPC_USERNAME=u TRANSMISSION_RPC_PASSWORD=p \
        INITIAL_DELAY_SEC=0 TMPDIR="$state" EGRESS_IP_URL=http://address.test/ip "$@" \
        "$shell" -c 'echo $$ > "$FAKE_STATE/pid"; exec "$0" "$1"' "$shell" "${RUN_SCRIPT:-$script}" > "$T/$name.log" 2>&1 &
    runpid=$!
    ( /bin/sleep 20; kill -KILL "$runpid" 2> /dev/null ) > /dev/null 2>&1 &
    watchdog=$!
    wait "$runpid" 2> /dev/null; status=$?
    pkill -P "$watchdog" 2> /dev/null; kill "$watchdog" 2> /dev/null; wait "$watchdog" 2> /dev/null
    if [ "$status" -ne 0 ]; then bad "$name: the run ended with status $status instead of stopping by itself"; fi
}
ok()    { echo "  ok    $1"; }
bad()   { echo "  FAIL  $1"; failed=$((failed+1)); }
has()   { if grep -q -e "$2" "$T/$1.log"; then ok "$1: $3"; else bad "$1: $3 (no line matching: $2)"; fi; }
hasnt() { if grep -q -e "$2" "$T/$1.log"; then bad "$1: $3 (found: $2)"; else ok "$1: $3"; fi; }
is()    { if [ "$2" = "$3" ]; then ok "$1: $4"; else bad "$1: $4 (got $2, expected $3)"; fi; }
calls() { grep -c -e "$2" "$T/$1.state/calls"; }            # how often the stand-ins were asked for something
lines() { grep -c -e "$2" "$T/$1.log"; }
# stopgaps <name>: the pretend seconds between one stop request and the next, one per line
stopgaps() { sed -n 's/^t=\([0-9]*\) PUT stopped.*/\1/p' "$T/$1.state/calls" | awk 'NR>1 {print $1-p} {p=$1}'; }
# between <name> <from> <to> <pattern>: lines matching <pattern> from the first <from> to the first <to> after it
between() { awk -v a="$2" -v b="$3" -v p="$4" 'index($0,a) && !on {on=1; next} on && index($0,b) {exit} on && index($0,p) {n++} END {print n+0}' "$T/$1.log"; }

BAD1="40001:10.1.1.37:10.1.1.41:f"
BAD2="40002:10.2.2.72:10.2.2.85:f"
GOOD3="40003:10.3.3.6:10.3.3.6:t"
ALL_BAD="$BAD1 $BAD2 40003:10.3.3.1:10.3.3.9:f 40004:10.4.4.1:10.4.4.9:f 40005:10.5.5.1:10.5.5.9:f 40006:10.6.6.1:10.6.6.9:f"
ON="RECONNECT_ON_CLOSED_PORT=true ADDRESS_CHECK=true"

echo "A. two servers whose addresses differ, then a good one"
run A 14 $ON FAKE_SERVERS="$BAD1 $BAD2 $GOOD3"
has   A "forwarded on 10.1.1.37 but traffic leaves from 10.1.1.41" "sees the first server's addresses differ"
is    A "$(calls A 'port-test server=1')$(calls A 'port-test server=2')" 11 "one port test on each of the two, not three"
hasnt A "tests closed (" "and no counting of closed tests"
is    A "$(lines A 'Asking Gluetun for another server')" 2 "asks for another server twice"
has   A "forwarded on 10.3.3.6, the address traffic leaves from" "sees the third server's addresses match"
has   A "Port 40003 tests open" "and the port test confirms it"
is    A "$(calls A 'PUT stopped')" 2 "two stops sent to Gluetun"
is    A "$(calls A 'NATPMP udp-5351 request\[ 0 0 \]')" "$(calls A NATPMP)" "every question to the gateway is the two-byte request over UDP"
for svc in bare crlf; do
    run "A-$svc" 14 $ON FAKE_EGRESS="$svc" FAKE_SERVERS="$BAD1 $BAD2 $GOOD3"
    case $svc in bare) what="an address with no line ending" ;; *) what="an address ending in CR LF" ;; esac
    has "A-$svc" "forwarded on 10.1.1.37 but traffic leaves from 10.1.1.41" "$what is an answer"
done

echo "B. address check off: the same servers, handled as version 1.1.0 did"
run B 30 RECONNECT_ON_CLOSED_PORT=true FAKE_SERVERS="$BAD1 $BAD2 $GOOD3"
has   B "Port 40001 tests closed (3 of 3)" "three closed tests before the first reconnect"
is    B "$(calls B 'port-test server=1')" 3 "three port tests on the first server"
has   B "Port 40003 tests open" "ends on the good server"
hasnt B "Address check" "no address check in the log"
is    B "$(calls B NATPMP)$(calls B 'GET egress')" 00 "neither the gateway nor the address service is asked"

echo "C. the gateway does not answer: the port test decides, as without the check"
run C 30 $ON FAKE_NATPMP=no FAKE_SERVERS="$BAD1 $BAD2 $GOOD3"
has   C "Address check: no answer (forwarded on ?, traffic leaves from 10.1.1.41)" "says which question went unanswered"
has   C "Port 40001 tests closed (3 of 3)" "three closed tests before the reconnect"
has   C "Port 40003 tests open" "ends on the good server"

echo "D. the gateway is silent when the port is set and answers at the first closed test"
run D 30 $ON FAKE_NATPMP="no yes" FAKE_SERVERS="$BAD1 $GOOD3"
has   D "Port 40001 tests closed (1 of 3)" "the first test counts as usual"
hasnt D "Port 40001 tests closed (2 of 3)" "and the difference seen then ends the counting"
is    D "$(calls D 'PUT stopped')" 1 "one reconnect"

echo "E. every server bad: stops at MAX_RECONNECTS, pauses, and starts again after the pause"
run E 60 $ON MAX_RECONNECTS=3 RECONNECT_COOLDOWN_SEC=600 FAKE_SERVERS="$ALL_BAD"
has   E "3 reconnects did not open the port, leaving the VPN alone for 600 sec" "leaves the VPN alone after three"
is    E "$([ "$(lines E 'reconnect 1 of 3')" -ge 2 ] && echo yes)" yes "takes it up again after the pause"
is    E "$(stopgaps E | awk 'NR%3==0 && $1 < 600 {n++} END {print n+0}')" 0 "no stop is sent during the 600 seconds, pause after pause"
is    E "$(stopgaps E | awk 'NR%3!=0 && ($1 < 60 || $1 > 70) {n++} END {print n+0}')" 0 "and a bad server costs one round of 60 seconds, not four"
is    E "$(ls "$T/E.state" | grep -c '^stopped$')" 0 "and the VPN is not left stopped"

echo "F. addresses match but the port is closed all the same: three tests, then a reconnect"
run F 20 $ON FAKE_SERVERS="40001:10.1.1.5:10.1.1.5:f 40002:10.2.2.6:10.2.2.6:t"
has   F "forwarded on 10.1.1.5, the address traffic leaves from" "sees the addresses match"
is    F "$(calls F 'port-test server=1')" 3 "three port tests before the reconnect"
has   F "Port 40002 tests open" "and the next server is good"

echo "G. the check asked for without the reconnect mode: ignored, and said so"
run G 6 ADDRESS_CHECK=true FAKE_SERVERS="$BAD1 $GOOD3"
has   G "ADDRESS_CHECK=true does nothing without RECONNECT_ON_CLOSED_PORT=true" "says it is ignored"
is    G "$(calls G NATPMP)$(calls G 'GET egress')$(calls G 'PUT stopped')$(calls G port-test)" 0000 "asks nobody anything and never reconnects"

echo "H. the addresses differ but the port tests open: the server is kept"
run H 30 $ON PORT_TEST_INTERVAL_SEC=60 FAKE_SERVERS="40001:10.1.1.37:10.1.1.41:t/f/f/f/f $GOOD3"
has   H "Port 40001 tests open all the same, keeping this server" "keeps the server"
is    H "$(between H 'keeping this server' 'tests closed (3 of 3)' 'Asking Gluetun')" 0 "later closed tests are counted to three, with no shortcut"
has   H "Port 40001 tests closed (3 of 3)" "and three of them do end in a reconnect"

echo "I. a difference seen during a pause does not outlive an open test"
run I 40 $ON MAX_RECONNECTS=1 RECONNECT_COOLDOWN_SEC=300 PORT_TEST_INTERVAL_SEC=60 FAKE_SERVERS="$BAD1 40002:10.2.2.72:10.2.2.85:f/t/f/f/f/f $GOOD3"
has   I "1 reconnects did not open the port, leaving the VPN alone for 300 sec" "the second server meets the limit and the pause"
has   I "Port 40002 tests open" "after the pause its port tests open"
has   I "Port 40002 tests closed (1 of 3)" "a closed test after that is the first of three"
is    I "$(between I 'Port 40002 tests open' 'Port 40002 tests closed (3 of 3)' 'Asking Gluetun')" 0 "and brings no reconnect until the third"

echo "J. Gluetun refuses the stop: the next try waits a round, it does not follow at once"
run J 30 $ON FAKE_STOP_CODES="500 500 200" FAKE_SERVERS="$BAD1 $GOOD3"
has   J "Gluetun answered 500 to the stop request" "the refusal is logged"
is    J "$(calls J 'PUT stopped')" 3 "three stops asked for in all"
is    J "$(stopgaps J | awk '$1 < 60 {n++} END {print n+0}')" 0 "at least a round of 60 seconds between one and the next"
has   J "Port 40003 tests open" "and the third gets it to the good server"

echo "K. answers that are not an answer: each is treated as none, and the port test decides"
for gw in short long badversion badresult; do
    run "K-$gw" 14 $ON FAKE_NATPMP="$gw" FAKE_SERVERS="$BAD1 $GOOD3"
    has "K-$gw" "Address check: no answer (forwarded on ?" "a $gw reply from the gateway is no answer"
    has "K-$gw" "Port 40001 tests closed (3 of 3)" "three closed tests before the reconnect"
done
for svc in no junk multi leadingzero httperror truncated huge crjoin forged; do
    run "K-$svc" 14 $ON FAKE_EGRESS="$svc" FAKE_SERVERS="$BAD1 $GOOD3"
    has "K-$svc" "traffic leaves from ?)" "a $svc reply from the address service is no answer"
    has "K-$svc" "Port 40001 tests closed (3 of 3)" "three closed tests before the reconnect"
done

echo "M. the test says closed, but Transmission is not on the port just set: no server is left for that"
run M 14 $ON FAKE_PEER_PORT="12345 real" FAKE_SERVERS="$BAD1 $GOOD3"
has   M "Transmission is on port 12345, not 40001: setting the port again" "sets the port again"
is    M "$(between M 'Starting transmission' 'setting the port again' 'Asking Gluetun')" 0 "and asks for no other server on that account"
is    M "$(calls M 'RPC session-set port=40001')" 2 "the port is set a second time"
has   M "Port 40003 tests open" "the real closed test that follows does move on"

# Seconds between port reads. A fifth consecutive error adds a 60-second
# pause to the usual 5-second retry. A successful cycle waits 60 seconds.
pollgaps() {
    awk -F'[= ]' '/GET portforward/ {if (last) print $2-last; last=$2}' "$T/$1.state/calls" | paste -sd ' ' -
}

echo "N. a successful port update ends a run of four errors"
run N 8 FAKE_SERVERS="$GOOD3" FAKE_PORTS="0 0 0 0 40003 0 40003"
hasnt N "Reached maximum error count" "the isolated error gets a short retry"
is    N "$(pollgaps N)" "5 5 5 5 60 5" "polls again five seconds later"

echo "O. an unchanged port resets the counter even when the port test says closed"
run O 14 RECONNECT_ON_CLOSED_PORT=true FAKE_SERVERS="$BAD1" FAKE_PORTS="40001 0 0 0 0 40001 0 0 0 0 0 40001"
has   O "Port 40001 tests closed (1 of 3)" "the closed-port test ran"
is    O "$(lines O 'Reached maximum error count (5)')" 1 "one pause after the new run of five"
is    O "$(pollgaps O)" "60 5 5 5 5 60 5 5 5 5 65" "only the fifth consecutive error adds a pause"

echo "P. consecutive failures still back off, including when Gluetun returns a port"
check_backoff() {
    scenario=$1; shift
    run "$scenario" 8 FAKE_SERVERS="$GOOD3" "$@"
    is "$scenario" "$(lines "$scenario" 'Reached maximum error count (5)')" 1 "five failures cause one pause"
    is "$scenario" "$(pollgaps "$scenario")" "5 5 5 5 65" "the pause follows the fifth failure"
    has "$scenario" "Successfully updated port" "recovers on the next poll"
}
check_backoff P-session FAKE_SESSION_FAILURES=5
check_backoff P-set FAKE_SET_FAILURES=5
check_backoff P-mixed FAKE_PORTS="0 0 40003" FAKE_SESSION_FAILURES=1 FAKE_SET_FAILURES=2
check_backoff P-invalid FAKE_PORTS="null -1 65536 1.5 0 40003"
is P-invalid "$(calls P-invalid 'RPC session-set')" 1 "only the valid port reaches Transmission"

echo "Q. a successful update counts even if the VPN needs another start request"
run Q 15 $ON FAKE_SERVERS="$BAD1 $GOOD3" FAKE_STOP_CODES="500 200" \
    FAKE_PORTS="0 0 0 0 40001 0 0 0 0 40001 0 40003"
has   Q "Asking Gluetun to start the VPN again" "the early restart path ran"
is    Q "$(calls Q 'RPC session-set port=40001')" 2 "syncs the same port again after restart"
hasnt Q "Reached maximum error count" "neither group of four carries over"
has   Q "Port 40003 tests open" "the next server works"

# With the check off the log must be what 1.1.0 wrote, line for line, bar the new setting's
# own line in the list of settings. Needs the git tag, so it is skipped outside a clone.
if old=$(cd "$here/.." && git show v1.1.0:port-update.sh 2> /dev/null) && [ -n "$old" ]; then
    echo "L. address check off: the log is the one version 1.1.0 writes"
    printf '%s\n' "$old" > "$T/v1.1.0.sh"
    RUN_SCRIPT="$T/v1.1.0.sh" run L 30 RECONNECT_ON_CLOSED_PORT=true FAKE_SERVERS="$BAD1 $BAD2 $GOOD3"
    grep -v '^ADDRESS_CHECK=' "$T/B.log" > "$T/B.cmp"
    if cmp -s "$T/B.cmp" "$T/L.log"; then ok "L: identical, $(grep -c '' "$T/L.log") lines"; else bad "L: the logs differ"; diff "$T/L.log" "$T/B.cmp" | head -10; fi
    if cmp -s "$T/B.state/calls" "$T/L.state/calls"; then ok "L: every request to Gluetun and Transmission the same, at the same pretend times, $(grep -c '' "$T/L.state/calls") of them"; else bad "L: the requests differ"; diff "$T/L.state/calls" "$T/B.state/calls" | head -10; fi
else
    echo "L. skipped: no git tag v1.1.0 here to compare with"
fi

echo
if [ "$failed" -eq 0 ]; then
    echo "all checks passed ($shell)"
else
    echo "$failed check(s) FAILED ($shell)"
    if [ -n "${KEEP_LOGS:-}" ]; then trap - EXIT; echo "logs kept in $T"; fi
    exit 1
fi
