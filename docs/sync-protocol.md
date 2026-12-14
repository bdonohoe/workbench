# The sync protocol

How the new iPhone and iPad app keeps its own copy of a Mac's state. It runs
inside the companion protocol's WebSocket (`CompanionProtocol.swift`), so it
works on every path the current app uses: the home network, Tailscale and the
relay. The current app never sees any of it.

Code: `BenchKit/Sources/BenchKit/Sync/` (shared), `Bench/Companion/CompanionServer+Sync.swift`
and `Bench/Companion/DeviceTrust.swift` (Mac).

## 1. Pairing and the handshake

### The pairing code

The Mac's Settings show one QR code at a time. With "Version 2.0 or later" chosen, it's this one:

```
bench://enroll?host=<tailnet name or local-only id>&key=<Mac key fingerprint>&code=<one-time code>&name=<Mac name>[&mac=<Bonjour id>&fp=<certificate pin>]
```

- `code` works once and for two minutes. The Mac makes a new one when it's used
  or about to expire. A photo of an old code is useless.
- `key` is the fingerprint of the Mac's long-lived P-256 signing key
  (`DeviceKeys.fingerprint`: base64url of the first 16 bytes of SHA-256 of the
  X9.63 public key). The device refuses any Mac that can't sign with that key.
- There is no lasting secret in the code, unlike `bench://pair?token=…`.

The first pairing has to reach the Mac directly (home network or Tailscale),
which is where you are when you scan a code on its screen. After that the Mac
sends the relay details over the sealed connection (`DeviceAccess`).

A device moving over from the current app can send the old pairing token as
its code. The Mac accepts it once per device and the device then uses its own
key.

### The handshake (`DeviceHandshake`)

A SIGMA-style exchange: one-time X25519 keys for the connection, each side
signing the transcript with its long-lived P-256 key.

| Step | Direction | Message | Contents |
|---|---|---|---|
| 1 | device → Mac | `ClientMessage.device(.hello)` | version, device fingerprint (nil while pairing), one-time public key, 16 random bytes |
| 2 | Mac → device | `ServerMessage.device(.challenge)` | Mac public key, one-time public key, 16 random bytes, Mac signature over the transcript + `"mac"` |
| 3 | device → Mac | `ClientMessage.device(.proof)` | sealed with the new keys: device signature over transcript + `"device"`; while pairing, its public key, name and the code |
| 4 | Mac → device | sealed `welcome`, `icons`, `access` | as for any client |

- Transcript: `SHA-256("workbench-device-v1" ‖ device id ‖ 0 ‖ device one-time key ‖ device nonce ‖ Mac key ‖ Mac one-time key ‖ Mac nonce)`.
- Keys: HKDF-SHA256 over the X25519 shared secret, salted with the transcript,
  64 bytes: the first 32 seal device → Mac, the last 32 Mac → device.
- Frames after step 2 are ChaCha20-Poly1305 with a per-direction counter as the
  nonce (`SealedChannel`). A dropped, replayed or reordered frame fails to open
  and the Mac closes the connection.
- Failures are throttled per address on every listener (`HelloThrottle`).
- Forward secrecy: the connection keys come only from the one-time keys.

### Devices on the Mac

`paired-devices.json` in the support folder: id (key fingerprint), name, public
key, added, last seen. Settings lists them under "Devices Paired by Key" and can
remove any one, which also closes its connections. The Mac's signing key is in
the keychain (a file beside the token if the keychain refuses it).

## 2. Features

After the welcome the device sends `features`, including `sync` and the usual
ones (`results`, `queue`, `agents`, `turnTimes`, `imagePreviews`, `paging`,
`codeReview`, `keepalive`, `sideQuestions`, `theme`, `planUsage`, `usage`, …).
A client with `sync` no longer receives `ServerMessage.projects`.

## 3. The project list

`SyncClientMessage.subscribeHost(since: SyncPosition?)`

- `SyncPosition` is `(epoch, seq)`. The epoch changes whenever the Mac's
  companion starts.
- The Mac keeps the last 500 patches (`HostJournal`). A client that's behind
  gets each missed `hostPatch`; a client with no position, an old epoch, or a
  position older than the history gets `hostReset` with the whole list and all
  live state.
- `HostPatch`: `upserts` (whole projects with sessions, minus live state),
  `removed` ids, `order` when something moved, `meta` (selected project, groups,
  accounts, inactive time) when it changed. Applying a patch: `ProjectsSnapshot.applying`.
- The Mac builds a snapshot every second while a client is connected and right
  after actions, as before. Only differences go out.

### Live state

`SessionLive` (current step, recent tools, note, context, subagents,
compacting) changes too often to keep. It travels as `live([sessionID: SessionLive])`,
for changed sessions only, and in full after a catch-up. The phone keeps it in
memory and lays it over the stored sessions.

## 4. Conversations

- `subscribeChat(sessionID, after: messageID?)`: with `after`, the Mac sends
  `chatAppend` with what came after that message if it's in the latest page,
  otherwise `chatReset` with the latest page and `hasMore`.
- New messages arrive as `chatAppend`. A rewritten transcript arrives as
  `chatReset`.
- `earlierChat(sessionID, before:)` returns `chatEarlier` with `hasMore`.
- The Mac watches the transcript file for writes (`TranscriptFileWatch`,
  at most four reads a second) and still reads it once a tick as a fallback.
- Pictures come as previews; the whole picture with `ClientMessage.image`.

## 5. Commands and receipts

`SyncClientMessage.command(SyncCommand)`: `{ id, body }`.

- `id` is made on the phone when the action is saved to its outbox, and is the
  same on every retry.
- Bodies: `answer(sessionID, requestID, allow)`, `answerQuestions(sessionID, requestID, answers)`,
  or `message(ClientMessage)` for any other action.
- `requestID` is `CompanionSession.requestID`, a hash both sides compute from
  the request on screen. If the session's current request has a different id,
  the Mac refuses with outcome `stale` and does nothing.
- The Mac answers every command with `receipt(SyncReceipt)`: `applied`,
  `refused` (with a reason), or `stale`, plus the session a command opened.
- `CommandLedger` keeps receipts by id for a week on disk. A command seen before
  gets its first receipt again and is not applied twice.

## 6. Other subscriptions

- `watchArtifacts(projectID)` / `unwatchArtifacts`: `artifacts` when they change.
- `watchDay(daysBack)` / `unwatchDay`: `day` when it changes.
- The Mac rereads both every 10 seconds while watched. The phone never polls.
- Changes, files, plan usage, usage and theme use the existing watch messages,
  which already push on change.
- `devices`: the Mac's list of paired devices, for Settings.

## 7. What stays the same

The current app's protocol (version 9) is untouched: `hello` with the token,
whole snapshots, `watchTranscript`. The Mac serves both at once. Mac-to-Mac
remote access keeps using the current protocol.
