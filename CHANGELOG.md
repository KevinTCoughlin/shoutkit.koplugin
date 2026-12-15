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

### Fixed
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
