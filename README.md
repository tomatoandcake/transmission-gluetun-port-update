# transmission-gluetun-port-update

A lightweight container that automatically syncs the forwarded port from [Gluetun](https://github.com/qdm12/gluetun) to [Transmission](https://transmissionbt.com/), keeping your torrent client's peer port up to date whenever it changes.

## Why?

When using a VPN with port forwarding (e.g. ProtonVPN via Gluetun), the forwarded port can change on VPN reconnects. If Transmission doesn't know about the new port, incoming peer connections fail and download speeds suffer. This container polls Gluetun's control API and automatically updates Transmission's peer port to match.

## How It Works

1. Polls Gluetun's `/v1/portforward` API endpoint on a configurable interval
2. Compares the returned port to Transmission's current peer port
3. If the port has changed, updates Transmission via its RPC API
4. Includes retry logic with configurable error thresholds
5. Optionally tests the port from outside and asks Gluetun for another server while it is closed (see [Reconnect when the port tests closed](#reconnect-when-the-port-tests-closed))
6. Optionally compares the address the port is forwarded on with the one traffic leaves from, and when they differ tests the port at once and moves on if it is closed (see [Address check](#address-check))

## Quick Start

### Docker Compose

```yaml
transmission-port-update:
  image: ghcr.io/tomatoandcake/transmission-gluetun-port-update:latest
  container_name: transmission-port-update
  depends_on:
    gluetun:
      condition: service_healthy
    transmission:
      condition: service_started
  network_mode: "service:gluetun"
  environment:
    - GLUETUN_API_KEY=your-api-key-here
    - TRANSMISSION_RPC_HOST=127.0.0.1
    - TRANSMISSION_RPC_PORT=9091
    - TRANSMISSION_RPC_USERNAME=your-username
    - TRANSMISSION_RPC_PASSWORD=your-password
    - GLUETUN_CONTROL_HOST=127.0.0.1
    - GLUETUN_CONTROL_PORT=8000
    - INITIAL_DELAY_SEC=10
    - CHECK_INTERVAL_SEC=60
    - ERROR_INTERVAL_SEC=5
    - ERROR_INTERVAL_COUNT=5
  restart: unless-stopped
```

> **Important:** This container must share the same network namespace as Gluetun (`network_mode: "service:gluetun"`) so it can reach both the Gluetun control API and Transmission's RPC on localhost.

## Environment Variables

| Variable | Required | Default | Description |
|---|---|---|---|
| `GLUETUN_API_KEY` | Yes | — | API key for Gluetun's control server authentication |
| `TRANSMISSION_RPC_HOST` | No | `127.0.0.1` | Transmission RPC host |
| `TRANSMISSION_RPC_PORT` | No | `9091` | Transmission RPC port |
| `TRANSMISSION_RPC_USERNAME` | Yes | — | Transmission RPC username |
| `TRANSMISSION_RPC_PASSWORD` | Yes | — | Transmission RPC password |
| `GLUETUN_CONTROL_HOST` | No | `127.0.0.1` | Gluetun control server host |
| `GLUETUN_CONTROL_PORT` | No | `8000` | Gluetun control server port |
| `INITIAL_DELAY_SEC` | No | `10` | Seconds to wait before first port check |
| `CHECK_INTERVAL_SEC` | No | `60` | Seconds between port checks |
| `ERROR_INTERVAL_SEC` | No | `5` | Seconds to wait after an error |
| `ERROR_INTERVAL_COUNT` | No | `5` | Consecutive port sync errors before backing off to `CHECK_INTERVAL_SEC`. A valid unchanged port or a successful Transmission update resets the count. |
| `RECONNECT_ON_CLOSED_PORT` | No | `false` | `true` to test the port and reconnect the VPN while it tests closed |
| `CLOSED_CHECKS_BEFORE_RECONNECT` | No | `3` | Closed results in a row, one per `CHECK_INTERVAL_SEC`, before a reconnect is asked for |
| `MAX_RECONNECTS` | No | `5` | Reconnects in a row without the port opening before the VPN is left alone |
| `RECONNECT_COOLDOWN_SEC` | No | `3600` | How long the VPN is left alone after `MAX_RECONNECTS`, or after Gluetun refuses the request |
| `PORT_TEST_INTERVAL_SEC` | No | `3600` | Seconds between tests while the port is open |
| `ADDRESS_CHECK` | No | `false` | `true` to compare the forwarding address with the egress address and, when they differ, test the port at once and reconnect if it is closed. Needs `RECONNECT_ON_CLOSED_PORT=true` |
| `NATPMP_GATEWAY` | No | `10.2.0.1` | The VPN server's NAT-PMP gateway inside the tunnel, asked which address ports are forwarded on. The default is ProtonVPN's over WireGuard |
| `EGRESS_IP_URL` | No | `https://ipinfo.io/ip` | A URL that answers with the caller's public IPv4 address and nothing else. It is fetched as given: keep it `https` |

## Reconnect when the port tests closed

Off by default. Set `RECONNECT_ON_CLOSED_PORT=true` to turn it on.

**Why.** A forwarded port can be set correctly everywhere and still be closed from outside. Some ProtonVPN servers forward the port on one public address and send the tunnel's traffic from another, so trackers, peers and Transmission's own port test all look at an address where the port is not open. Gluetun reports the port, this container sets it, Transmission listens on it, and nothing in the logs looks wrong. Only another server fixes it.

**What it does.** One `CHECK_INTERVAL_SEC` after a port has been set, the container asks Transmission to run its port test (the RPC method `port-test`, the same test as the button in Transmission's UI).

- **Open:** nothing more happens, and the port is tested again every `PORT_TEST_INTERVAL_SEC`.
- **Closed:** it first checks which port Transmission is really on. If that is not the forwarded port (Transmission restarted with an old one, or it was changed in the UI), the port is set again and no reconnect happens.
- **Closed** `CLOSED_CHECKS_BEFORE_RECONNECT` times in a row: it asks Gluetun to stop and start the VPN (`PUT /v1/vpn/status`), which makes Gluetun pick another server. The new port is set and tested the same way.
- **No answer** (Transmission unreachable, or its test site down): no reconnect. It tries again a few rounds later. The same goes for a closed result when Transmission's own port cannot be read.

After `MAX_RECONNECTS` reconnects in a row that did not open the port, the VPN is left alone for `RECONNECT_COOLDOWN_SEC`, so a provider whose forwarding is down altogether does not cause endless reconnecting. **It does not leave the VPN stopped.** From the moment a stop is sent, a start is owed, even if the answer to the stop is lost. Until Gluetun accepts the start the container does nothing else but ask for it; if it is told to stop in the meantime it asks once more on the way out, which is one request and cannot be more; and at every start it asks Gluetun to make sure the VPN is running, which changes nothing when it already is.

**What it needs.** The API key's role must be allowed to change the VPN status, in addition to reading the port:

```toml
[[roles]]
name = "admin"
auth = "apikey"
apikey = "your-api-key-here"
routes = ["GET /v1/portforward", "PUT /v1/vpn/status"]
```

Gluetun reads this file when it starts, so restart Gluetun after changing it. Without the extra route Gluetun answers 401, and the container says so in its log and waits `RECONNECT_COOLDOWN_SEC` before asking again.

The four numbers above must be whole numbers. One that is not is replaced by its default, and the log says so.

Each reconnect interrupts everything that shares Gluetun's network for a few seconds. Tested with Transmission 4.1 and ProtonVPN over WireGuard.

### Address check

Off by default. Set `ADDRESS_CHECK=true`, together with `RECONNECT_ON_CLOSED_PORT=true`, to turn it on.

**Why.** A server that forwards the port on one address and sends traffic from another is the case this whole mode exists for: the port can be expected to test closed there, and three tests a round apart take four rounds to move on. On some days that is most of the servers the tunnel lands on, and each of them costs several minutes. The two addresses can be read in a few seconds, and they point out the likely ones in advance.

**What it does.** As soon as a port has been set, the container asks two questions:

- **Where is the port forwarded?** It asks the VPN server's NAT-PMP gateway (`NATPMP_GATEWAY`, UDP port 5351) for its public address. This is the protocol Gluetun gets the port with; the request only reads the address and makes no mapping.
- **Where does traffic leave from?** It fetches `EGRESS_IP_URL`. The container shares Gluetun's network, so the request goes out through the VPN and the service answers with the address it saw.

Then:

- **They differ:** it runs the port test straight away, once. **Closed**, and it asks Gluetun for another server at once. **Open**, and it keeps the server, whatever the addresses said, and does not look at the addresses again for that port.
- **They match:** nothing changes. The port test runs a round later and decides as before.
- **Either question goes unanswered** (another provider, a gateway that does not speak NAT-PMP, the address service down): nothing changes either. The log says which answer was missing. The question is asked again when a test comes back closed, and a difference seen then, next to that closed test, is enough to move on.

A difference between the addresses is a strong sign, not proof, which is why it only ever brings the test forward and never replaces it: no server is given up without a port test that said closed. The limits are the ones above: `MAX_RECONNECTS` in a row, then a pause of `RECONNECT_COOLDOWN_SEC`. During a pause no reconnect is asked for and no test is brought forward; the port is still read from Gluetun and kept in step.

An answer has to be exact to count. From the gateway: twelve bytes, version 0, the reply to this request, result code 0. From the address service: a transfer curl calls complete, holding one IPv4 address in its plain form, with or without a line ending, and nothing else. Anything short, long, cut off or oddly written is no answer. And before a server is left on the strength of that one test, Transmission is asked which port it is really on, as in the ordinary case.

**What it costs.** With the check on, the stop is asked for within seconds of the port being set, after the one closed test, and what remains is the round of `CHECK_INTERVAL_SEC` waited for the next server's port. Without it, `CLOSED_CHECKS_BEFORE_RECONNECT` rounds of tests come first. With the defaults that is about one minute per such server in place of four. If such servers are common where you connect, consider a higher `MAX_RECONNECTS`: at one working server in four, five tries in a row all fail about one time in four, fifteen about one time in seventy-five.

**What it sends where.** One small UDP request to the gateway inside the tunnel and one request to `EGRESS_IP_URL` through the tunnel, each time a port is set. Both are repeated at a later closed test if an answer was missing, or if a difference was seen and could not be acted on at the time (during a pause). The default is ipinfo.io over HTTPS, which Gluetun itself asks at every connect; any service that returns a bare IPv4 address will do.

After a reconnect that Gluetun did not carry through (it refused the stop, or the start had to be asked for again), the container waits a round before it judges a port again, so that one server cannot use up every reconnect within seconds.

Tested with ProtonVPN over WireGuard.

## Tests

The retry tests check the time between polls. They cover errors separated by successful polls, consecutive failures in Gluetun and Transmission, invalid port replies and recovery after a VPN restart.

`sh tests/run.sh` runs the script against stand-ins for `curl`, `nc`, `sleep` and `date` and checks what it logs and what it asked for: no network, no Gluetun, no Transmission, and a pretend clock, so pauses of an hour take no time. It covers the address check in each of its outcomes, answers that are not answers, a refused stop, the pause and what follows it, and one run with the check off against the same run of version 1.1.0: every request the same, and the log the same but for the new setting's own line in the list of settings. That comparison needs the `v1.1.0` tag and is skipped outside a git clone. Run it from a folder programs may run from; on a `noexec` mount it stops and says so.

## Gluetun Authentication Setup

Recent versions of Gluetun require API authentication for the control server. Create a TOML config file at the path specified by `HTTPCONTROL_AUTHCONFIGFILEPATH` in your Gluetun container:

```toml
[[roles]]
name = "admin"
auth = "apikey"
apikey = "your-api-key-here"
routes = ["GET /v1/portforward"]
```

Then set the same key in `GLUETUN_API_KEY` for this container.

## Images

Available from both registries:

```
ghcr.io/tomatoandcake/transmission-gluetun-port-update:latest
tomatoandcake/transmission-gluetun-port-update:latest
```

## Versions

Releases are numbered `MAJOR.MINOR.PATCH`. Each one is a git tag (`v1.1.0`) and an image tag without the `v` (`1.1.0`, and `1.1` for the newest patch of that line). `latest` is the head of `main`. Pin a number if you do not want changes to arrive by themselves.

| Version | What |
|---|---|
| `1.2.1` | Only consecutive port sync errors trigger the longer retry delay. Invalid forwarded ports are rejected before they reach Transmission. |
| `1.2.0` | Optional address check: on a server that forwards the port on another address than traffic leaves from, the port is tested at once and the server given up after that one closed test, not after three a round apart; a pause is counted from the moment it is announced, no longer from before the test that led to it; a test script |
| `1.1.0` | Optional reconnect when the port tests closed; documented defaults set in the script; timeouts on every request; images for amd64 and arm64 |
| `1.0.0` | Keeps Transmission's peer port in step with Gluetun's forwarded port |

## Built With

- Alpine Linux
- curl & jq
- Shell script

## License

MIT
