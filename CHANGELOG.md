## 0.3.1

* Added `HlsProgressEstimator` so `HlsOverallTaskUpdate` reliably reports `totalExpectedFileSize`, `downloadedBytes`, `networkSpeed` (MB/s), and `timeRemaining` throughout `HlsDownloadPhase.downloading` across Android, iOS, macOS, Windows, and Linux (combining manifest bitrate × duration, live disk bytes from each platform's exact `LogicalTask` working directory using Android SHA-256, iOS regex sanitization, and desktop FNV-1a, normalized asset progress weights, EMA speed smoothing with stall decay, and fallback to native `TaskProgressUpdate` telemetry).
* Resolved the `LogicalTask` app-support root via `Task.baseDirectoryPath(BaseDirectory.applicationSupport)` (falling back to `getApplicationSupportDirectory()`) so live disk scanning matches `background_downloader` across platforms.
* Avoided projecting `totalExpectedFileSize == downloadedBytes` early before asset progress reaches 10%, preventing misleading totals during the start of a download.
* Stopped seeding `HlsProgressEstimator` from peak `#EXT-X-STREAM-INF:BANDWIDTH` (using `AVERAGE-BANDWIDTH` only), and replaced any unmeasured initial estimate immediately on the first real disk-based projection instead of blending it with the inflated seed.
* Fixed `downloadToFile` hanging forever when paused (`TaskStatus.paused` is non-final in `background_downloader`, so `transfer.result` never resolved), which previously leaked caller concurrency slots and blocked queued downloads.
* Added `HlsDownloadOptions.fallbackToLocalPlaylist` (defaults to `false`) so callers requesting `HlsOutputMode.stitchSegments` can automatically fall back to `HlsOutputMode.localPlaylist` inside a per-download subdirectory when a stream has separate demuxed audio renditions and no `subtitleMuxer` is supplied.
* Measured the full output directory size for `localPlaylist` completion events instead of only the `.m3u8` playlist file length.
* Added a 1-second telemetry refresh timer during active downloads so speed, size, and ETA continue updating even when `background_downloader` throttles `TaskProgressUpdate` events.
* Preserved `totalSegments`, `completedSegments`, `totalExpectedFileSize`, and `downloadedBytes` across `downloadingSubtitles`, `combining`, `attachingSubtitles`, `paused`, and `failed` phases.
* Fixed external HLS subtitle playlist downloads to fall back cleanly to `hls_downloads/<downloadId>/ext_sub_<index>` when `outputDirectoryPath` is outside standard `BaseDirectory` roots, and emit completion progress for playlist-based external subtitles too.
* Cleaned up duplicate temporary HLS directory contents after copying to a custom `outputDirectoryPath` in `HlsOutputMode.localPlaylist` mode.
* Fixed RFC 8216 `DEFAULT=YES` conflicts when attaching external subtitles to a playlist that already has a default subtitle rendition in the same `GROUP-ID`.
* Hardened `SubtitleHelper.srtToVtt` to zero-pad single-digit hours and strip SSA/SRT override tags (e.g. `{\an8}`).
* Hardened `SubtitleHelper.extractInternalSubtitles` and external subtitle playlist merging to decode non-UTF-8 bytes safely (`allowMalformed: true`), preserve original remote `sourceUrl`s for internal renditions, reject empty/HTML error-page bodies via `validateSubtitleContent`, and adjust cue timestamps when `X-TIMESTAMP-MAP` resets across WebVTT segments.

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
