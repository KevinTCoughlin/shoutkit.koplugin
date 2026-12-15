# Roadmap

Ordered by what unblocks the most. Nothing here has a date.

## v0.1 — the core, off-device ✅

- [x] Radio-Browser client: mirror discovery with failover, faceted search,
      tags, countries, click reporting
- [x] Station model that decides which URL is playable
- [x] PLS/M3U resolution, with HLS correctly left alone
- [x] `koaudio` playback core: state machine, backend seam, control protocol
- [x] mpv backend, with live ICY metadata
- [x] Dependency-free test suite (65 tests) and a CLI dev harness

## v0.2 — running inside KOReader

- [ ] Build the KOReader Linux emulator and actually run the plugin in it.
      **Everything in `ui/` and `main.lua` is unverified until this happens.**
- [ ] Fix whatever that reveals about `Menu`, `ButtonDialog` and `Trapper` usage
- [ ] Favourites round-trip through real `LuaSettings`
- [ ] Decide the e-ink refresh policy for the now-playing screen by looking at
      it, not by reasoning about it
- [x] Keep playing while reading. KOReader builds a plugin instance per screen,
      and the plugin stopped the radio when the file manager's instance closed,
      that is, whenever a book opened. Playback now has one owner per process
      (`playback/radio.lua`), the *Radio* menu works the same in the reader,
      and it stops on exit, restart, power-off and any `UIManager:quit()`.
      Emulator-tested with a real mpv process (`just emulator-smoke`).
  - [ ] On a device: the same across a real suspend and resume, where Wi-Fi
        goes down under the stream

## v0.3 — a device that makes sound

- [ ] Android backend (`MediaPlayer` via JNI) — the cheapest real hardware
- [ ] Wi-Fi lifecycle: keep the stream alive across KOReader's aggressive
      Wi-Fi power-down, and measure the battery cost honestly
- [x] Sleep timer, because falling asleep with the radio on is the actual use case.
      Set from the now-playing screen; survives a reconnect, cancels on stop,
      and fades the last minute only on a backend with live volume (not
      GStreamer). **Unverified on a device.**

## v0.4 — GStreamer: MTK Kobo and Kindle

One backend, two platforms. MTK Kobos (Clara Colour, Clara BW, Libra Colour)
ship GStreamer with a proprietary `mtkbtmwrpcaudiosink`, which makes them much
closer to Kindle than to an older Kobo — and much cheaper than the ALSA route
this roadmap used to assume for all Kobos.

- [x] Run `tools/probe-kobo.sh` on a device and settle which elements exist
- [x] Round two: settle which pipelines actually run. Local file and `fdsrc`
      both decode; there is **no HTTP source element at all**, so `playbin
      uri=http://…` is off the table and the fetch happens above GStreamer.
      MP3 is the only codec. Results in `docs/probe-clara-colour-2.txt`.
- [ ] **Round three, over SSH: the A2DP control socket.** With a speaker paired
      from Nickel, does `/tmp/audio.a2dp_ctrl` exist while KOReader runs? If
      not, which process provides it and can it be started alone? Everything
      below is blocked on this: under KOReader there is currently no Bluetooth
      daemon, and `mtkbtmwrpcaudiosink` reports success while playing to
      nothing.
- [x] Local file → decode chain → sink, with stale-pipeline cleanup. Written as
      `gst_control.sh` (the pipeline owner, since `gst-launch-1.0` has no
      control channel) plus `koaudio/backends/gstreamer.lua`, and driven end to
      end by `just gst-smoke` against a real GStreamer: play, pause, resume,
      seek, stop, and no orphaned pipeline afterwards. **Unverified on the
      device**, which needs the A2DP question answered first.
- [x] `is_available()` that checks the control socket rather than the sink,
      since the sink never reports failure
- [ ] Keepalive silence between items, or A2DP drops and eats the first second.
      **Tried off-device and left open**: the in-pipeline mixer that the device
      has the elements for drops the stream as late, and the design that would
      work changes how items start and stop, for a benefit only the device can
      show. Findings in `docs/BACKENDS.md`.
- [x] Warn once about the MediaTek driver bug that can panic the kernel on
      return to Nickel. Shown before the first station plays on an MTK Kobo,
      then turned off; *Radio → Settings* turns it back on. The docs give no
      way to avoid the bug, so the plugin claims none and automates none
      beyond stopping playback when KOReader exits, which it already did.
  - [ ] On the device: does the panic happen on this route at all, and does
        anything (stopping playback before leaving KOReader, say) avoid it?
        If something does, do it on exit and say so in the warning.
- [x] Network streaming: fetch above GStreamer, bytes into `fdsrc`, `queue2`
      for buffering — a different design from the file case. Smoke-tested
      against a local HTTP server; not yet against a real station on a device.
- [x] Decide what the UI does with a backend that cannot change volume live and
      reports no track metadata — both are consequences of `gst-launch` having
      no control channel. Decided: no Volume −/+ (one disabled row says to use
      the speaker), the station name plus *No track info* instead of a blank
      title, and a five-second poll once playing steadily, since nothing on
      screen can change but the sleep timer's minutes. The sleep timer already
      stops instead of fading. See `docs/BACKENDS.md`. **Not yet looked at on
      e-ink.**
- [x] Filter the station list to MP3: there is no AAC decoder on the device.
      Backends declare a `codecs` set (GStreamer: MP3); directory lists hide
      what the backend cannot decode and say how many, favourites and
      recently played keep and grey it, and a setting shows everything. The
      directory's codec field can be wrong, so `gst_control.sh` also sniffs
      the first bytes and refuses AAC with a message instead of playing
      silence, and the plugin remembers what it heard.
  - [ ] On the device: the sniffer runs on busybox `dd`, `od` and `awk` (if
        any is missing it lets the bytes through, as before), and a real AAC
        station is refused rather than silent
- [ ] Kindle: the same backend with `alsasink`, probing for
      `audioconvert`/`audioresample` rather than just the binary
- [ ] Decide whether to reuse KinAMP's daemon instead of writing another one

## v0.5 — i.MX6 Kobo

The expensive one, and now clearly last: BlueZ devices (Libra 2, Sage, Clara 2E,
Elipsa) have no media framework at all.

- [ ] ALSA backend, in the stages in `docs/BACKENDS.md`
- [ ] BlueALSA cross-build, leaning on audiobook.koplugin's recipes
- [ ] Bluetooth pairing delegated to `kobo.koplugin` rather than reimplemented

## Later

- [x] Station search history and a "recently played" list
- [x] Vote from the now-playing screen (the API supports it; it is one call)
- [ ] Publish to the `koreader-plugin` GitHub topic so the community AppStore
      and plugin index pick it up — only once a device backend works
- [x] Reconnect policy for a dropped stream, with backoff

## Explicitly not planned

- **Bundling a station dump.** The live API is the point. Favourites cover the
  offline case.
- **Our own ICY client in Lua.** Every backend's pipeline already parses ICY;
  re-doing it above the seam would mean two HTTP connections per station.
