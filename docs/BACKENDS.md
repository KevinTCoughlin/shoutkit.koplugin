# Audio backends

KOReader core ships **no audio at all** — there is no sound API in the frontend
to build on. Every plugin that makes noise brings its own pipeline and its own
per-device plumbing. `koaudio/` is that plumbing, and this is the state of it.

## The interface

A backend is a module with a constructor and these methods. `koaudio/backends/null.lua`
is the minimal complete example; `mpv.lua` is the reference one.

```lua
Backend.name               -- string
Backend.capabilities       -- { pause =, seek =, volume =, metadata =, speed =, headers = } booleans
Backend.codecs             -- optional set, e.g. { mp3 = true }; nil = plays anything
Backend.is_available()     -- -> true | false, reason        (no instance needed)
Backend.new(opts)          -- -> instance

instance:play(item, opts)  -- item = { url =, title =, kind = "stream"|"file", headers = }
                           -- opts = { volume =, speed = }
instance:stop()
instance:pause() / :resume()
instance:seek(seconds) / :seek_to(seconds)
instance:set_volume(0..100)
instance:set_speed(rate)   -- only with capabilities.speed; 0.25..4, pitch kept
instance:poll()            -- -> status table | nil. MUST NOT BLOCK.
instance:is_running()      -- -> boolean
```

`codecs` uses the names in `koaudio/codecs.lua` (`mp3`, `aac`, `ogg`, `opus`,
`flac`, `wma`). Today: GStreamer declares `{ mp3 }`, Android `{ mp3, aac, ogg,
opus, flac }`, and mpv, ALSA and null declare none. The plugin hides stations
in other codecs from directory lists and greys them in favourites and recently
played; see "Codecs" below.

Two hard rules:

1. **`poll()` never blocks.** It is called from a UIManager task; a blocking
   read there freezes the whole reader.
2. **`is_available()` must be honest.** It runs at plugin load on every device.
   Returning true and then failing to make sound is worse than returning false
   with a reason the UI can show — see the GStreamer note below.

## Status

| Backend | Platform | State | Route |
|---|---|---|---|
| `mpv` | desktop, KOReader emulator | **working** | mpv process + embedded Lua control script |
| `android` | Android e-ink (Boox, …) | stub | `android.media.MediaPlayer` via JNI |
| `gstreamer` | Kindle | **written, untested on hardware**; MP3 only | `gst_control.sh` + `alsasink` |
| `alsa` | Kobo (i.MX6), PocketBook | stub | ALSA, + BlueALSA for A2DP, + a decoder |
| `gstreamer` | Kobo (MTK) | **written, blocked on A2DP**; MP3 only | `gst_control.sh` + `mtkbtmwrpcaudiosink` |
| `null` | anywhere | working | reports everything, plays nothing (tests) |

Probe order is `android → gstreamer → alsa → mpv`, set in `koaudio/detect.lua`.
`KOAUDIO_BACKEND=<name>` forces one and skips probing; `KOAUDIO_PLATFORM=<name>`
overrides platform detection. Both are how you test a backend you do not have
hardware for.

## Codecs

The directory's `codec` field is volunteer data. It is usually right, sometimes
missing (`""`, `UNKNOWN`), and sometimes wrong: a station listed as MP3 that
sends AAC. So the filter and the backend split the job:

* **Lists** (`directory/playable.lua`) hide a station only when its codec is one
  `koaudio/codecs.lua` recognises and the backend's set lacks. A missing or
  unrecognised codec is "unknown" and shown, because hiding on a guess would
  lose playable stations. *Radio → Settings → Show stations this device can't
  play* turns hiding off; the stations are then listed greyed out. A greyed
  station asks before playing ("Try anyway?"), since its label may be the
  wrong part.
* **The stream** is checked when it starts. `mpegaudioparse` fed AAC does not
  fail: it skips what it cannot parse, the pipeline sits in PLAYING, and there
  is no sound and no error. So `gst_control.sh` sits a sniffer between the
  fetcher and `gst-launch`: it reads the first 16 KB, names the codec with
  `gst_sniff.awk` (two consistent MPEG frame headers make MP3; three ADTS
  headers, ADIF or an MP4 `ftyp` make AAC; also Ogg, FLAC and HLS manifests),
  and for anything the chain cannot decode passes nothing on and writes
  `error_kind=unsupported_codec`, `codec=` and `fatal=1` to the status file. A
  file is checked the same way before its pipeline starts. The session reports
  a fatal error once instead of reconnecting six times, and the plugin tells
  the user what the station actually sends and stores that, so the lists judge
  the station by it from then on.

The sniffer also makes `playing` mean something: the control script used to
claim it a quarter-second after spawning, whatever arrived. Now it waits for the
sniffer's verdict, so a station that accepts the connection and sends nothing
stays `buffering` and is reported as never having played, rather than being
retried as a drop. If `od` or `awk` is missing the verdict is `unknown` and the
bytes go through as before; whether busybox on the device has both is one of
the open device checks in the roadmap.

## Playback speed

`capabilities.speed` says the backend can change the playback rate with the
pitch kept. `Player:set_speed(rate)` clamps to 0.25–4 (`Player.SPEED_MIN`,
`SPEED_MAX`; a host offers narrower steps), remembers the rate like the volume
and passes it to every later `play()` as `opts.speed`.
`Player:can_change_speed()` is the gate a UI checks: the backend declares the
capability and has `set_speed`, and the item is not a live stream. A live
stream always plays at 1×, whatever rate is remembered, since there is nothing
ahead of the live edge to play faster. Positions stay in media time at any
rate (see `docs/PROTOCOL.md`).

| Backend | Speed | Why |
|---|---|---|
| `mpv` | yes | starts at `--speed` with `--audio-pitch-correction=yes`; the `speed` command changes it, and the status file reports `speed=` |
| `gstreamer` | no | a rate is a seek event with `rate` set (`scaletempo` keeps the pitch), which `gst-launch` cannot send; baking it in at start would make `elapsed`, counted from the wall clock, wrong by that factor |
| `alsa` | no | `aplay` takes PCM at a fixed rate; the decoder in front of it would have to time-stretch |
| `android` | not yet | `setPlaybackParams(...setSpeed(rate))`, API 23+; notes in the stub |
| `null` | yes | records the rate, for tests |

The radio never offers speed: every station is a live stream, so
`can_change_speed()` is false for it on every backend and Now playing has no
speed control. The capability is there for podcast.koplugin, which vendors
koaudio.

## Request headers

`capabilities.headers` says the backend sends `item.headers` (`{ name = value }`)
with every HTTP request it makes for the item. They are for a server that wants
a sign-in, such as podcast.koplugin streaming from Audiobookshelf with an
`Authorization` header; the radio never sets them. A host checks the capability
before handing a backend an item that needs them, because a backend without it
ignores `item.headers` and the server answers 401.

A header usually carries a credential, so it never goes on a command line: any
user on the machine can read another process's arguments with `ps` or
`/proc/<pid>/cmdline`. How mpv does it is in `docs/PROTOCOL.md` ("Request
headers"). In short: `http-header-fields` in `<base>.headers.conf`, written by
`Util.write_private` (mode 0600 from the moment it exists), passed as
`--include=<path>`, and deleted as soon as mpv reports in, when it exits, at
stop, and when the start fails.

`play()` refuses, with `unsafe request header`, a name that is not an HTTP
token or a value with a control character or a comma (the separator in mpv's
list), rather than let one header become two.

| Backend | Headers | Why |
|---|---|---|
| `mpv` | yes | `http-header-fields` from a 0600 `--include` file |
| `gstreamer` | no | it fetches with `wget` or `curl` on a command line, so headers would need a private config file of their own, as mpv's do |
| `alsa` | no | no fetcher chosen yet |
| `android` | not yet | `MediaPlayer.setDataSource(context, uri, headers)` |
| `null` | no | |

## A backend with no live volume and no track metadata

GStreamer is that backend, and not by choice: `gst-launch-1.0` has no control
channel, so volume is baked into the pipeline when it starts, and no device it
runs on has an ICY-capable source element. The now-playing screen used to assume
both. What it does instead (`ui/nowplaying.lua`):

* **Volume.** No −/+ buttons. They could only record a level for the *next*
  pipeline, which reads as broken. One disabled row says *Volume: use your
  speaker or headphones*; on MTK Kobo the A2DP volume is on the speaker anyway.
  The sleep timer does not fade on such a backend and its chooser says so.
* **Track info.** The station name, then *No track info* while playing --
  never a blank line, and never a title left from something else. Paused and
  connecting say so as before.
* **Repaints and wake-ups.** The screen already repainted only when its text
  changed. With no metadata, once the stream is playing steadily the only thing
  that can change is the sleep timer's minute, so the poll drops from once a
  second to once every five seconds, or to the next minute boundary when that
  is sooner. Connecting and reconnecting still poll every second. The screen
  also no longer repaints one second after opening: it remembers the text it
  opened with.

## Why the remaining three are in this order of difficulty

**Android — easiest.** `MediaPlayer` does HTTP(S), the codecs, the buffering and
seeking. Nothing to cross-compile, no status file needed (it is in-process).
It does *not* expose ICY metadata, so live track titles need a separate probe
or go without. Prior art: `androidplayer.lua` in stradichenko/audiobook.koplugin.

**Kindle — easy, with one trap.** The firmware ships GStreamer because Amazon
uses it for Audible and TTS, so `playbin` handles stream, decode and output in
one line. The trap: some firmware builds are *stripped* of `audioconvert` and
`audioresample`, and the pipeline then starts and produces silence —
audiobook.koplugin issue #81. `is_available()` has to check for the elements,
not the binary. `gst-launch-1.0` also has no control channel, which is fine for
radio (no seeking) and not fine for podcasts.

**Kobo — two different devices wearing the same name.** Which one you have
decides everything, and the split is by SoC generation, not model year.

*MTK Kobos* (Clara Colour, Clara BW, Libra Colour — Mark 12 and later) ship
**GStreamer**, including a proprietary sink element, `mtkbtmwrpcaudiosink`, that
talks to MediaTek's own Bluetooth stack. That puts them far closer to Kindle
than to an older Kobo: a pipeline, not a hand-built decoder.

Two probe rounds on a real Clara Colour (`probe-clara-colour-1.txt`,
`probe-clara-colour-2.txt`) settled the shape of that pipeline, and it is not
the one this document assumed. What follows is measured, not inferred.

**There is no HTTP source element on the device.** Not `souphttpsrc`, not
`curlhttpsrc`; `giosrc` is built without the http backend and advertises only
`file` and `resource`; and `playbin` with an `http://` URI dies immediately with
*No URI handler implemented for "http"*. Of the 249 elements present, the only
network sources are `tcpclientsrc` and `socketsrc`, which speak TCP and know
nothing about HTTP. So this line, which earlier drafts of this file recommended,
cannot work on a Kobo:

    gst-launch-1.0 playbin uri=<url> audio-sink=mtkbtmwrpcaudiosink

**Something above GStreamer has to do the HTTP.** Both halves of that design are
confirmed working on the device:

    filesrc location=<file> ! mpegaudioparse ! mpg123audiodec \
        ! audioconvert ! audioresample ! <sink>          # exit 0

    cat <file> | gst-launch-1.0 fdsrc fd=0 ! mpegaudioparse ! mpg123audiodec \
        ! audioconvert ! audioresample ! <sink>          # exit 0

A file plays from `filesrc`, which is all a podcast needs. A stream plays from
`fdsrc` fed by a pipe, which is what radio needs, with the fetch done by
whatever we put on the other end of that pipe. `queue2` is present, so the
buffering belongs in the pipeline rather than in the fetcher.

Decoding is MP3-only: `mpg123audiodec` is the sole audio decoder on the device.
There is no `faad`, no `avdec_aac`, no libav at all, so an AAC station cannot be
played and the station picker has to filter on codec rather than fail at play
time.

**The sink lies about failure.** With nothing paired, `mtkbtmwrpcaudiosink`
tries the control socket four times, logs `skt_connect: failed to connect`, and
then reports `adev_open_output_stream: success` anyway. The pipeline prerolls,
runs to EOS and exits 0 — having made no sound and returned no error. Nothing a
backend can see in the exit status or the bus distinguishes "playing to a
speaker" from "playing to nowhere", so availability has to be decided *before*
the pipeline, by checking for the control socket directly.

That socket is `/tmp/audio.a2dp_ctrl`, an ordinary filesystem path, not the
abstract `@kobo:mtkbtmwrpc` socket earlier notes described — so orphan detection
is a `stat` and a `ps`, not a `/proc/net/unix` scan. After a full run,
`/proc/net/unix` held nothing.

**Nothing provides that socket while KOReader is running.** Under KOReader there
is no `bluetoothd`, no `mtkbtd`, no `/sys/class/bluetooth` and no hci interface
— the MediaTek Bluetooth middleware is Nickel's, and Nickel is stopped. Until
that is resolved, an MTK Kobo running KOReader has no audio path at all, and it
is the single open question this backend turns on. Round three has to answer it,
with a speaker paired from Nickel first:

  * does `/tmp/audio.a2dp_ctrl` exist while KOReader runs, after pairing?
  * if not, which Nickel-side process creates it, and can it be started alone?
  * with the socket live, does the file pipeline above actually make sound?

The remaining constraints stand as previously understood, and still need
confirming on hardware once there is sound at all:

  * **A2DP idles out in one to two seconds.** Between items, silence must keep
    flowing through a persistent pipeline, or the link drops and the next track
    loses its first second. *Not implemented; see "Keepalive silence" below.*
  * **Returning to Nickel after using Bluetooth can panic the kernel** and
    reboot the device. That is a MediaTek driver bug, not something a plugin can
    fix, and it belongs in a warning the first time a user enables audio.
    *Done* (`ui/mtkwarning.lua`): before the first station plays on an MTK Kobo
    the plugin says what can happen, once, and *Radio → Settings* can show it
    again. Nothing here says how to avoid the bug, so the warning claims no
    workaround and the plugin automates none; playback already stops when
    KOReader tears the plugin down. Whether stopping first actually helps is a
    device question.

**Keepalive silence: tried off-device, not built.** The device has the
elements for an in-pipeline approach (`audiotestsrc`, `liveadder` and
`audiomixer` are all in `probe-clara-colour-2.txt`): mix a live silence source
with the stream branch, so the sink never starves between items. Against
GStreamer 1.28, with `level` on the mixer's output, that pipeline produced
silence and nothing else. The stream branch is timestamped from zero by
`mpegaudioparse`, so its buffers reach the live mixer behind its running time
and are dropped as late -- from the first item, not only after a gap.

What would work is a single `gst-launch` reading `fdsrc` from a FIFO that is
fed the item's bytes and, between items, silent MP3 frames. That needs the
control script to outlive an item (today every play spawns a fresh one, and a
reconnect stops the player first), a silent-MP3 asset, and a much shorter
`queue2` -- otherwise a station change waits behind up to ten seconds of queued
silence, and the short queue then costs the buffering Wi-Fi needs. All of that
can be built and smoke-tested off-device, but the one thing it is for, A2DP
staying up, can only be seen on the device. It stays open until there is sound
on the device to measure against.

*i.MX6 Kobos* (Libra 2, Sage, Clara 2E, Elipsa) run standard BlueZ and have no
media framework at all: ALSA and nothing else. ALSA takes PCM only, so streaming
an MP3 URL needs a decoder in front of it — there is no one-liner — and output
means A2DP via BlueALSA, which must be cross-compiled. audiobook.koplugin ships
working build recipes (`cross-build-bluealsa.nix`); lean on those rather than
repeat them. KinAMP solves the decode half with a native daemon (miniaudio) —
exactly the shape `docs/PROTOCOL.md` is designed to accept.

Neither generation has a speaker or a headphone jack. On every current Kobo,
audio means Bluetooth, with no exceptions.

A sane order that avoids building everything at once:

1. **Settle the A2DP control socket**, because every step below it is blocked on
   there being an output at all;
2. **a local file on MTK**: `filesrc` through the decode chain to
   `mtkbtmwrpcaudiosink`, with the stale-pipeline cleanup and an availability
   check that does not trust the sink;
3. **then network streaming on MTK**, which is the same pipeline with `fdsrc`
   and a fetcher upstream of it — a different design from the file case, not a
   parameter change;
4. then i.MX6 via BlueALSA, the expensive one, which benefits from everything
   above it being settled first.

Detecting which generation you are on is a one-liner: KOReader exposes
**`Device:isMTK()`**, set per-model in `frontend/device/kobo/device.lua`. That
is what `koaudio/detect.lua` should branch on — not the product id, and not
crash.log.

`tools/probe-kobo.sh` (round one: what exists) and `tools/probe-kobo-2.sh`
(round two: what actually runs) execute on the device and report the framework,
the sink, the codec and source elements, the ALSA state and the Bluetooth stack.
Since a Kobo in USB mass storage mode has handed its disk to the host and is
running nothing, the device has to run them itself: `tools/2-probe-audio.lua`
and `tools/2-probe-audio-2.lua` are one-shot KOReader user patches that do
exactly that on next launch, write to `/mnt/onboard/probe-kobo-output*.txt`, and
rename themselves to `.done` so they never fire twice. Copy the pair to the
device, launch KOReader, reconnect USB, read the file. Results so far are kept
verbatim in `docs/probe-clara-colour-1.txt` and `-2.txt`.

That round trip costs a device reboot per question, which is why the next round
should be run over SSH instead: KOReader's SSH plugin is the same device, live,
with a shell.

## Hardware reality

This constrains the audience more than the software does. No current Kobo has a
speaker or a 3.5 mm jack; audio means Bluetooth, and only on Clara 2E, Sage,
Libra 2, Elipsa/2E, Libra Colour, Clara Colour and Clara BW. Kindle needs a
Bluetooth-audio model and a jailbreak. Android e-ink is the one platform where
this is unambiguous.

Identifying a Kobo is worth doing properly, because the three-digit product id
in `.kobo/version` says nothing on its own. KOReader has already written the
answer to `.adds/koreader/crash.log` on any device it has run on -- for example
`Detected a Kobo Clara Colour (393 => Spa Colour @ Mark 12)`, where **Mark 12
is the part that matters**: it means MTK, and therefore the GStreamer route.
`tools/install-kobo.sh` reads and reports that line.

Streaming also runs the Wi-Fi radio, the Bluetooth radio and a decoder
continuously on a device budgeted for approximately none of that. KinAMP
measures 4–5 %/hour with the frontlight on. Design against that number.
