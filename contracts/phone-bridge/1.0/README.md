# Phone Bridge 1.0 Contract

Phone Bridge carries raw TCP bytes between an Afield Connector and a paired
iPhone running iCTRL, through the owner's device tunnel. The tunnel moves the
frames as opaque JSON messages; neither the server nor the control plane relays
or interprets them.

```text
Connector local iCTRL client (127.0.0.1:18200 loopback listener)
  → afield.v1.Device/phone_attach duplex stream (owner device tunnel)
  → Afield iOS PhoneBridgeClient
  → iCTRL runner on the phone (127.0.0.1:8200)
```

`phone-bridge/1.0` is independent of the application version. Additive fields
are allowed; unknown fields must be ignored by all ends. Removing or renaming a
field requires `2.0`.

## Transport: `afield.v1.Device/phone_attach`

A duplex MeshCall call on the owner's device tunnel. The request input is
defined in `duplex.schema.json`:

- `port` — optional; defaults to and must equal `8200` (iCTRL). Any other value
  is rejected at both ends before a bridge is opened.
- `purpose` — optional caller label; never part of authorization or routing.

The two streams carry the JSON frames defined in `frames.schema.json`:

- **input stream** (phone → connector): `hello`, `ready`, `data`, `error`,
  `close`, `ping`, `pong`.
- **output stream** (connector → phone): `registered`, `open`, `data`, `close`,
  `error`, `ping`, `pong`.

Frames are JSON messages. `data` is base64 of the raw TCP bytes.

### Phone → connector frames (input stream)

```json
{"type":"hello","deviceId":"...","name":"iPhone","appVersion":"1.0","bridgeVersion":"1"}
{"type":"ready","bridgeId":"pb_...","port":8200}
{"type":"data","bridgeId":"pb_...","seq":1,"data":"..."}
{"type":"error","bridgeId":"pb_...","code":"port_refused","message":"..."}
{"type":"close","bridgeId":"pb_...","reason":"eof|error|timeout|revoked"}
{"type":"ping"}
{"type":"pong"}
```

### Connector → phone frames (output stream)

```json
{"type":"registered","deviceId":"..."}
{"type":"open","bridgeId":"pb_...","port":8200,"connectorName":"MacBook-Pro"}
{"type":"data","bridgeId":"pb_...","seq":1,"data":"..."}
{"type":"close","bridgeId":"pb_...","reason":"eof|timeout|error|revoked"}
{"type":"error","bridgeId":"pb_...","code":"...","message":"..."}
{"type":"ping"}
{"type":"pong"}
```

`hello`, `registered`, `ping` and `pong` are channel-scoped: one attach
session carries several bridges, one per local iCTRL TCP connection, and every
bridge-scoped frame carries its `bridgeId` (`pb_` + 8–64 URL-safe characters).

## Limits

- Allowed target ports: `[8200]` only; the phone hard-checks the same value.
- Max frame: 1 MiB decoded `data` bytes (1398104 base64 characters). Senders
  chunk TCP reads at 64 KiB; receivers reject oversized frames without
  truncating them.
- Idle bridge timeout: 300 s (frames on the bridge reset it).
- Max concurrent bridges per device: 4.
- Liveness: `ping` / `pong` heartbeat; an attach session with no traffic for
  90 s is closed.
- One writer per direction: `seq` is strictly increasing per bridge and per
  direction, starting at 1 (or 0); a gap or duplicate closes that bridge with
  `error`.

## State machine

```text
attach → hello/registered → open → phone ready → relaying
                                      │
                                      ├─ phone close → close
                                      ├─ connector close → close
                                      ├─ attach closed → close (all bridges)
                                      └─ idle timeout → close
```

- The connector opens a bridge (`open`) for each accepted local TCP connection;
  the phone dials `127.0.0.1:8200` and answers `ready` (or `error`).
- Frames for an unknown `bridgeId` are dropped for a closing session and
  reported with `error` for a live one.
- A phone reconnect (`hello` with the same or a new `deviceId`) revokes every
  bridge of the previous session and closes them with `reason: "revoked"`.
- A duplicate attach from the same device supersedes the previous one; the
  previous session's bridges are closed with `reason: "revoked"`.

## Security

- `phone_attach` is owner-only: collaborator, MCP and control-plane callers are
  rejected (`permission_denied`). It is not listed in read-only or shared
  method allowlists.
- The client never puts an iCTRL token or the pairing secret in a frame, URL
  or log line. iCTRL's X25519 pairing and HMAC-SHA256 envelope stay end-to-end
  between the connector's iCTRL client and the phone's iCTRL runner; the phone
  bridge only forwards bytes.
- Connector logs record bridge ids, ports and status changes only — never frame
  payloads.
- Normal and E2EE device modes both work: in E2EE mode the tunnel's Noise_IK
  session protects the attach streams; the control plane never sees the bytes.

## Fixtures

`fixtures/valid/` contains accepted examples for `frames.schema.json` and
`duplex.schema.json`; `fixtures/invalid/` contains rejected examples. The
connector test suite validates every valid fixture against its definition and
every invalid fixture as rejected.
