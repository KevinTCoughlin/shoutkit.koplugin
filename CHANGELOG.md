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

### Fixed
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
