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
| `ERROR_INTERVAL_COUNT` | No | `5` | Consecutive errors before backing off to `CHECK_INTERVAL_SEC` |
| `RECONNECT_ON_CLOSED_PORT` | No | `false` | `true` to test the port and reconnect the VPN while it tests closed |
| `CLOSED_CHECKS_BEFORE_RECONNECT` | No | `3` | Closed results in a row, one per `CHECK_INTERVAL_SEC`, before a reconnect is asked for |
| `MAX_RECONNECTS` | No | `5` | Reconnects in a row without the port opening before the VPN is left alone |
| `RECONNECT_COOLDOWN_SEC` | No | `3600` | How long the VPN is left alone after `MAX_RECONNECTS`, or after Gluetun refuses the request |
| `PORT_TEST_INTERVAL_SEC` | No | `3600` | Seconds between tests while the port is open |

## Reconnect when the port tests closed

Off by default. Set `RECONNECT_ON_CLOSED_PORT=true` to turn it on.

**Why.** A forwarded port can be set correctly everywhere and still be closed from outside. Some ProtonVPN servers forward the port on one public address and send the tunnel's traffic from another, so trackers, peers and Transmission's own port test all look at an address where the port is not open. Gluetun reports the port, this container sets it, Transmission listens on it, and nothing in the logs looks wrong. Only another server fixes it.

**What it does.** One `CHECK_INTERVAL_SEC` after a port has been set, the container asks Transmission to run its port test (the RPC method `port-test`, the same test as the button in Transmission's UI).

- **Open:** nothing more happens, and the port is tested again every `PORT_TEST_INTERVAL_SEC`.
- **Closed:** it first checks which port Transmission is really on. If that is not the forwarded port (Transmission restarted with an old one, or it was changed in the UI), the port is set again and no reconnect happens.
- **Closed** `CLOSED_CHECKS_BEFORE_RECONNECT` times in a row: it asks Gluetun to stop and start the VPN (`PUT /v1/vpn/status`), which makes Gluetun pick another server. The new port is set and tested the same way.
- **No answer** (Transmission unreachable, or its test site down): no reconnect. It tries again a few rounds later. The same goes for a closed result when Transmission's own port cannot be read.

After `MAX_RECONNECTS` reconnects in a row that did not open the port, the VPN is left alone for `RECONNECT_COOLDOWN_SEC`, so a provider whose forwarding is down altogether does not cause endless reconnecting. **It does not leave the VPN stopped.** From the moment a stop is sent, a start is owed, even if the answer to the stop is lost. Until Gluetun accepts the start the container does nothing else but ask for it; if it is told to stop in the meantime it asks once more on the way out; and at every start it asks Gluetun to make sure the VPN is running, which changes nothing when it already is.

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
| `1.1.0` | Optional reconnect when the port tests closed; documented defaults set in the script; timeouts on every request; images for amd64 and arm64 |
| `1.0.0` | Keeps Transmission's peer port in step with Gluetun's forwarded port |

## Built With

- Alpine Linux
- curl & jq
- Shell script

## License

MIT
