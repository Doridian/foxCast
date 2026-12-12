# Google Cast: Playing Media on Chromecasts

`foxCast play -cast` plays a URL or local file on a Google Cast device
(Chromecast, Chromecast with Google TV, TVs with Cast built in, Nest speakers
and speaker groups) through the **Default Media Receiver**, Google's player
app every device has. It reuses `play`'s file server and Matroska transmux, so
the same files work as on AirPlay, within the device's codec support.

```bash
foxCast discover                                   # lists Cast devices after AirPlay ones
foxCast play -cast ./movie.mp4                     # pick a device
foxCast play -cast -target 10.0.0.30 /mnt/nas/movie.mkv
foxCast play -cast -target 10.0.0.31 -port 32187 song.flac   # a speaker group
```

Sources: Chromium's `cast_channel.proto` and `cast_message_util.cc` (the
channel and its message types), pychromecast (`socket_client.py`,
`controllers/media.py`; MIT), node-castv2's protocol description, and Google's
Web Receiver reference (`MediaInformation`, `LoadRequestData`) and "Supported
Media for Google Cast". foxCast's implementation has been tested against its
in-process receiver (`internal/cast/receiver.go`) only: no Cast hardware was
available. Screen mirroring (Cast Streaming) is not implemented yet.

## Discovery

DNS-SD service `_googlecast._tcp`. Single devices listen on port 8009; a
speaker group is advertised by its leader on another port (from the SRV
record), and is played to like a device. TXT keys used:

| Key | Meaning |
|-----|---------|
| `id` | device UUID, 32 hex digits |
| `fn` | friendly name, e.g. `Living Room TV` (the instance name is `<model>-<id>`) |
| `md` | model, e.g. `Chromecast`, `Google Nest Mini`, `Google Cast Group` |
| `ca` | capability bits, decimal: 1 video out, 2 video in, 4 audio out, 8 audio in, 16 dev mode, 32 multizone group |
| `rs` | what is showing, e.g. `YouTube`; empty when idle |

Others (`cd`, `rm`, `ve`, `ic`, `st`, `bs`, `nf`) are not used.

## Channel

TLS to the device. The certificate is self-signed per device. Chrome
authenticates the device instead with the `urn:x-cast:com.google.cast.tp.deviceauth`
challenge, checked against Google's Cast root CA; pychromecast, like foxCast,
skips it. The device does not authenticate the sender.

Each message is a 4-byte big-endian length followed by a protobuf
`CastMessage` of at most 64 KiB:

| # | Field | Type |
|---|-------|------|
| 1 | `protocol_version` | enum, `CASTV2_1_0` = 0 |
| 2 | `source_id` | string |
| 3 | `destination_id` | string |
| 4 | `namespace` | string |
| 5 | `payload_type` | enum, `STRING` = 0, `BINARY` = 1 |
| 6 | `payload_utf8` | string (JSON) |
| 7 | `payload_binary` | bytes |

Fields 1–5 are proto2 `required`. Newer devices add 8 `continued` and 9
`remaining_length` for split messages; foxCast skips unknown fields.
`internal/cast/message.go` encodes these few fields itself instead of using a
protobuf library; its test vectors come from `protoc --encode`.

Endpoints are named by ID: the sender is `sender-0`, the receiver platform
`receiver-0`, and each running app has a `transportId`. Before anything else is
sent to an endpoint, the sender opens a **virtual connection** to it. A message
without one is dropped without a reply.

| Namespace | Messages |
|-----------|----------|
| `urn:x-cast:com.google.cast.tp.connection` | `CONNECT`, `CLOSE` (either side; the device sends it when an app stops) |
| `urn:x-cast:com.google.cast.tp.heartbeat` | `PING` / `PONG`, both directions. Senders ping every 5 s and give up after 30 s of silence |
| `urn:x-cast:com.google.cast.receiver` | `GET_STATUS`, `LAUNCH {appId}`, `STOP {sessionId}` → `RECEIVER_STATUS`, `LAUNCH_ERROR`, `INVALID_REQUEST` |
| `urn:x-cast:com.google.cast.media` | `LOAD`, `PLAY`, `PAUSE`, `SEEK`, `STOP`, `GET_STATUS` → `MEDIA_STATUS`, `LOAD_FAILED`, `LOAD_CANCELLED`, `INVALID_REQUEST`, `ERROR` |

Requests carry a `requestId`, echoed in the reply. Messages the device sends
on its own (status changes) carry `requestId` 0 and destination `*`.

## Playing media

1. `CONNECT` to `receiver-0`, `GET_STATUS`. If the Default Media Receiver
   (app ID `CC1AD845`) is already running, it is reused. Otherwise
   `LAUNCH`, then poll `GET_STATUS` until the app appears with a
   `transportId`.
2. `CONNECT` to the app's `transportId`.
3. `LOAD` to the transport:

   ```json
   {"type": "LOAD", "requestId": 3, "sessionId": "<app sessionId>",
    "autoplay": true, "currentTime": 0,
    "media": {"contentId": "http://10.0.0.2:41234/master.m3u8",
              "contentUrl": "http://10.0.0.2:41234/master.m3u8",
              "contentType": "application/x-mpegurl", "streamType": "BUFFERED",
              "hlsSegmentFormat": "fmp4", "hlsVideoSegmentFormat": "fmp4",
              "metadata": {"metadataType": 0, "title": "movie.mkv"}}}
   ```

   The reply is a `MEDIA_STATUS` whose `status[0].mediaSessionId` the later
   `PLAY`/`PAUSE`/`SEEK` commands name; or `LOAD_FAILED` with a
   `detailedErrorCode`.
4. Follow `MEDIA_STATUS` from the transport. Playback is over when that media
   session goes `IDLE` with an `idleReason`: `FINISHED` (the end), `CANCELLED`
   (stopped on the device), `INTERRUPTED` (another sender loaded something)
   or `ERROR`, which is usually preceded by an `ERROR` message with the
   detailed code. A `RECEIVER_STATUS` without the app, or a `CLOSE` from its
   transport, means the app was quit (the remote's Back or Home button).
5. On Ctrl+C, `STOP {sessionId}` on the receiver namespace quits the app, and
   the device returns to its ambient screen. This matches what AirPlay's
   `/stop` does. After `INTERRUPTED` the app belongs to the other sender and is
   left running.

### What to tell the receiver

- **`contentType`** decides the player: HLS (`application/x-mpegurl`) and DASH
  (`application/dash+xml`) go to the Web Receiver's adaptive player, anything
  else to a `<video>`/`<audio>` element (or an image). foxCast takes it from
  the file extension, else from the server's `Content-Type` (HEAD), else
  assumes `video/mp4`.
- **`hlsSegmentFormat`/`hlsVideoSegmentFormat`** default to MPEG-TS. For fMP4
  segments both must be `fmp4`, or the player fails to parse them. foxCast's
  transmux always produces fMP4. For a remote HLS URL foxCast reads the
  playlist (and the first variant of a master playlist) and sets `fmp4` when
  it has an `#EXT-X-MAP`.
- **CORS:** the Web Receiver runs as a page from `www.gstatic.com`, and its
  adaptive player fetches playlists and segments by script. The responses
  need `Access-Control-Allow-Origin`, or loading fails (`detailedErrorCode`
  311 for an HLS master playlist). foxCast's file server sends `*` and answers
  preflight requests. A remote HLS/DASH URL without CORS headers cannot be
  cast through the Default Media Receiver; progressive files (MP4, WebM, MP3)
  do not need them.

### Codecs

The Default Media Receiver plays what the device's decoder does. Every Cast
device plays H.264 and AAC/MP3/FLAC/Opus/Vorbis; HEVC, VP9, AV1, HDR and AC-3/E-AC-3
pass-through depend on the model (Chromecast with Google TV and Ultra: HEVC
and HDR; 1st–3rd generation Chromecast: H.264 and VP8 only). foxCast does not check
the model: transmuxed MKVs with HEVC video play only where it is supported.
Audio-only devices and groups play audio and ignore video tracks.

## Not implemented

- Device authentication (`deviceauth`).
- Opening YouTube and other links in their Cast apps. Each app has its own
  protocol (YouTube's is the "lounge" API), so `play -cast` with such a link
  asks for `-app never` instead.
- Screen and audio mirroring: Cast Streaming (`urn:x-cast:com.google.cast.webrtc`
  OFFER/ANSWER, RTP over UDP).
- Volume, queues, subtitles tracks (`tracks` in `LOAD`), the tray app.
