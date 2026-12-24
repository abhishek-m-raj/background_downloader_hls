import 'dart:async';

import 'package:background_downloader_hls/background_downloader_hls.dart';
import 'package:flutter/material.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Register background_downloader's built-in HLS LogicalTaskHandler early
  // so headless background wake-ups work after app suspension/termination.
  await FileDownloader().start(autoCleanDatabase: true);
  await registerHlsLogicalTaskHandler();
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'HLS Downloader Example',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.deepPurple),
      ),
      home: const MyHomePage(title: 'HLS Downloader Example'),
    );
  }
}

class MyHomePage extends StatefulWidget {
  const MyHomePage({super.key, required this.title});

  final String title;

  @override
  State<MyHomePage> createState() => _MyHomePageState();
}

class _MyHomePageState extends State<MyHomePage> {
  static const _exampleDownloadId = 'example-hls-download';
  final HlsDownloader _downloader = HlsDownloader(
    logCallback: (level, message, [error, stackTrace]) {
      debugPrint('[${level.name}] $message');
    },
  );

  var _status = 'Idle';
  var _isDownloading = false;
  var _isPaused = false;
  var _overallProgress = 0.0;
  var _outputMode = HlsOutputMode.localPlaylist;
  var _subtitleSummary = 'No subtitles downloaded yet';
  StreamSubscription<HlsOverallTaskUpdate>? _overallSubscription;

  static const _sampleM3u8 =
      'https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8';

  Future<void> _startDownload() async {
    setState(() {
      _isDownloading = true;
      _isPaused = false;
      _status = 'Inspecting playlist...';
      _overallProgress = 0;
      _subtitleSummary = 'Downloading...';
    });

    await _overallSubscription?.cancel();
    _overallSubscription = _downloader.listen(_exampleDownloadId).listen(
      (update) {
        if (!mounted) {
          return;
        }
        final holdSuffix = update.holdReason == null
            ? ''
            : ' [${update.holdReason!.name}]';
        setState(() {
          _overallProgress = update.progress;
          _isPaused = update.phase == HlsDownloadPhase.paused;
          _status =
              '${update.phase.name.toUpperCase()} '
              '(${(update.progress * 100).toStringAsFixed(1)}%)'
              '$holdSuffix'
              '${update.message == null ? '' : ' - ${update.message}'}';
        });
      },
    );

    try {
      final result = await _downloader.downloadToFile(
        _sampleM3u8,
        'sample_video',
        options: HlsDownloadOptions(
          downloadId: _exampleDownloadId,
          outputMode: _outputMode,
          variantSelection: HlsVariantSelection.highestBandwidth,
          outputFileExtension: 'mp4',
          maxConcurrentSegments: 4,
          stallTimeout: const Duration(seconds: 60),
          transferHints: const [TransferHint.unreliableNetwork],
          subtitlePolicy: HlsSubtitlePolicy.alwaysDownloadBoth,
          subtitleSelection: HlsSubtitleSelection.all,
          attachSubtitlesToPlaylist: true,
          // Optionally supply external .vtt, .srt, or .m3u8 subtitle URLs:
          // externalSubtitles: const [
          //   HlsExternalSubtitle(
          //     url: 'https://example.com/subs/en.srt',
          //     language: 'en',
          //     name: 'English (External)',
          //     isDefault: true,
          //   ),
          // ],
          // Optionally supply a muxer hook (e.g., FFmpeg) to embed subtitles
          // into a single MP4/MKV container:
          // subtitleMuxer: (request) async => null,
          logLevel: HlsLogLevel.info,
        ),
      );

      if (!mounted) return;
      setState(() {
        _status =
            'Saved to: ${result.outputFilePath ?? 'none'}\n'
            'Task: ${result.finalTaskId ?? 'none'}';
        _subtitleSummary = result.subtitles.isEmpty
            ? '0 subtitles (${result.subtitleFailures.length} failed)'
            : result.subtitles
                  .map((s) => '${s.name} [${s.source.name}, ${s.format.name}]')
                  .join(', ');
      });
    } on HlsDownloadException catch (error) {
      if (!mounted) return;
      setState(() {
        _status = 'Error (${error.code}): ${error.message}';
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _status = 'Unexpected error: $error';
      });
    } finally {
      if (mounted) {
        setState(() {
          _isDownloading = false;
        });
      }
    }
  }

  Future<void> _togglePause() async {
    try {
      if (_isPaused) {
        setState(() {
          _isDownloading = true;
          _isPaused = false;
        });
        await _downloader.resumeDownload(_exampleDownloadId);
      } else {
        await _downloader.pauseDownload(_exampleDownloadId);
      }
    } on HlsDownloadException catch (error) {
      if (!mounted) return;
      setState(() {
        _status = 'Pause/Resume (${error.code}): ${error.message}';
      });
    }
  }

  Future<void> _cancelDownload() async {
    await _downloader.cancelDownload(_exampleDownloadId);
    if (!mounted) return;
    setState(() {
      _isDownloading = false;
      _isPaused = false;
      _status = 'Canceled';
    });
  }

  Future<void> _deleteDownload() async {
    await _downloader.deleteDownload(_exampleDownloadId);
    if (!mounted) return;
    setState(() {
      _isDownloading = false;
      _isPaused = false;
      _overallProgress = 0;
      _status = 'Deleted';
      _subtitleSummary = 'No subtitles downloaded yet';
    });
  }

  @override
  void dispose() {
    _overallSubscription?.cancel();
    _downloader.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Theme.of(context).colorScheme.inversePrimary,
        title: Text(widget.title),
      ),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            SegmentedButton<HlsOutputMode>(
              segments: const [
                ButtonSegment(
                  value: HlsOutputMode.localPlaylist,
                  label: Text('Local .m3u8'),
                  icon: Icon(Icons.playlist_play),
                ),
                ButtonSegment(
                  value: HlsOutputMode.stitchSegments,
                  label: Text('Stitch .mp4'),
                  icon: Icon(Icons.movie),
                ),
              ],
              selected: {_outputMode},
              onSelectionChanged: _isDownloading
                  ? null
                  : (selected) => setState(() => _outputMode = selected.first),
            ),
            const SizedBox(height: 20),
            Text(
              _status,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Text(
              'Subtitles: $_subtitleSummary',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 16),
            LinearProgressIndicator(value: _overallProgress),
            const SizedBox(height: 20),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              alignment: WrapAlignment.center,
              children: [
                ElevatedButton.icon(
                  onPressed: _isDownloading ? null : _startDownload,
                  icon: const Icon(Icons.download),
                  label: Text(
                    _isDownloading ? 'Downloading...' : 'Download Sample',
                  ),
                ),
                OutlinedButton.icon(
                  onPressed: (_isDownloading || _isPaused) ? _togglePause : null,
                  icon: Icon(_isPaused ? Icons.play_arrow : Icons.pause),
                  label: Text(_isPaused ? 'Resume' : 'Pause'),
                ),
                OutlinedButton.icon(
                  onPressed: _isDownloading ? _cancelDownload : null,
                  icon: const Icon(Icons.cancel),
                  label: const Text('Cancel'),
                ),
                OutlinedButton.icon(
                  onPressed: _deleteDownload,
                  icon: const Icon(Icons.delete_outline),
                  label: const Text('Delete'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
