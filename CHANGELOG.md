# Changelog

## Unreleased

### Added
- Radio-Browser directory client: mirror discovery with per-request failover,
  faceted search (genre, country, language, codec, bitrate), tag and country
  vocabularies, and click reporting back to the directory.
- `koaudio` playback core: a backend-agnostic state machine plus the
  status-file/command-file control protocol in `docs/PROTOCOL.md`.
- mpv backend, including live ICY track metadata, volume and seek.
- PLS/M3U playlist resolution that correctly refuses to unwrap HLS manifests.
- KOReader plugin UI: browse by genre/country/name, popular stations,
  favourites, and a now-playing screen. **Not yet run in the emulator.**
- `bin/shoutkit` development harness and a dependency-free test suite.
- GStreamer backend for Kindle and MTK Kobo, built to what two probe rounds on
  a real Clara Colour established rather than to `playbin uri=`, which no Kobo
  can do: `gst_control.sh` owns the pipeline and speaks the file protocol,
  since `gst-launch-1.0` has no control channel. A local file plays through
  `filesrc`; a stream is fetched by wget or curl and piped into `fdsrc`,
  because the firmware has no HTTP source element. Seeking is byte-offset
  arithmetic over a known duration, and `is_available()` checks the A2DP
  control socket rather than trusting a sink that reports success while playing
  to nothing. `just gst-smoke` drives the whole thing against a real GStreamer.
- Sleep timer on the now-playing screen (15–90 minutes). It shows the minutes
  left, keeps its deadline across a reconnect, is cancelled by Stop, and fades
  the last minute only on a backend with live volume; on GStreamer it just
  stops. The volume is put back afterwards, so the next station is not silent.
- Reconnect for a dropped stream: bounded exponential backoff (2 s doubling to
  a 60 s cap, six attempts) with jitter, a message when it gives up, no
  reconnect after Stop, and none for a stream that never played. Playback now
  runs through a `playback/session.lua` that the plugin ticks in the
  background, so this works with the now-playing screen closed.
- Recently played list and station search history, stored in the plugin's
  settings, bounded (20 and 15), deduplicated, and clearable from their menus.
- Vote from the now-playing screen. The directory's ten-minute refusal and HTTP
  429 are explained instead of shown as errors, a rate limit is not retried
  against the other mirrors, and a station already voted for shows "Voted".
- `just fuzz`: a seeded fuzz harness (`spec/fuzz.lua`) for the saved lists, the
  playback session and vote replies. A fixed slice runs in `just test`.
- Codec filtering. Backends declare the codecs they decode (`Backend.codecs`;
  GStreamer: MP3; Android: MP3, AAC, Ogg, Opus, FLAC; mpv: no limit), with the
  names in `koaudio/codecs.lua`. Directory lists hide stations the backend
  cannot decode and add a row saying how many; favourites and recently played
  keep them greyed and ask before playing one. A missing or unrecognised codec
  is never a reason to hide. New setting: *Radio → Settings → Show stations
  this device can't play*.
- The GStreamer control script checks the first 16 KB of a stream or file
  (`gst_sniff.awk`) and refuses AAC, MP4, Ogg, FLAC and HLS with
  `error_kind=unsupported_codec` and `fatal=1` (`docs/PROTOCOL.md`), where it
  used to sit in PLAYING making no sound. The session reports a fatal error
  once instead of reconnecting, and the plugin says what the station really
  sends and remembers it for later lists (bounded to 100 stations).
- The now-playing screen on a backend without live volume or track metadata:
  no Volume −/+ (one disabled row says to use the speaker), the station name
  and *No track info*, and a five-second poll once playing steadily.
- A one-time warning about the MediaTek Bluetooth driver bug before the first
  station plays on an MTK Kobo, with *Radio → Settings → Warn about the
  MediaTek Bluetooth bug* to see it again.
- `just fuzz` covers codec strings, the list filter, codec notes and the
  sniffer; `just gst-smoke` covers an AAC stream and file, a server that sends
  nothing, and a hostile URL.
- `koaudio` playback speed, upstreamed from podcast.koplugin #16: a `speed`
  capability, `Player:set_speed`/`can_change_speed` (0.25–4, pitch kept, the
  rate remembered for later plays), mpv starting at `--speed` with pitch
  correction and taking a `speed` command, and a `speed=` status line. Only mpv
  and null declare it. A live stream always plays at 1×, so the radio offers
  no speed control on any backend; specs and the session fuzz target hold it
  to that. `docs/PROTOCOL.md` and `docs/BACKENDS.md` describe it.
- `koaudio` request headers, upstreamed from podcast.koplugin #19:
  `item.headers` and `capabilities.headers`, for a server that wants a
  sign-in. mpv reads them as `http-header-fields` from a 0600 `--include` file
  (`Util.write_private`) that is deleted once mpv reports in, when it exits, at
  stop and on a failed start, so a header value is never on mpv's command line
  or in `ps`. A header that could break out of the option is refused. The
  radio sends none; podcast.koplugin uses it for Audiobookshelf.

### Changed
- The GStreamer backend reports `playing` only once the first bytes of a stream
  have arrived and been judged decodable. A station that accepts the
  connection and sends nothing stays `buffering`, and is reported as never
  having played instead of being retried as a dropped stream.

### Fixed
- A URL that starts with "-" now reaches mpv, curl and wget as a URL. Shell
  quoting kept it one argument, but each program read it as an option: a
  station whose URL was `--log-file=<path>` had mpv overwrite that file. mpv,
  the directory's curl transport and the GStreamer script's wget and curl now
  get `--` before the URL. Stations from the directory or the settings file
  also need an http, https or rtsp URL without control characters, so the
  directory can no longer hand the players a `file://` URL or a newline.
- The now-playing screen shows the song from an ICY title instead of the title
  as sent: `text="Artist - Title" song_spot=...` (Triton) shows the song,
  `title=` and `artist=` fields are combined, and an ad-break cue
  (`text="Spot Block End"`, also wrapped as iHeart does) shows no song. The
  rules follow the ShoutKit apps (`playback/icy.lua`).
- ICY titles in Latin-1 show correctly through mpv: valid UTF-8 is kept and
  anything else is read as Windows-1252. mpv guessed the encoding before, and
  showed "Sólstöður" as "Sólstöđur".
- A setting of the wrong type in a hand-edited `shoutkit.lua` reads as its
  default. A `volume` saved as a string raised in the mpv backend's clamp, so
  nothing would play.
- The players' status, command and log files went to the working directory
  whenever `SHOUTKIT_RUNTIME_DIR` was unset: `Util.runtime_dir` walked a list
  of `os.getenv` results with `ipairs`, which stops at the first nil. It now
  takes `SHOUTKIT_RUNTIME_DIR`, `XDG_RUNTIME_DIR`, `TMPDIR`, then `/tmp`. From
  podcast.koplugin #19.
- Opening a book no longer stops the radio. KOReader builds a new plugin
  instance for every screen, and the plugin's player belonged to the file
  manager's instance, which stopped it on `CloseWidget` as the book opened;
  the reader's own *Radio* menu then showed *Now playing* greyed out.
  Playback, the background tick, the sleep timer, reconnects, settings and
  vote cooldowns now belong to one object per KOReader process
  (`playback/radio.lua`), shared by the file manager's and the reader's
  instances, so there is one player and one background tick however many
  screens come and go. It stops on `Exit`, `Restart`, `PowerOff` and `Reboot`,
  and on any `UIManager:quit()` (the file manager's own exit sends no event).
  `just emulator-smoke` now plays a station across file manager, book, menu,
  book-to-book and suspend/resume switches, lets the sleep timer and a
  reconnect run in the reader, and checks that the backend is gone after both
  ways of quitting.
- A station URL can no longer run shell commands through the GStreamer control
  script, which pasted it unquoted into the `sh -c` line that starts the fetch
  and the pipeline (`http://x/;touch /tmp/f` ran `touch`).
- The now-playing screen no longer repaints one second after opening with the
  same text; on e-ink that was a visible flash.
- The fuzz harness's random source gave the same first draw to runs of about
  2,000 neighbouring cases, so the 1,500-case slice in `just test` only ever
  took one branch of each target's first decision. It now discards a few rounds
  first.
- A `favourites` setting that is not a list (a hand edit, a damaged file) no
  longer raises when the favourites menu opens or a station is starred.
- Removing a favourite that the settings file held twice now removes both
  copies; the second kept "Remove favourite" on screen.
- A saved station is rebuilt field by field instead of trusted, so one whose
  URL is a number is dropped rather than reaching the playlist parser.
- Starring a station from Now Playing updates the button straight away; it
  waited for the stream's status text to change.
- Favourites: two directory entries sharing a stream URL are now separate
  favourites. Adding the second one removed the first instead, while Now
  Playing still offered "Add favourite". Matching is by UUID, and by URL only
  for stations that have no UUID.
- The JSON fallback decoder no longer raises on a signed `\u` escape or on
  deeply nested arrays; both are now ordinary decode errors.
- Directory responses of the wrong shape (a number for the tag list, a
  non-string mirror name, a non-table vote reply, a station whose country code
  or codec is not a string) are skipped or reported instead of raising.
- A playlist starting with a UTF-8 byte-order mark keeps its first entry.
- An HLS manifest served under an `.m3u` URL or an M3U content type is handed
  to the player whole rather than unwrapped to its first segment, and content
  types are compared case-insensitively.
- A line break in an ICY stream title can no longer inject keys such as
  `state=` into the mpv backend's status file.
- Whitespace trimming in playlists and tags is linear; a long run of spaces
  took quadratic time.
