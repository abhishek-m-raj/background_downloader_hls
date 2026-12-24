## 0.3.0

* Upgraded `background_downloader` dependency to `^9.8.1` (requires Dart `>=3.13.0` and Flutter `>=3.47.0`).
* Refactored `HlsDownloader` to use `background_downloader`'s native HLS `LogicalTask` (`HlsDownloadTask`, `registerHlsLogicalTaskHandler()`), `Transfer` API, `RetryConfig.unreliableNetwork`, `TransferHint`, `stallTimeout`, and SQLite-backed pause/resume/cancel/cleanup.
* Removed `flutter_hls_parser` dependency in favor of `background_downloader`'s RFC 8216 `M3u8Parser` (retaining a lenient fallback line parser for malformed playlists).
* Added `HlsOutputMode.localPlaylist` and `HlsOutputMode.stitchSegments` support, preserving AES-128 decryption using locally downloaded key files and atomic `.part` -> rename writes.
* Added resilient exponential backoff + jitter retries for playlist, key, and external subtitle HTTP requests, plus live playlist detection (`allowLivePlaylist`).
* Added full internal & external subtitle support (`HlsSubtitlePolicy.alwaysDownloadBoth` by default):
  * Supports internal `#EXT-X-MEDIA:TYPE=SUBTITLES` renditions (with `HlsSubtitleSelection` and `subtitleLanguages`) and external `.vtt`, `.srt`, `.m3u8`, `.ass`, `.ssa`, `.ttml` tracks via `HlsExternalSubtitle`.
  * Converts `.srt` to `.vtt` and merges multi-segment WebVTT playlists into standalone `.vtt` sidecar files.
  * Attaches external subtitles into rewritten local master `.m3u8` playlists (automatically promoting media playlists when needed).
  * Tracks all attached subtitle paths in `TaskRecord.metaData` so `deleteDownload()` cleans them up across app restarts.
  * Adds optional pluggable `HlsSubtitleMuxer` hook for container embedding (MP4/MKV).
  * Adds `failOnSubtitleError` (defaults to `false`) and `HlsSubtitleFailure` reporting so flaky subtitle servers don't abort video downloads.
* Legacy `download(..., subsUrl: ...)` now downloads and attaches `subsUrl` instead of ignoring it.
* Updated `HlsVariantSelection` to re-export `background_downloader`'s enum (`highestBandwidth`, `lowestBandwidth`, `closestBandwidth` with `targetBandwidth`). **Breaking:** `HlsVariantSelection.first` was removed in favor of `background_downloader`'s standard enum.
* Updated `HlsDownloadResult` with `playlistFilePath`, `outputMode`, `subtitles`, `subtitleFailures`, and `attachedToContainer` (making `batch` nullable).
* Updated example app with `localPlaylist`/`stitchSegments` toggle, pause/resume/cancel/delete controls, and subtitle status display.

## 0.2.0

* Implemented `HlsDownloader` session management with pause, resume, cancel, and delete functionalities.

## 0.1.0

* Production hardening release.
* Added typed API models:
  * `HlsDownloadOptions`
  * `HlsDownloadResult`
  * `HlsDownloadException`
* Added manifest resolution for both master and media playlists.
* Added variant selection strategies (highest/lowest/first).
* Added fallback parser for non-standard playlist formatting.
* Added optional AES-128 segment decryption flow.
* Replaced `print`-style logging with callback-based minimal logging.
* Added stronger validation for URL, filename, headers, and options.
* Improved cross-platform path handling.
* Added cleanup controls for temporary segment files.
* Added detailed README with usage and API guidance.

## 0.0.1

* TODO: Describe initial release.
