trap "echo Caught SIGTERM, exiting; exit 0" TERM

# Defaults, as documented in the README
: "${TRANSMISSION_RPC_HOST:=127.0.0.1}"
: "${TRANSMISSION_RPC_PORT:=9091}"
: "${GLUETUN_CONTROL_HOST:=127.0.0.1}"
: "${GLUETUN_CONTROL_PORT:=8000}"
: "${INITIAL_DELAY_SEC:=10}"
: "${CHECK_INTERVAL_SEC:=60}"
: "${ERROR_INTERVAL_SEC:=5}"
: "${ERROR_INTERVAL_COUNT:=5}"
# Reconnect when the port tests closed: off unless asked for
: "${RECONNECT_ON_CLOSED_PORT:=false}"
: "${CLOSED_CHECKS_BEFORE_RECONNECT:=3}"
: "${MAX_RECONNECTS:=5}"
: "${RECONNECT_COOLDOWN_SEC:=3600}"
: "${PORT_TEST_INTERVAL_SEC:=3600}"

echo "Starting transmission-gluetun-port-update"

# A setting that is not a whole number makes every comparison with it fail, and with it
# the limits on reconnecting. Such a value is replaced by its default, and said so.
use_number() {
    eval "un_value=\$$1"
    case "$un_value" in
        ''|*[!0-9]*)
            echo "$1=$un_value is not a whole number, using $2"
            eval "$1=$2"
            ;;
    esac
    eval "un_value=\$$1"
    if [ "$un_value" -lt "$3" ]; then
        echo "$1=$un_value is below $3, using $2"
        eval "$1=$2"
    fi
}
if [ "$RECONNECT_ON_CLOSED_PORT" = "true" ]; then
    use_number CHECK_INTERVAL_SEC 60 1
    use_number CLOSED_CHECKS_BEFORE_RECONNECT 3 1
    use_number MAX_RECONNECTS 5 1
    use_number RECONNECT_COOLDOWN_SEC 3600 0
    use_number PORT_TEST_INTERVAL_SEC 3600 0
fi
echo "Config:"
echo "TRANSMISSION_RPC_HOST=$TRANSMISSION_RPC_HOST"
echo "TRANSMISSION_RPC_PORT=$TRANSMISSION_RPC_PORT"
echo "TRANSMISSION_RPC_USERNAME=$TRANSMISSION_RPC_USERNAME"
CENSORED_TRANSMISSION_RPC_PASSWORD=$(echo $TRANSMISSION_RPC_PASSWORD | sed 's/./*/g')
echo "TRANSMISSION_RPC_PASSWORD=$CENSORED_TRANSMISSION_RPC_PASSWORD"
echo "GLUETUN_CONTROL_HOST=$GLUETUN_CONTROL_HOST"
echo "GLUETUN_CONTROL_PORT=$GLUETUN_CONTROL_PORT"
echo "INITIAL_DELAY_SEC=$INITIAL_DELAY_SEC"
echo "CHECK_INTERVAL_SEC=$CHECK_INTERVAL_SEC"
echo "ERROR_INTERVAL_SEC=$ERROR_INTERVAL_SEC"
echo "ERROR_INTERVAL_COUNT=$ERROR_INTERVAL_COUNT"
echo "RECONNECT_ON_CLOSED_PORT=$RECONNECT_ON_CLOSED_PORT"
if [ "$RECONNECT_ON_CLOSED_PORT" = "true" ]; then
    echo "CLOSED_CHECKS_BEFORE_RECONNECT=$CLOSED_CHECKS_BEFORE_RECONNECT"
    echo "MAX_RECONNECTS=$MAX_RECONNECTS"
    echo "RECONNECT_COOLDOWN_SEC=$RECONNECT_COOLDOWN_SEC"
    echo "PORT_TEST_INTERVAL_SEC=$PORT_TEST_INTERVAL_SEC"
fi

transmission_base_url="http://$TRANSMISSION_RPC_HOST:$TRANSMISSION_RPC_PORT/transmission/rpc"
gluetun_base_url="http://$GLUETUN_CONTROL_HOST:$GLUETUN_CONTROL_PORT"

current_port="0"
new_port=$current_port

error_count=0

# State for RECONNECT_ON_CLOSED_PORT
port_state="unknown"      # what the last test said: open, closed or unknown
closed_count=0            # closed results in a row for the current port
reconnect_count=0         # reconnects asked for since the port last tested open
next_port_test=0          # do not test before this time (seconds since the epoch)
cooldown_until=0          # do not reconnect before this time
vpn_start_pending=0       # a stop was sent and the start has not yet been accepted
startup_probe_pending=0   # Gluetun did not answer the "make sure it runs" asked at start
vpn_code="000"            # HTTP status of the last VPN status request

# Prints a Transmission RPC session id, or nothing when Transmission does not answer.
transmission_session() {
    curl -s -m 15 -u "$TRANSMISSION_RPC_USERNAME:$TRANSMISSION_RPC_PASSWORD" "$transmission_base_url" -I -X POST | grep -i '^X-Transmission-Session-Id:' | awk '{print $2}' | tr -d '\r'
}

# Prints the peer port Transmission is listening on, or nothing when it cannot be read.
transmission_peer_port() {
    pp_session=$(transmission_session)
    [ -n "$pp_session" ] || return 0
    curl -s -m 15 -u "$TRANSMISSION_RPC_USERNAME:$TRANSMISSION_RPC_PASSWORD" "$transmission_base_url" -H "X-Transmission-Session-Id: $pp_session" -H "Content-Type: application/json" -d '{"method": "session-get", "arguments": {"fields": ["peer-port"]}}' | jq -r '.arguments | if has("peer-port") then .["peer-port"] elif has("peer_port") then .peer_port else empty end' 2> /dev/null
}

# Asks Transmission to test its peer port from outside (the test its own UI runs).
# Prints open, closed or unknown. Unknown covers everything that is not an answer:
# Transmission not reachable, or its test site not answering.
test_port() {
    tp_session=$(transmission_session)
    if [ -z "$tp_session" ]; then
        echo "unknown"
        return
    fi
    tp_reply=$(curl -s -m 60 -u "$TRANSMISSION_RPC_USERNAME:$TRANSMISSION_RPC_PASSWORD" "$transmission_base_url" -H "X-Transmission-Session-Id: $tp_session" -H "Content-Type: application/json" -d '{"method": "port-test"}')
    # No "//" here: jq's alternative operator would turn a false (closed) into the fallback.
    tp_open=$(echo "$tp_reply" | jq -r 'if .result == "success" then (.arguments | if has("port-is-open") then .["port-is-open"] elif has("port_is_open") then .port_is_open else "unknown" end) else "unknown" end | tostring' 2> /dev/null)
    case "$tp_open" in
        true) echo "open" ;;
        false) echo "closed" ;;
        *) echo "unknown" ;;
    esac
}

# Sets Gluetun's VPN status (running or stopped) and leaves the HTTP status code in
# vpn_code. Call it directly, not inside $( ): the request runs in the background with the
# shell waiting on it, so a TERM is acted on at once. A shell does not run a trap while it
# waits for a foreground command, and a container is killed ten seconds after it is told
# to stop, which a stalled answer to a stop could use up. Without a writable temp folder
# the request runs in the foreground instead.
vpn_code_file="${TMPDIR:-/tmp}/vpn_code.$$"
if : > "$vpn_code_file" 2> /dev/null; then vpn_code_async=1; else vpn_code_async=0; fi
gluetun_vpn_status() {
    if [ "$vpn_code_async" = "1" ]; then
        : > "$vpn_code_file"
        curl -s -m 15 -o /dev/null -w '%{http_code}' -X PUT -H "X-API-Key: $GLUETUN_API_KEY" -H "Content-Type: application/json" -d "{\"status\": \"$1\"}" "$gluetun_base_url/v1/vpn/status" > "$vpn_code_file" 2> /dev/null &
        wait $!
        vpn_code=$(cat "$vpn_code_file" 2> /dev/null)
    else
        vpn_code=$(curl -s -m 15 -o /dev/null -w '%{http_code}' -X PUT -H "X-API-Key: $GLUETUN_API_KEY" -H "Content-Type: application/json" -d "{\"status\": \"$1\"}" "$gluetun_base_url/v1/vpn/status" 2> /dev/null)
    fi
    [ -n "$vpn_code" ] || vpn_code="000"
}

# Stops the VPN and starts it again, which makes Gluetun pick another server.
# Returns 0 when both went through, 2 when the API key may not do this, 1 otherwise.
# A stop that is not followed by an accepted start leaves vpn_start_pending set, and the
# main loop does nothing but ask for the start until Gluetun accepts it: a VPN left
# stopped is worse than a closed port. The TERM trap asks for it too, on the way out.
reconnect_vpn() {
    # The start is owed from here on. If the answer to the stop is lost (curl prints 000),
    # the stop may still have happened, so only an outright refusal clears the debt.
    vpn_start_pending=1
    gluetun_vpn_status stopped
    case "$vpn_code" in
        200) ;;
        401|403) vpn_start_pending=0; return 2 ;;
        *) echo "Gluetun answered $vpn_code to the stop request"; return 1 ;;
    esac
    sleep 3 &
    wait $!
    gluetun_vpn_status running
    if [ "$vpn_code" = "200" ]; then
        vpn_start_pending=0
        return 0
    fi
    echo "Gluetun answered $vpn_code to the start request"
    return 1
}

# Called once the port has been in place for a round. Tests it, and after
# CLOSED_CHECKS_BEFORE_RECONNECT closed results in a row asks Gluetun for another server,
# at most MAX_RECONNECTS times before leaving the VPN alone for RECONNECT_COOLDOWN_SEC.
check_port_open() {
    [ "$RECONNECT_ON_CLOSED_PORT" = "true" ] || return 0
    now=$(date +%s)
    [ "$now" -ge "$next_port_test" ] || return 0

    case "$(test_port)" in
        open)
            [ "$port_state" = "open" ] || echo "Port $current_port tests open"
            port_state="open"
            closed_count=0
            reconnect_count=0
            # Open stays open on the same server: look again only now and then.
            next_port_test=$((now + PORT_TEST_INTERVAL_SEC))
            ;;
        closed)
            # Closed can also mean Transmission is on another port than the one set here
            # (restarted with its old one, changed in its UI). That needs the port set
            # again, not another server.
            actual_port=$(transmission_peer_port)
            case "$actual_port" in
                ''|*[!0-9]*)
                    # Not enough to act on: the same as a test that gave no answer.
                    closed_count=0
                    next_port_test=$((now + 5 * CHECK_INTERVAL_SEC))
                    echo "Port $current_port tests closed, but Transmission's own port could not be read, trying again in $((5 * CHECK_INTERVAL_SEC)) sec"
                    return 0
                    ;;
            esac
            if [ "$actual_port" != "$current_port" ]; then
                echo "Transmission is on port $actual_port, not $current_port: setting the port again"
                current_port="0"
                port_state="unknown"
                closed_count=0
                return 0
            fi
            port_state="closed"
            closed_count=$((closed_count+1))
            echo "Port $current_port tests closed ($closed_count of $CLOSED_CHECKS_BEFORE_RECONNECT)"
            [ "$closed_count" -ge "$CLOSED_CHECKS_BEFORE_RECONNECT" ] || return 0

            if [ "$now" -lt "$cooldown_until" ]; then
                # Still closed on a port that changed during the pause: wait the pause out.
                next_port_test=$cooldown_until
                return 0
            fi
            if [ "$reconnect_count" -ge "$MAX_RECONNECTS" ]; then
                echo "$reconnect_count reconnects did not open the port, leaving the VPN alone for $RECONNECT_COOLDOWN_SEC sec"
                cooldown_until=$((now + RECONNECT_COOLDOWN_SEC))
                next_port_test=$cooldown_until
                reconnect_count=0
                closed_count=0
                return 0
            fi

            reconnect_count=$((reconnect_count+1))
            echo "Asking Gluetun for another server (reconnect $reconnect_count of $MAX_RECONNECTS)"
            reconnect_vpn
            case $? in
                0)
                    echo "Reconnect asked for, waiting for the new port"
                    current_port="0"
                    port_state="unknown"
                    closed_count=0
                    ;;
                2)
                    echo "Gluetun refused: this API key's role may not use PUT /v1/vpn/status"
                    echo "Add \"PUT /v1/vpn/status\" to the role's routes in Gluetun's auth config and restart Gluetun"
                    echo "Not asking again for $RECONNECT_COOLDOWN_SEC sec"
                    cooldown_until=$((now + RECONNECT_COOLDOWN_SEC))
                    next_port_test=$cooldown_until
                    reconnect_count=0
                    closed_count=0
                    ;;
                *)
                    echo "Reconnect failed, trying again next round"
                    ;;
            esac
            ;;
        *)
            # Transmission or its test site did not answer: not a reason to reconnect.
            # Wait a few rounds so a test site that is down is not asked every round. The
            # closed results so far no longer count: the limit is for results in a row.
            closed_count=0
            next_port_test=$((now + 5 * CHECK_INTERVAL_SEC))
            echo "Could not test port $current_port, trying again in $((5 * CHECK_INTERVAL_SEC)) sec"
            ;;
    esac
}

# Stopped in the middle of a reconnect: ask for the start before leaving.
on_term() {
    echo "Caught SIGTERM, exiting"
    if [ "$vpn_start_pending" = "1" ]; then
        echo "A VPN start was still owed, asking Gluetun for it first"
        gluetun_vpn_status running
    fi
    rm -f "$vpn_code_file"
    exit 0
}
trap on_term TERM

# At start, and again each round until Gluetun has answered: make sure the VPN is running.
# An earlier run may have been killed between a stop and its start, and nothing else would
# start the VPN again. Asking for "running" changes nothing when it is up. This is a
# question, not a debt: while it is unanswered the ports are still kept in step.
startup_probe() {
    gluetun_vpn_status running
    case "$vpn_code" in
        200)
            startup_probe_pending=0
            ;;
        401|403)
            startup_probe_pending=0
            echo "Gluetun refuses PUT /v1/vpn/status for this API key: reconnecting will not work until the role's routes include it"
            cooldown_until=$(( $(date +%s) + RECONNECT_COOLDOWN_SEC ))
            ;;
        *)
            [ "$startup_probe_pending" = "1" ] || echo "Gluetun answered $vpn_code when asked to make sure the VPN is running, asking again each round"
            startup_probe_pending=1
            ;;
    esac
}

echo "Waiting $INITIAL_DELAY_SEC seconds for initial delay"
sleep $INITIAL_DELAY_SEC &
wait $!

if [ "$RECONNECT_ON_CLOSED_PORT" = "true" ]; then
    startup_probe
fi

while :
do
    if [ "$startup_probe_pending" = "1" ]; then
        startup_probe
    fi

    if [ "$vpn_start_pending" = "1" ]; then
        echo "Asking Gluetun to start the VPN again"
        gluetun_vpn_status running
        if [ "$vpn_code" = "200" ]; then
            vpn_start_pending=0
            current_port="0"
            port_state="unknown"
            closed_count=0
            next_port_test=0
        else
            # Nothing else matters while the VPN may be stopped: stay here until accepted.
            echo "Gluetun answered $vpn_code"
            sleep $ERROR_INTERVAL_SEC &
            wait $!
            continue
        fi
    fi

    if [ $error_count -ge $ERROR_INTERVAL_COUNT ]; then
        echo "Reached maximum error count ($error_count), sleeping for $CHECK_INTERVAL_SEC sec"
        sleep $CHECK_INTERVAL_SEC &
        wait $!
        error_count=0
    fi

    echo "Checking port..."
    new_port=$(curl -m 15 -H "X-API-Key: $GLUETUN_API_KEY" $gluetun_base_url/v1/portforward 2> /dev/null | jq .port)
    echo "Received: $new_port"

    if [ -z "$new_port" ] || [ "$new_port" = "0" ]; then
        echo "Error: New port is empty or 0"
        error_count=$((error_count+1))
        sleep $ERROR_INTERVAL_SEC &
        wait $!
        continue
    fi

    if [ "$new_port" = "$current_port" ]; then
        echo "New port is the same as current port, nothing to do"
        check_port_open
        if [ "$vpn_start_pending" = "1" ]; then
            # A reconnect did not finish: straight back to asking for the start, no pause.
            continue
        fi
        sleep $CHECK_INTERVAL_SEC &
        wait $!
        continue
    fi

    echo "Updating port..."

    echo "Logging into Transmission WebUI"
    login_data="{\"method\": \"session-get\"}"
    session_response_headers=$(curl -s -m 15 -u "$TRANSMISSION_RPC_USERNAME:$TRANSMISSION_RPC_PASSWORD" "$transmission_base_url" -I -X POST)
    session_id=$(echo "$session_response_headers" | grep -i '^X-Transmission-Session-Id:' | awk '{print $2}' | tr -d '\r')

    if [ -z "$session_id" ]; then
        echo "Failed to extract X-Transmission-Session-Id header from response headers"
        echo "Headers received:"
        echo "$session_response_headers"
        error_count=$((error_count+1))
        sleep $ERROR_INTERVAL_SEC
        continue
    fi

    echo "Sending new port to Transmission WebUI"
    set_port_data="{\"method\": \"session-set\", \"arguments\": {\"peer-port\": $new_port}}"
    echo "Sending data: $set_port_data"
    response=$(curl -s -m 30 -u "$TRANSMISSION_RPC_USERNAME:$TRANSMISSION_RPC_PASSWORD" "$transmission_base_url" -H "X-Transmission-Session-Id: $session_id" -H "Content-Type: application/json" -d "$set_port_data")

    if echo "$response" | grep -q '"result":"success"'; then
    echo "Successfully updated port"
        current_port=$new_port
        port_state="unknown"
        closed_count=0
        next_port_test=0
    else
        echo "Failed updating port"
        echo "Response: $response"
        error_count=$((error_count+1))
        sleep $ERROR_INTERVAL_SEC &
        wait $!
        continue
    fi

    sleep $CHECK_INTERVAL_SEC &
    wait $!
done