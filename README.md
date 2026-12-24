# background_downloader_hls

A Flutter package to download HLS (`.m3u8`) streams with internal & external subtitles attached to the video. Built on top of [`background_downloader`](https://pub.dev/packages/background_downloader) (`^9.8.1`) and its native `HlsDownloadTask`, `Transfer` API, `RetryConfig`, and SQLite storage.

## Features
* **Native HLS Engine (`background_downloader` 9.8+):** Uses `HlsDownloadTask` + `registerHlsLogicalTaskHandler()` under the hood for OS-managed background execution, pause/resume/cancel, weighted progress, and SQLite persistence.
* **Resilient by Default:** Uses `RetryConfig.unreliableNetwork`, `TransferHint`, `stallTimeout` watchdog, exponential backoff with jitter on playlist/subtitle/key requests, atomic `.part` -> rename writes, and automatic database cleanup.
* **Dual Output Modes:**
  * `HlsOutputMode.localPlaylist`: Saves a rewritten local `.m3u8` master/media playlist alongside local segments, keys, init maps, demuxed audio, and attached subtitles (including `CLOSED-CAPTIONS` preservation).
  * `HlsOutputMode.stitchSegments`: Combines segments into a single file (uses native stitching when unencrypted/single-track, or decrypts AES-128 streams using local keys downloaded by `HlsDownloadTask`).
* **Full Internal & External Subtitle Support:**
  * Downloads **both** internal HLS `#EXT-X-MEDIA:TYPE=SUBTITLES` renditions and caller-supplied external subtitles (`.vtt`, `.srt`, `.m3u8`, `.ass`, `.ssa`, `.ttml`) by default (`HlsSubtitlePolicy.alwaysDownloadBoth`).
  * Converts `.srt` files to WebVTT (`.vtt`) and merges multi-segment WebVTT subtitle playlists into standalone `.vtt` sidecars.
  * **Attaches subtitles to the video** via:
    1. Rewritten local master `.m3u8` playlist (`#EXT-X-MEDIA:TYPE=SUBTITLES,...`, automatically promoting media playlists to master playlists when external subtitles are attached).
    2. Tracked sidecar files recorded in `TaskRecord.metaData` (so `deleteDownload()` cleans them up across restarts).
    3. Optional pluggable `HlsSubtitleMuxer` callback to embed subtitles directly into `.mp4`/`.mkv` containers (e.g., via FFmpeg).
* **Zero Extra HLS Parser Dependency:** Uses `background_downloader`'s RFC 8216 `M3u8Parser` with a lenient fallback parser for non-standard playlists.

## Requirements

* Dart SDK `>=3.13.0 <4.0.0`
* Flutter `>=3.47.0`
* `background_downloader: ^9.8.1`

## Installation

Add it to your `pubspec.yaml`:

```yaml
dependencies:
  background_downloader_hls: ^0.3.0
```

## App Startup Setup

For reliable background execution (including headless wake-ups after app termination on Android and iOS), initialize `background_downloader` and register the HLS handler in `main()`:

```dart
import 'package:background_downloader_hls/background_downloader_hls.dart';
import 'package:flutter/widgets.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await FileDownloader().start(autoCleanDatabase: true);
  await registerHlsLogicalTaskHandler();
  runApp(const MyApp());
}
```

*(Note: `HlsDownloader.downloadToFile` also calls `ensureInitialized()` automatically if you forget, though calling it in `main()` is required for killed-app background wake-ups.)*

## Quick Start

```dart
import 'package:background_downloader_hls/background_downloader_hls.dart';

final downloader = HlsDownloader();

final result = await downloader.downloadToFile(
  'https://example.com/master.m3u8',
  'my_video',
  options: HlsDownloadOptions(
    outputMode: HlsOutputMode.localPlaylist, // or HlsOutputMode.stitchSegments
    variantSelection: HlsVariantSelection.highestBandwidth,
    preferredAudioLanguage: 'en',
    maxConcurrentSegments: 4,
    stallTimeout: const Duration(seconds: 60),
    transferHints: const [TransferHint.unreliableNetwork],
    // Downloads both internal HLS subtitles and external subtitles by default:
    subtitlePolicy: HlsSubtitlePolicy.alwaysDownloadBoth,
    subtitleSelection: HlsSubtitleSelection.all,
    attachSubtitlesToPlaylist: true,
    externalSubtitles: const [
      HlsExternalSubtitle(
        url: 'https://example.com/subs/en.srt',
        language: 'en',
        name: 'English (External)',
        isDefault: true,
      ),
    ],
    // Optional: embed downloaded subtitles into a single MP4/MKV container.
    // subtitleMuxer: (request) async {
    //   // Run FFmpeg or your native muxer using request.videoFilePath & request.subtitles.
    //   return HlsMuxResult(outputFilePath: request.outputFilePath);
    // },
  ),
);

if (result.isSuccess) {
  print('Saved to: ${result.outputFilePath}');
  print('Local playlist: ${result.playlistFilePath}');
  print('Attached subtitles: ${result.subtitles.length}');
}
```

You can also use `background_downloader`'s native `HlsDownloadTask` directly since this package re-exports `package:background_downloader/hls.dart`.

## Subtitle Policies (`HlsSubtitlePolicy`)

* `alwaysDownloadBoth` *(default)*: Downloads internal HLS subtitle renditions and all provided external subtitles.
* `externalIfMissing`: Downloads internal renditions when present, and only downloads external subtitles whose language is missing internally.
* `internalOnly`: Downloads only internal HLS subtitle renditions.
* `externalOnly`: Downloads only external subtitles.
* `none`: Skips separate subtitle downloads.

By default `failOnSubtitleError` is `false`, so a flaky external subtitle host records an `HlsSubtitleFailure` in `result.subtitleFailures` without failing the video download.

## Logging

Logging is off by default. Pass a callback when initializing `HlsDownloader` or via `HlsDownloadOptions`:

```dart
final downloader = HlsDownloader(
  logCallback: (level, message, [error, stackTrace]) {
    // Pipe to your logger
  },
);
```

## Error Handling

`HlsDownloadException` provides predictable error codes:

* `invalid_url` / `invalid_file_name` / `invalid_options`
* `playlist_parse_failed` / `empty_playlist` / `live_playlist_not_supported`
* `segment_download_failed` / `segment_missing`
* `encryption_key_fetch_failed` / `combine_failed`
* `subtitle_download_failed` / `subtitle_attach_failed`
* `download_not_found` / `download_already_running` / `download_paused` / `download_canceled`
* `unexpected`

## Notes & Limitations

* **Container Muxing:** Attaching subtitles inside the local `.m3u8` master playlist and tracking sidecars is pure Dart. Embedding subtitles directly into `.mp4`/`.mkv` requires supplying an `HlsSubtitleMuxer` callback (e.g., FFmpeg).
* **Demuxed Audio Stitching:** Streams with separate `#EXT-X-MEDIA:TYPE=AUDIO` renditions cannot be byte-appended into a single file without muxing. Use `HlsOutputMode.localPlaylist` or provide a `subtitleMuxer`.
* **DRM:** FairPlay/Widevine DRM decryption is outside the scope of this package. Standard AES-128 (`#EXT-X-KEY:METHOD=AES-128`) is supported.
