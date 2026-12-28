import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/hls.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'helper.dart';
import 'progress_estimator.dart';
import 'subtitle_helper.dart';
import 'types.dart';

export 'package:background_downloader/background_downloader.dart';
export 'package:background_downloader/hls.dart';
export 'progress_estimator.dart';
export 'subtitle_helper.dart';
export 'types.dart';

enum _SessionControl { none, pause, cancel, delete }

class _HlsDownloadSession {
  _HlsDownloadSession({
    required this.downloadId,
    required this.manifestUrl,
    required this.fileName,
    required this.options,
  });

  final String downloadId;
  final String manifestUrl;
  final String fileName;
  final HlsDownloadOptions options;

  HlsDownloadPhase phase = HlsDownloadPhase.preparing;
  _SessionControl control = _SessionControl.none;

  Transfer? videoTransfer;
  List<Transfer> subtitleTransfers = const [];
  String? segmentDirectoryPath;
  String? outputFilePath;
  String? playlistFilePath;
  String? finalTaskId;
  List<HlsDownloadedSubtitle> subtitles = const [];

  bool get isActive =>
      phase == HlsDownloadPhase.preparing ||
      phase == HlsDownloadPhase.downloading ||
      phase == HlsDownloadPhase.downloadingSubtitles ||
      phase == HlsDownloadPhase.combining ||
      phase == HlsDownloadPhase.attachingSubtitles;
}

/// Resilient HLS (`.m3u8`) downloader built on top of `background_downloader`
/// 9.8+ native [HlsDownloadTask], [Transfer] API, [RetryConfig], and SQLite
/// task storage, with full internal + external subtitle downloading and
/// attachment support.
@pragma('vm:entry-point')
class HlsDownloader {
  HlsDownloader({
    FileDownloader? fileDownloader,
    DownloaderHelper? helper,
    this.logCallback,
  }) : _fileDownloader = fileDownloader ?? FileDownloader(),
       _helper = helper ?? DownloaderHelper();

  final FileDownloader _fileDownloader;
  final DownloaderHelper _helper;
  final HlsLogCallback? logCallback;

  final Map<String, StreamController<HlsOverallTaskUpdate>>
  _overallUpdateControllers = {};
  final Map<String, HlsOverallTaskUpdate> _latestOverallUpdates = {};
  final Map<String, _HlsDownloadSession> _sessions = {};

  bool _initialized = false;
  bool _registeredPluginMode = false;

  /// Ensures `background_downloader`'s SQLite tracking/auto-clean and the
  /// built-in HLS [LogicalTaskHandler] are initialized.
  ///
  /// Safe to call multiple times; also called automatically by
  /// [downloadToFile]. Call this during app startup if you rely on headless
  /// background wake-ups after app termination on Android or iOS.
  Future<void> ensureInitialized({bool registerPlugins = false}) async {
    if (_initialized && (_registeredPluginMode || !registerPlugins)) {
      return;
    }
    await _fileDownloader.start(autoCleanDatabase: true);
    await _fileDownloader.registerLogicalTaskHandler(
      protocol: hlsProtocol,
      factory: hlsLogicalTaskHandlerFactory,
      registerPlugins: registerPlugins,
    );
    _initialized = true;
    _registeredPluginMode = _registeredPluginMode || registerPlugins;
  }

  /// Releases stream controllers and internal HTTP resources.
  void dispose() {
    for (final controller in _overallUpdateControllers.values) {
      if (!controller.isClosed) {
        unawaited(controller.close());
      }
    }
    _overallUpdateControllers.clear();
    _latestOverallUpdates.clear();
    _sessions.clear();
    _helper.dispose();
  }

  /// Subscribes to aggregated progress and phase updates for [downloadId].
  Stream<HlsOverallTaskUpdate> listen(String downloadId) {
    final trimmedDownloadId = downloadId.trim();
    if (trimmedDownloadId.isEmpty) {
      throw const HlsDownloadException(
        code: HlsErrorCode.invalidOptions,
        message: 'downloadId cannot be blank for listen',
      );
    }
    return _overallControllerFor(trimmedDownloadId).stream;
  }

  HlsOverallTaskUpdate? latestOverallUpdate(String downloadId) {
    final trimmedDownloadId = downloadId.trim();
    if (trimmedDownloadId.isEmpty) {
      return null;
    }
    return _latestOverallUpdates[trimmedDownloadId];
  }

  HlsDownloadPhase? phaseFor(String downloadId) =>
      _sessions[downloadId.trim()]?.phase;

  bool isPaused(String downloadId) =>
      phaseFor(downloadId) == HlsDownloadPhase.paused;

  /// Pauses an active download via its underlying native [Transfer].
  Future<void> pauseDownload(String downloadId) async {
    final normalizedId = downloadId.trim();
    if (normalizedId.isEmpty) {
      throw const HlsDownloadException(
        code: HlsErrorCode.invalidOptions,
        message: 'downloadId cannot be blank',
      );
    }

    final session = _sessions[normalizedId];
    if (session == null) {
      throw const HlsDownloadException(
        code: HlsErrorCode.downloadNotFound,
        message: 'No download found for this downloadId',
      );
    }

    if (!session.isActive) {
      if (session.phase == HlsDownloadPhase.paused) {
        return;
      }
      throw HlsDownloadException(
        code: HlsErrorCode.invalidOptions,
        message: 'Cannot pause download in ${session.phase.name} state',
      );
    }

    session.control = _SessionControl.pause;
    final paused = await session.videoTransfer?.pause() ?? false;
    if (!paused) {
      await _cancelTasksForDownloadId(normalizedId, session);
    }
  }

  /// Resumes a paused or failed download.
  Future<HlsDownloadResult> resumeDownload(String downloadId) async {
    final normalizedId = downloadId.trim();
    if (normalizedId.isEmpty) {
      throw const HlsDownloadException(
        code: HlsErrorCode.invalidOptions,
        message: 'downloadId cannot be blank',
      );
    }

    final session = _sessions[normalizedId];
    if (session == null) {
      throw const HlsDownloadException(
        code: HlsErrorCode.downloadNotFound,
        message: 'No paused download found for this downloadId',
      );
    }

    if (session.isActive) {
      throw const HlsDownloadException(
        code: HlsErrorCode.downloadAlreadyRunning,
        message: 'This download is already running',
      );
    }

    if (session.phase != HlsDownloadPhase.paused &&
        session.phase != HlsDownloadPhase.failed) {
      throw HlsDownloadException(
        code: HlsErrorCode.invalidOptions,
        message: 'Cannot resume download in ${session.phase.name} state',
      );
    }

    return downloadToFile(
      session.manifestUrl,
      session.fileName,
      options: session.options.copyWith(downloadId: normalizedId),
    );
  }

  /// Cancels an active download and all attached subtitle transfers.
  Future<void> cancelDownload(String downloadId) async {
    final normalizedId = downloadId.trim();
    if (normalizedId.isEmpty) {
      throw const HlsDownloadException(
        code: HlsErrorCode.invalidOptions,
        message: 'downloadId cannot be blank',
      );
    }

    final session = _sessions[normalizedId];
    if (session != null) {
      session.control = _SessionControl.cancel;
    }

    await _cancelTasksForDownloadId(normalizedId, session);

    if (session == null || !session.isActive) {
      final lastKnown = _latestOverallUpdates[normalizedId];
      if (session != null) {
        session.phase = HlsDownloadPhase.canceled;
      }
      _emitOverallUpdate(
        HlsOverallTaskUpdate(
          downloadId: normalizedId,
          phase: HlsDownloadPhase.canceled,
          totalSegments: lastKnown?.totalSegments ?? 0,
          completedSegments: lastKnown?.completedSegments ?? 0,
          failedSegments: lastKnown?.failedSegments ?? 0,
          progress: lastKnown?.progress ?? 0.0,
          totalSubtitles: lastKnown?.totalSubtitles ?? 0,
          completedSubtitles: lastKnown?.completedSubtitles ?? 0,
          message: 'Canceled',
        ),
      );
      _sessions.remove(normalizedId);
      await _closeOverallController(normalizedId, keepLatestUpdate: false);
    }
  }

  /// Cancels any active transfer and deletes the video, playlist, segment
  /// directory, attached subtitles, and persisted SQLite records for
  /// [downloadId].
  Future<void> deleteDownload(String downloadId) async {
    final normalizedId = downloadId.trim();
    if (normalizedId.isEmpty) {
      throw const HlsDownloadException(
        code: HlsErrorCode.invalidOptions,
        message: 'downloadId cannot be blank',
      );
    }

    final session = _sessions[normalizedId];
    if (session != null) {
      session.control = _SessionControl.delete;
    }

    await _cancelTasksForDownloadId(normalizedId, session);
    await _deleteStoredArtifactsForDownload(normalizedId, session);
    await _deleteTaskRecordsByGroup(normalizedId);

    _sessions.remove(normalizedId);
    final lastKnown = _latestOverallUpdates[normalizedId];
    _emitOverallUpdate(
      HlsOverallTaskUpdate(
        downloadId: normalizedId,
        phase: HlsDownloadPhase.canceled,
        totalSegments: lastKnown?.totalSegments ?? 0,
        completedSegments: lastKnown?.completedSegments ?? 0,
        failedSegments: lastKnown?.failedSegments ?? 0,
        progress: lastKnown?.progress ?? 0.0,
        totalSubtitles: lastKnown?.totalSubtitles ?? 0,
        completedSubtitles: lastKnown?.completedSubtitles ?? 0,
        message: 'Deleted',
      ),
    );

    await _closeOverallController(normalizedId, keepLatestUpdate: false);
  }

  /// Legacy convenience wrapper kept for backwards compatibility.
  ///
  /// Now downloads and attaches [subsUrl] when provided instead of ignoring it.
  @Deprecated('Use downloadToFile for typed result and stronger validation.')
  Future<bool> download(
    String streamLink,
    String fileName, {
    int retryAttempts = 3,
    int parallelBatches = 5,
    Map<String, String> customHeaders = const {},
    String? subsUrl,
  }) async {
    if (parallelBatches < 1) {
      throw const HlsDownloadException(
        code: HlsErrorCode.invalidOptions,
        message: 'parallelBatches must be >= 1',
      );
    }

    final externalSubtitles = subsUrl != null && subsUrl.trim().isNotEmpty
        ? [HlsExternalSubtitle(url: subsUrl.trim())]
        : const <HlsExternalSubtitle>[];

    final result = await downloadToFile(
      streamLink,
      fileName,
      options: HlsDownloadOptions(
        retryAttempts: retryAttempts,
        maxConcurrentSegments: parallelBatches.clamp(1, 16),
        customHeaders: customHeaders,
        externalSubtitles: externalSubtitles,
      ),
    );
    return result.isSuccess;
  }

  /// Downloads an HLS (`.m3u8`) stream using `background_downloader` 9.8+
  /// [HlsDownloadTask] and the [Transfer] API, along with internal and external
  /// subtitles attached to the video.
  Future<HlsDownloadResult> downloadToFile(
    String manifestUrl,
    String fileName, {
    HlsDownloadOptions options = const HlsDownloadOptions(),
  }) async {
    _helper.validateDownloadRequest(
      manifestUrl: manifestUrl,
      fileName: fileName,
      options: options,
    );

    final customDownloadId = options.downloadId?.trim();
    if (customDownloadId != null && customDownloadId.isEmpty) {
      throw const HlsDownloadException(
        code: HlsErrorCode.invalidOptions,
        message: 'downloadId cannot be blank',
      );
    }

    final downloadId = customDownloadId ?? _helper.generateId();
    final activeSession = _sessions[downloadId];
    if (activeSession != null && activeSession.isActive) {
      throw const HlsDownloadException(
        code: HlsErrorCode.downloadAlreadyRunning,
        message: 'This download is already running',
      );
    }

    final session = _HlsDownloadSession(
      downloadId: downloadId,
      manifestUrl: manifestUrl,
      fileName: fileName,
      options: options,
    );
    _sessions[downloadId] = session;

    String? hlsWorkDirectoryPath;
    try {
      await ensureInitialized(
        registerPlugins: options.registerPluginsInBackground,
      );

      session.phase = HlsDownloadPhase.preparing;
      _emitOverallUpdate(
        HlsOverallTaskUpdate(
          downloadId: downloadId,
          phase: HlsDownloadPhase.preparing,
          totalSegments: 0,
          completedSegments: 0,
          failedSegments: 0,
          progress: 0.0,
          message: 'Inspecting playlist',
        ),
      );

      final resolvedSubtitleSelection = options.effectiveSubtitleSelection;
      final manifest = await _helper.resolveManifest(
        manifestUrl: manifestUrl,
        customHeaders: options.customHeaders,
        variantSelection: options.variantSelection,
        targetBandwidth: options.targetBandwidth,
        preferredAudioLanguage: options.preferredAudioLanguage,
        subtitleSelection: resolvedSubtitleSelection,
        subtitleLanguages: options.subtitleLanguages,
        maxRetries: options.retryAttempts,
      );

      if (!manifest.isVod && !options.allowLivePlaylist) {
        throw const HlsDownloadException(
          code: HlsErrorCode.livePlaylistNotSupported,
          message:
              'Live HLS playlists without #EXT-X-ENDLIST are not supported '
              '(set allowLivePlaylist: true to override)',
        );
      }

      if (manifest.segments.isEmpty) {
        throw const HlsDownloadException(
          code: HlsErrorCode.emptyPlaylist,
          message: 'No segments found in resolved playlist',
        );
      }

      final appDocDir = await getApplicationDocumentsDirectory();
      final baseOutputRootPath =
          options.outputDirectoryPath?.trim().isNotEmpty == true
          ? options.outputDirectoryPath!.trim()
          : appDocDir.path;

      final sanitizedBaseName = _helper.sanitizeFileName(fileName);
      final baseStem = p.extension(sanitizedBaseName).isEmpty
          ? sanitizedBaseName
          : p.basenameWithoutExtension(sanitizedBaseName);

      var requestedOutputMode = options.effectiveOutputMode;
      final autoFallbackToLocalPlaylist =
          requestedOutputMode == HlsOutputMode.stitchSegments &&
          manifest.hasSeparateAudio &&
          options.subtitleMuxer == null &&
          options.fallbackToLocalPlaylist;
      if (autoFallbackToLocalPlaylist) {
        requestedOutputMode = HlsOutputMode.localPlaylist;
        _log(
          options: options,
          level: HlsLogLevel.info,
          message:
              'HLS stream has separate demuxed audio renditions; falling back '
              'to HlsOutputMode.localPlaylist',
        );
      }

      final outputRootPath = autoFallbackToLocalPlaylist
          ? p.join(baseOutputRootPath, baseStem)
          : baseOutputRootPath;
      await Directory(outputRootPath).create(recursive: true);

      // Isolated directory for HlsDownloadTask artifacts (segments, child
      // playlists, encryption keys, init maps).
      final relativeHlsDir = p.join('hls_downloads', downloadId);
      hlsWorkDirectoryPath = p.join(appDocDir.path, relativeHlsDir);
      session.segmentDirectoryPath = hlsWorkDirectoryPath;
      await Directory(hlsWorkDirectoryPath).create(recursive: true);

      // Determine whether we can use native stitchSegments directly or need
      // localPlaylist first (for AES-128 decryption, internal subtitle
      // extraction, or muxing demuxed audio).
      final wantsInternalSubs =
          resolvedSubtitleSelection != HlsSubtitleSelection.none &&
          manifest.subtitleRenditions.isNotEmpty;
      final canUseNativeStitch =
          requestedOutputMode == HlsOutputMode.stitchSegments &&
          !manifest.isEncrypted &&
          !manifest.hasSeparateAudio &&
          !wantsInternalSubs &&
          options.subtitleMuxer == null;

      if (requestedOutputMode == HlsOutputMode.stitchSegments &&
          manifest.hasSeparateAudio &&
          options.subtitleMuxer == null) {
        throw const HlsDownloadException(
          code: HlsErrorCode.combineFailed,
          message:
              'HLS stream has separate demuxed audio renditions which cannot be '
              'stitched without muxing; use HlsOutputMode.localPlaylist or '
              'provide HlsDownloadOptions.subtitleMuxer',
        );
      }

      final nativeOutputMode = canUseNativeStitch
          ? HlsOutputMode.stitchSegments
          : HlsOutputMode.localPlaylist;

      final combinedFileName = _helper.buildOutputFileName(
        fileName,
        options.outputFileExtension,
      );
      final nativeTaskFileName = canUseNativeStitch
          ? combinedFileName
          : '$baseStem.m3u8';

      final nativeTaskId = 'hls-task-$downloadId';
      final hlsTask = HlsDownloadTask.create(
        taskId: nativeTaskId,
        url: manifestUrl,
        filename: nativeTaskFileName,
        directory: relativeHlsDir,
        baseDirectory: BaseDirectory.applicationDocuments,
        group: downloadId,
        headers: options.customHeaders,
        updates: Updates.statusAndProgress,
        requiresWiFi: options.requiresWiFi,
        retries: options.retryAttempts,
        subTaskRetries: options.retryAttempts,
        allowPause: true,
        priority: _effectivePriority(options),
        stallTimeout: options.stallTimeout,
        notificationConfig: options.notificationConfig,
        options: _buildTaskOptions(options),
        variantSelection: options.variantSelection,
        targetBandwidth: options.targetBandwidth,
        preferredAudioLanguage: options.preferredAudioLanguage,
        subtitleSelection: canUseNativeStitch
            ? HlsSubtitleSelection.none
            : resolvedSubtitleSelection,
        subtitleLanguages: options.subtitleLanguages,
        maxConcurrentSegments: options.maxConcurrentSegments,
        outputMode: nativeOutputMode,
        allowLivePlaylist: options.allowLivePlaylist,
        displayName: fileName,
        metaData: jsonEncode({
          'type': 'hls_native_task',
          'downloadId': downloadId,
          'manifestUrl': manifestUrl,
          'outputMode': requestedOutputMode.name,
        }),
      );

      final progressEstimator = HlsProgressEstimator(
        totalSegments: manifest.segments.length,
        totalDurationSeconds: manifest.totalDurationSeconds,
        // Use AVERAGE-BANDWIDTH only; peak BANDWIDTH on HLS CDNs is often
        // 2x-10x higher than actual stream size and causes huge initial
        // total MB/GB overestimates.
        estimatedBitrateBps: manifest.selectedVariant?.averageBandwidth,
        assetProgressStart: manifest.isMasterPlaylist ? 0.06 : 0.03,
        assetProgressSpan: 0.90,
      );

      String? logicalWorkDirPath;
      try {
        final appSupportPath = await Task.baseDirectoryPath(
          BaseDirectory.applicationSupport,
        );
        logicalWorkDirPath = HlsProgressEstimator.logicalTaskWorkDirectoryPath(
          appSupportPath: appSupportPath,
          taskId: nativeTaskId,
        );
      } catch (_) {
        try {
          final appSupportDir = await getApplicationSupportDirectory();
          logicalWorkDirPath =
              HlsProgressEstimator.logicalTaskWorkDirectoryPath(
                appSupportPath: appSupportDir.path,
                taskId: nativeTaskId,
              );
        } catch (_) {
          // Optional telemetry enhancement; falls back cleanly to bitrate estimate.
        }
      }

      session.phase = HlsDownloadPhase.downloading;
      _emitOverallUpdate(
        HlsOverallTaskUpdate(
          downloadId: downloadId,
          phase: HlsDownloadPhase.downloading,
          totalSegments: manifest.segments.length,
          completedSegments: 0,
          failedSegments: 0,
          progress: 0.0,
          totalExpectedFileSize: progressEstimator.totalExpectedFileSize,
          downloadedBytes: 0,
          message: 'Downloading HLS stream',
        ),
      );

      final transfer = await _fileDownloader.transfers.start(hlsTask);
      session.videoTransfer = transfer;

      final finalStatusUpdate = await _awaitTransferWithUpdates(
        downloadId: downloadId,
        session: session,
        transfer: transfer,
        totalSegments: manifest.segments.length,
        progressEstimator: progressEstimator,
        logicalWorkDirPath: logicalWorkDirPath,
        options: options,
      );

      _checkControlState(session, downloadId, manifest.segments.length);

      if (finalStatusUpdate.status == TaskStatus.paused) {
        session.phase = HlsDownloadPhase.paused;
        final telemetry = progressEstimator.current;
        _emitOverallUpdate(
          HlsOverallTaskUpdate(
            downloadId: downloadId,
            phase: HlsDownloadPhase.paused,
            totalSegments: manifest.segments.length,
            completedSegments:
                ((transfer.progress ?? 0.0) * manifest.segments.length).floor(),
            failedSegments: 0,
            progress: (transfer.progress ?? 0.0).clamp(0.0, 1.0),
            totalExpectedFileSize: telemetry.totalExpectedFileSize,
            downloadedBytes: telemetry.downloadedBytes,
            message: 'Paused',
            latestTaskUpdate: finalStatusUpdate,
          ),
        );
        throw const HlsDownloadException(
          code: HlsErrorCode.downloadPaused,
          message: 'Download paused',
        );
      }

      if (finalStatusUpdate.status == TaskStatus.canceled) {
        throw const HlsDownloadException(
          code: HlsErrorCode.downloadCanceled,
          message: 'Download canceled',
        );
      }

      if (finalStatusUpdate.status != TaskStatus.complete) {
        final reason =
            finalStatusUpdate.exception?.description ??
            'HLS transfer ended with ${finalStatusUpdate.status.name}';
        throw HlsDownloadException(
          code: HlsErrorCode.segmentDownloadFailed,
          message: reason,
          cause: finalStatusUpdate.exception,
        );
      }

      final nativeOutputPath = await finalStatusUpdate.task.filePath();
      String? localPlaylistPath = canUseNativeStitch ? null : nativeOutputPath;
      String? primaryOutputPath = nativeOutputPath;

      // 1. Extract internal subtitles if we downloaded a local playlist.
      final downloadedSubtitles = <HlsDownloadedSubtitle>[];
      final subtitleFailures = <HlsSubtitleFailure>[];
      if (!canUseNativeStitch && localPlaylistPath != null) {
        final internalSubs = await SubtitleHelper.extractInternalSubtitles(
          masterPlaylistPath: localPlaylistPath,
          mergeSegmentsToVttFile: true,
          originalSubtitleRenditions: manifest.subtitleRenditions,
        );
        downloadedSubtitles.addAll(internalSubs);
      }

      // 2. Download external subtitles (always alongside internal by default).
      final internalLanguages = downloadedSubtitles.isNotEmpty
          ? downloadedSubtitles.map((s) => s.language)
          : manifest.subtitleRenditions.map((r) => r.language ?? 'und');
      final externalToDownload = SubtitleHelper.filterExternalSubtitles(
        externalSubtitles: options.externalSubtitles,
        policy: options.subtitlePolicy,
        internalLanguages: internalLanguages,
      );

      final externalPlaylistAttachments =
          <({HlsDownloadedSubtitle subtitle, String relativePlaylistUri})>[];
      final externalTargetDir =
          requestedOutputMode == HlsOutputMode.localPlaylist
          ? p.dirname(localPlaylistPath ?? nativeOutputPath)
          : outputRootPath;

      if (externalToDownload.isNotEmpty) {
        final telemetry = progressEstimator.current;
        session.phase = HlsDownloadPhase.downloadingSubtitles;
        _emitOverallUpdate(
          HlsOverallTaskUpdate(
            downloadId: downloadId,
            phase: HlsDownloadPhase.downloadingSubtitles,
            totalSegments: manifest.segments.length,
            completedSegments: manifest.segments.length,
            failedSegments: 0,
            progress: 0.92,
            totalExpectedFileSize: telemetry.totalExpectedFileSize,
            downloadedBytes:
                telemetry.downloadedBytes ?? telemetry.totalExpectedFileSize,
            totalSubtitles: externalToDownload.length,
            completedSubtitles: 0,
            message: 'Downloading external subtitles',
          ),
        );

        final extResult = await _downloadExternalSubtitles(
          downloadId: downloadId,
          session: session,
          baseStem: baseStem,
          targetDirPath: externalTargetDir,
          fallbackWorkDirPath: hlsWorkDirectoryPath,
          totalSegments: manifest.segments.length,
          totalExpectedFileSize: telemetry.totalExpectedFileSize,
          downloadedBytes:
              telemetry.downloadedBytes ?? telemetry.totalExpectedFileSize,
          externalSubtitles: externalToDownload,
          videoDurationSeconds: manifest.totalDurationSeconds,
          options: options,
          generateHlsPlaylists:
              requestedOutputMode == HlsOutputMode.localPlaylist &&
              options.attachSubtitlesToPlaylist,
        );

        downloadedSubtitles.addAll(extResult.subtitles);
        subtitleFailures.addAll(extResult.failures);
        externalPlaylistAttachments.addAll(extResult.playlistAttachments);
      }

      _checkControlState(session, downloadId, manifest.segments.length);

      // 3. Attach external subtitles into the rewritten local master .m3u8.
      if (requestedOutputMode == HlsOutputMode.localPlaylist &&
          localPlaylistPath != null &&
          options.attachSubtitlesToPlaylist &&
          externalPlaylistAttachments.isNotEmpty) {
        final telemetry = progressEstimator.current;
        session.phase = HlsDownloadPhase.attachingSubtitles;
        _emitOverallUpdate(
          HlsOverallTaskUpdate(
            downloadId: downloadId,
            phase: HlsDownloadPhase.attachingSubtitles,
            totalSegments: manifest.segments.length,
            completedSegments: manifest.segments.length,
            failedSegments: 0,
            progress: 0.96,
            totalExpectedFileSize: telemetry.totalExpectedFileSize,
            downloadedBytes:
                telemetry.downloadedBytes ?? telemetry.totalExpectedFileSize,
            totalSubtitles: downloadedSubtitles.length,
            completedSubtitles: downloadedSubtitles.length,
            message: 'Attaching subtitles to playlist',
          ),
        );
        localPlaylistPath =
            await SubtitleHelper.attachExternalSubtitlesToPlaylist(
              playlistPath: localPlaylistPath,
              externalEntries: externalPlaylistAttachments,
              bandwidth: manifest.selectedVariant?.bandwidth,
            );
        primaryOutputPath = localPlaylistPath;
      }

      // 4. Produce combined/decrypted video file in stitchSegments mode.
      if (requestedOutputMode == HlsOutputMode.stitchSegments) {
        final destinationVideoPath = p.join(outputRootPath, combinedFileName);
        if (canUseNativeStitch) {
          // Move or copy the natively stitched file into outputRootPath.
          if (p.normalize(nativeOutputPath) !=
              p.normalize(destinationVideoPath)) {
            await _moveFile(nativeOutputPath, destinationVideoPath);
          }
          primaryOutputPath = destinationVideoPath;
        } else if (!manifest.hasSeparateAudio) {
          final telemetry = progressEstimator.current;
          session.phase = HlsDownloadPhase.combining;
          _emitOverallUpdate(
            HlsOverallTaskUpdate(
              downloadId: downloadId,
              phase: HlsDownloadPhase.combining,
              totalSegments: manifest.segments.length,
              completedSegments: manifest.segments.length,
              failedSegments: 0,
              progress: 0.95,
              totalExpectedFileSize: telemetry.totalExpectedFileSize,
              downloadedBytes:
                  telemetry.downloadedBytes ?? telemetry.totalExpectedFileSize,
              totalSubtitles: downloadedSubtitles.length,
              completedSubtitles: downloadedSubtitles.length,
              message: manifest.isEncrypted
                  ? 'Decrypting and combining segments'
                  : 'Combining segments',
            ),
          );

          final videoMediaPlaylistPath = await _locateLocalVideoPlaylist(
            localPlaylistPath!,
          );
          final localSegments = await _helper.parseLocalMediaPlaylist(
            videoMediaPlaylistPath,
          );
          await _helper.combineSegmentsToFile(
            segments: localSegments,
            segmentDirectoryPath: hlsWorkDirectoryPath,
            outputFilePath: destinationVideoPath,
            customHeaders: options.customHeaders,
            maxRetries: options.retryAttempts,
          );
          primaryOutputPath = destinationVideoPath;

          // Copy internal subtitle sidecar files next to the combined video so
          // deleting the raw segment dir never breaks attached subtitles.
          for (var i = 0; i < downloadedSubtitles.length; i++) {
            final sub = downloadedSubtitles[i];
            if (sub.source != HlsSubtitleSource.internal ||
                sub.filePath == null) {
              continue;
            }
            final srcFile = File(sub.filePath!);
            if (!await srcFile.exists()) {
              continue;
            }
            final copiedName =
                '${baseStem}_sub_${i}_${SubtitleHelper.sanitizeTag(sub.language)}.vtt';
            final copiedPath = p.join(outputRootPath, copiedName);
            if (p.normalize(srcFile.path) != p.normalize(copiedPath)) {
              await srcFile.copy(copiedPath);
              downloadedSubtitles[i] = HlsDownloadedSubtitle(
                source: sub.source,
                language: sub.language,
                name: sub.name,
                format: sub.format,
                filePath: copiedPath,
                playlistPath: options.deleteSegmentsAfterCombine
                    ? null
                    : sub.playlistPath,
                sourceUrl: sub.sourceUrl,
                isDefault: sub.isDefault,
                autoSelect: sub.autoSelect,
                isForced: sub.isForced,
                convertedToVtt: sub.convertedToVtt,
              );
            }
          }
        }
      }

      // If localPlaylist mode with custom outputDirectoryPath, copy output
      // directory contents if requested destination differs.
      if (requestedOutputMode == HlsOutputMode.localPlaylist &&
          options.outputDirectoryPath?.trim().isNotEmpty == true &&
          localPlaylistPath != null) {
        final normalizedTarget = p.normalize(outputRootPath);
        final normalizedCurrent = p.normalize(p.dirname(localPlaylistPath));
        if (normalizedTarget != normalizedCurrent) {
          final movedPlaylistPath = await _copyDirectoryContents(
            sourceDir: normalizedCurrent,
            targetDir: normalizedTarget,
            entryFileName: p.basename(localPlaylistPath),
          );
          for (var i = 0; i < downloadedSubtitles.length; i++) {
            final sub = downloadedSubtitles[i];
            downloadedSubtitles[i] = HlsDownloadedSubtitle(
              source: sub.source,
              language: sub.language,
              name: sub.name,
              format: sub.format,
              filePath: sub.filePath == null
                  ? null
                  : p.join(normalizedTarget, p.basename(sub.filePath!)),
              playlistPath: sub.playlistPath == null
                  ? null
                  : p.join(normalizedTarget, p.basename(sub.playlistPath!)),
              sourceUrl: sub.sourceUrl,
              isDefault: sub.isDefault,
              autoSelect: sub.autoSelect,
              isForced: sub.isForced,
              convertedToVtt: sub.convertedToVtt,
            );
          }
          localPlaylistPath = movedPlaylistPath;
          primaryOutputPath = movedPlaylistPath;
          session.segmentDirectoryPath = normalizedTarget;
          await _safeDeleteDirectory(normalizedCurrent);
        }
      }

      // 5. Optional pluggable container muxer hook to embed subtitles directly
      //    into a single container file (e.g., MP4/MKV via FFmpeg).
      var attachedToContainer = false;
      final muxer = options.subtitleMuxer;
      if (muxer != null) {
        final telemetry = progressEstimator.current;
        session.phase = HlsDownloadPhase.attachingSubtitles;
        _emitOverallUpdate(
          HlsOverallTaskUpdate(
            downloadId: downloadId,
            phase: HlsDownloadPhase.attachingSubtitles,
            totalSegments: manifest.segments.length,
            completedSegments: manifest.segments.length,
            failedSegments: 0,
            progress: 0.98,
            totalExpectedFileSize: telemetry.totalExpectedFileSize,
            downloadedBytes:
                telemetry.downloadedBytes ?? telemetry.totalExpectedFileSize,
            totalSubtitles: downloadedSubtitles.length,
            completedSubtitles: downloadedSubtitles.length,
            message: 'Embedding subtitles into video container',
          ),
        );

        final suggestedMuxOutput = p.join(outputRootPath, combinedFileName);
        final HlsMuxResult? muxResult;
        try {
          muxResult = await muxer(
            HlsMuxRequest(
              downloadId: downloadId,
              videoFilePath: primaryOutputPath,
              outputFilePath: suggestedMuxOutput,
              subtitles: List<HlsDownloadedSubtitle>.unmodifiable(
                downloadedSubtitles,
              ),
              localPlaylistPath: localPlaylistPath,
              options: options,
            ),
          );
        } catch (error, stackTrace) {
          throw HlsDownloadException(
            code: HlsErrorCode.subtitleAttachFailed,
            message: 'Subtitle muxer failed: $error',
            cause: error,
            stackTrace: stackTrace,
          );
        }

        if (muxResult != null) {
          primaryOutputPath = muxResult.outputFilePath;
          attachedToContainer = true;
          if (muxResult.deleteSidecarsAfterMux) {
            for (final subPath in muxResult.attachedSubtitlePaths) {
              await _safeDeleteFile(subPath);
            }
          }
        }
      }

      _checkControlState(session, downloadId, manifest.segments.length);

      // 6. Clean up temporary segment directory if stitching succeeded.
      if (requestedOutputMode == HlsOutputMode.stitchSegments &&
          options.deleteSegmentsAfterCombine) {
        await _safeDeleteDirectory(hlsWorkDirectoryPath);
        if (localPlaylistPath != null &&
            p.isWithin(hlsWorkDirectoryPath, localPlaylistPath)) {
          localPlaylistPath = null;
        }
      }

      session.outputFilePath = primaryOutputPath;
      session.playlistFilePath = localPlaylistPath;
      session.subtitles = downloadedSubtitles;

      final finalTaskId = await _storeFinalOutputTaskRecord(
        downloadId: downloadId,
        filePath: primaryOutputPath,
        playlistFilePath: localPlaylistPath,
        segmentDirectoryPath:
            session.segmentDirectoryPath ?? hlsWorkDirectoryPath,
        manifestUrl: manifestUrl,
        resolvedPlaylistUrl: manifest.mediaPlaylistUri.toString(),
        displayName: fileName,
        segmentCount: manifest.segments.length,
        outputMode: requestedOutputMode,
        subtitles: downloadedSubtitles,
      );
      session.finalTaskId = finalTaskId;

      int? outputFileSize;
      try {
        if (requestedOutputMode == HlsOutputMode.localPlaylist) {
          outputFileSize = await HlsProgressEstimator.measureDirectoryBytes(
            p.dirname(primaryOutputPath),
          );
        } else {
          final outputFile = File(primaryOutputPath);
          if (await outputFile.exists()) {
            outputFileSize = await outputFile.length();
          }
        }
      } catch (_) {
        // Intentionally ignored.
      }

      session.phase = HlsDownloadPhase.completed;
      _emitOverallUpdate(
        HlsOverallTaskUpdate(
          downloadId: downloadId,
          phase: HlsDownloadPhase.completed,
          totalSegments: manifest.segments.length,
          completedSegments: manifest.segments.length,
          failedSegments: 0,
          progress: 1.0,
          totalExpectedFileSize: outputFileSize,
          downloadedBytes: outputFileSize,
          totalSubtitles: downloadedSubtitles.length + subtitleFailures.length,
          completedSubtitles: downloadedSubtitles.length,
          message: 'Completed',
        ),
      );

      return HlsDownloadResult(
        downloadId: downloadId,
        finalTaskId: finalTaskId,
        manifestUrl: manifestUrl,
        resolvedMediaPlaylistUrl: manifest.mediaPlaylistUri.toString(),
        segmentDirectoryPath: hlsWorkDirectoryPath,
        outputFilePath: primaryOutputPath,
        playlistFilePath: localPlaylistPath,
        outputMode: requestedOutputMode,
        segmentCount: manifest.segments.length,
        failedSegmentCount: 0,
        subtitles: List<HlsDownloadedSubtitle>.unmodifiable(
          downloadedSubtitles,
        ),
        subtitleFailures: List<HlsSubtitleFailure>.unmodifiable(
          subtitleFailures,
        ),
        attachedToContainer: attachedToContainer,
      );
    } on HlsDownloadException catch (error, stackTrace) {
      final isPaused = error.code == HlsErrorCode.downloadPaused;
      final isCanceled = error.code == HlsErrorCode.downloadCanceled;

      if (session.control == _SessionControl.delete || isCanceled) {
        session.phase = HlsDownloadPhase.canceled;
        await _deleteStoredArtifactsForDownload(downloadId, session);
        await _deleteTaskRecordsByGroup(downloadId);
        _sessions.remove(downloadId);
      } else if (!isPaused) {
        session.phase = HlsDownloadPhase.failed;
        if (!options.keepTempFilesOnFailure && hlsWorkDirectoryPath != null) {
          await _safeDeleteDirectory(hlsWorkDirectoryPath);
        }
      }

      if (!isPaused && !isCanceled) {
        final lastKnown = _latestOverallUpdates[downloadId];
        _emitOverallUpdate(
          HlsOverallTaskUpdate(
            downloadId: downloadId,
            phase: HlsDownloadPhase.failed,
            totalSegments: lastKnown?.totalSegments ?? 0,
            completedSegments: lastKnown?.completedSegments ?? 0,
            failedSegments: lastKnown?.failedSegments ?? 0,
            progress: lastKnown?.progress ?? 0.0,
            totalExpectedFileSize: lastKnown?.totalExpectedFileSize,
            downloadedBytes: lastKnown?.downloadedBytes,
            message: error.message,
            latestTaskUpdate: lastKnown?.latestTaskUpdate,
          ),
        );
        _log(
          options: options,
          level: HlsLogLevel.error,
          message: error.message,
          error: error,
          stackTrace: stackTrace,
        );
      }
      rethrow;
    } catch (error, stackTrace) {
      session.phase = HlsDownloadPhase.failed;
      final lastKnown = _latestOverallUpdates[downloadId];
      _emitOverallUpdate(
        HlsOverallTaskUpdate(
          downloadId: downloadId,
          phase: HlsDownloadPhase.failed,
          totalSegments: lastKnown?.totalSegments ?? 0,
          completedSegments: lastKnown?.completedSegments ?? 0,
          failedSegments: lastKnown?.failedSegments ?? 0,
          progress: lastKnown?.progress ?? 0.0,
          message: 'Unexpected failure in downloadToFile',
          latestTaskUpdate: lastKnown?.latestTaskUpdate,
        ),
      );
      _log(
        options: options,
        level: HlsLogLevel.error,
        message: 'Unexpected failure in downloadToFile',
        error: error,
        stackTrace: stackTrace,
      );
      if (!options.keepTempFilesOnFailure && hlsWorkDirectoryPath != null) {
        await _safeDeleteDirectory(hlsWorkDirectoryPath);
      }
      throw HlsDownloadException(
        code: HlsErrorCode.unexpected,
        message: 'Unexpected failure in downloadToFile',
        cause: error,
        stackTrace: stackTrace,
      );
    } finally {
      if (session.phase != HlsDownloadPhase.paused) {
        await _closeOverallController(downloadId, keepLatestUpdate: false);
      }
    }
  }

  Future<TaskStatusUpdate> _awaitTransferWithUpdates({
    required String downloadId,
    required _HlsDownloadSession session,
    required Transfer transfer,
    required int totalSegments,
    required HlsProgressEstimator progressEstimator,
    required String? logicalWorkDirPath,
    required HlsDownloadOptions options,
  }) async {
    StreamSubscription<TaskUpdate>? sub;
    Timer? pollTimer;
    var lastDiskScan = DateTime.fromMillisecondsSinceEpoch(0);
    int? lastDiskBytes;
    var isScanningDisk = false;
    var isFinished = false;

    Future<void> emitSnapshot({TaskUpdate? update}) async {
      if (isFinished) {
        return;
      }

      final now = DateTime.now();
      if (logicalWorkDirPath != null &&
          !isScanningDisk &&
          now.difference(lastDiskScan).inMilliseconds >= 400) {
        isScanningDisk = true;
        lastDiskScan = now;
        try {
          final measured = await HlsProgressEstimator.measureDirectoryBytes(
            logicalWorkDirPath,
          );
          if (measured != null && measured > 0) {
            lastDiskBytes = measured;
          }
        } finally {
          isScanningDisk = false;
        }
      }

      if (isFinished) {
        return;
      }

      final progress = (transfer.progress ?? 0.0).clamp(0.0, 1.0);
      final approxCompleted = (progress * totalSegments).floor().clamp(
        0,
        totalSegments,
      );

      final progressUpdate = update is TaskProgressUpdate ? update : null;
      final telemetry = progressEstimator.sample(
        progress: progress,
        diskBytes: lastDiskBytes,
        updateExpectedFileSize:
            progressUpdate != null && progressUpdate.hasExpectedFileSize
            ? progressUpdate.expectedFileSize
            : null,
        updateNetworkSpeed:
            progressUpdate != null && progressUpdate.hasNetworkSpeed
            ? progressUpdate.networkSpeed
            : null,
        updateTimeRemaining:
            progressUpdate != null && progressUpdate.hasTimeRemaining
            ? progressUpdate.timeRemaining
            : null,
      );

      if (progressUpdate != null) {
        options.batchProgressCallback?.call(approxCompleted, 0);
      }

      _emitOverallUpdate(
        HlsOverallTaskUpdate(
          downloadId: downloadId,
          phase: session.control == _SessionControl.pause
              ? HlsDownloadPhase.paused
              : HlsDownloadPhase.downloading,
          totalSegments: totalSegments,
          completedSegments: approxCompleted,
          failedSegments: 0,
          progress: progress,
          totalExpectedFileSize: telemetry.totalExpectedFileSize,
          downloadedBytes: telemetry.downloadedBytes,
          networkSpeed: telemetry.networkSpeed,
          timeRemaining: telemetry.timeRemaining,
          holdReason: transfer.holdReason == TransferHoldReason.none
              ? null
              : transfer.holdReason,
          message: _statusMessageForTransfer(transfer),
          latestTaskUpdate: update,
        ),
      );
    }

    final completer = Completer<TaskStatusUpdate>();
    try {
      sub = transfer.updates.listen((update) {
        // TaskStatus.paused is not a final state in background_downloader, so
        // transfer.result never completes on pause. Complete explicitly so
        // pauseDownload unblocks callers and frees concurrency slots.
        if (update is TaskStatusUpdate &&
            (update.status == TaskStatus.paused ||
                update.status.isFinalState)) {
          if (!completer.isCompleted) {
            completer.complete(update);
          }
          return;
        }
        unawaited(emitSnapshot(update: update));
      });
      unawaited(
        transfer.result.then(
          (statusUpdate) {
            if (!completer.isCompleted) {
              completer.complete(statusUpdate);
            }
          },
          onError: (Object error, StackTrace stackTrace) {
            if (!completer.isCompleted) {
              completer.completeError(error, stackTrace);
            }
          },
        ),
      );
      if (transfer.status == TaskStatus.paused && !completer.isCompleted) {
        completer.complete(TaskStatusUpdate(transfer.task, TaskStatus.paused));
      }
      // Periodically refresh disk-backed telemetry so speed, size, and ETA keep
      // updating even when the platform throttles TaskProgressUpdate events.
      pollTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (session.control == _SessionControl.none &&
            transfer.status == TaskStatus.running) {
          unawaited(emitSnapshot());
        }
      });
      return await completer.future;
    } finally {
      isFinished = true;
      pollTimer?.cancel();
      await sub?.cancel();
    }
  }

  String _statusMessageForTransfer(Transfer transfer) =>
      switch (transfer.holdReason) {
        TransferHoldReason.offline => 'Waiting for network connection',
        TransferHoldReason.waitingForWiFi => 'Waiting for Wi-Fi',
        TransferHoldReason.none => 'Downloading HLS stream',
      };

  Future<
    ({
      List<HlsDownloadedSubtitle> subtitles,
      List<HlsSubtitleFailure> failures,
      List<({HlsDownloadedSubtitle subtitle, String relativePlaylistUri})>
      playlistAttachments,
    })
  >
  _downloadExternalSubtitles({
    required String downloadId,
    required _HlsDownloadSession session,
    required String baseStem,
    required String targetDirPath,
    required String fallbackWorkDirPath,
    required int totalSegments,
    required int? totalExpectedFileSize,
    required int? downloadedBytes,
    required List<HlsExternalSubtitle> externalSubtitles,
    required double videoDurationSeconds,
    required HlsDownloadOptions options,
    required bool generateHlsPlaylists,
  }) async {
    final subtitles = <HlsDownloadedSubtitle>[];
    final failures = <HlsSubtitleFailure>[];
    final playlistAttachments =
        <({HlsDownloadedSubtitle subtitle, String relativePlaylistUri})>[];

    await Directory(targetDirPath).create(recursive: true);

    for (var i = 0; i < externalSubtitles.length; i++) {
      _checkControlState(session, downloadId, 0);
      final extSub = externalSubtitles[i];
      final langTag = SubtitleHelper.sanitizeTag(extSub.language, fallback: 'und');
      final displayName = (extSub.name?.trim().isNotEmpty == true)
          ? extSub.name!.trim()
          : (extSub.language.trim().isNotEmpty && extSub.language != 'und'
                ? extSub.language.toUpperCase()
                : 'Subtitle ${i + 1}');
      final mergedHeaders = <String, String>{
        ...options.customHeaders,
        ...?extSub.headers,
      };

      try {
        final detectedFormat =
            extSub.format ?? SubtitleHelper.detectFormat(extSub.url);
        if (detectedFormat == HlsSubtitleFormat.hlsPlaylist) {
          final downloadedPlaylistSub = await _downloadExternalSubtitlePlaylist(
            downloadId: downloadId,
            session: session,
            index: i,
            baseStem: baseStem,
            langTag: langTag,
            displayName: displayName,
            extSub: extSub,
            targetDirPath: targetDirPath,
            fallbackWorkDirPath: fallbackWorkDirPath,
            headers: mergedHeaders,
            options: options,
          );
          subtitles.add(downloadedPlaylistSub);
          if (generateHlsPlaylists &&
              downloadedPlaylistSub.playlistPath != null) {
            playlistAttachments.add((
              subtitle: downloadedPlaylistSub,
              relativePlaylistUri: p.basename(
                downloadedPlaylistSub.playlistPath!,
              ),
            ));
          }
          _emitOverallUpdate(
            HlsOverallTaskUpdate(
              downloadId: downloadId,
              phase: HlsDownloadPhase.downloadingSubtitles,
              totalSegments: totalSegments,
              completedSegments: totalSegments,
              failedSegments: 0,
              progress: 0.92 + (0.04 * (i + 1) / externalSubtitles.length),
              totalExpectedFileSize: totalExpectedFileSize,
              downloadedBytes: downloadedBytes,
              totalSubtitles: externalSubtitles.length,
              completedSubtitles: i + 1,
              message: 'Downloaded subtitle ${i + 1}/${externalSubtitles.length}',
            ),
          );
          continue;
        }

        final response = await _helper.fetchWithRetry(
          Uri.parse(extSub.url),
          headers: mergedHeaders,
          maxRetries: options.retryAttempts,
          errorCode: HlsErrorCode.subtitleDownloadFailed,
          label: 'external subtitle',
        );
        final rawBody = utf8.decode(response.bodyBytes, allowMalformed: true);
        final effectiveFormat =
            extSub.format ??
            SubtitleHelper.detectFormat(extSub.url, content: rawBody);

        final validationError = SubtitleHelper.validateSubtitleContent(
          rawBody,
          effectiveFormat,
        );
        if (validationError != null) {
          throw HlsDownloadException(
            code: HlsErrorCode.subtitleDownloadFailed,
            message: '$validationError (${extSub.url})',
          );
        }

        if (effectiveFormat == HlsSubtitleFormat.hlsPlaylist) {
          final downloadedPlaylistSub = await _downloadExternalSubtitlePlaylist(
            downloadId: downloadId,
            session: session,
            index: i,
            baseStem: baseStem,
            langTag: langTag,
            displayName: displayName,
            extSub: extSub,
            targetDirPath: targetDirPath,
            fallbackWorkDirPath: fallbackWorkDirPath,
            headers: mergedHeaders,
            options: options,
            preloadedManifestContent: rawBody,
          );
          subtitles.add(downloadedPlaylistSub);
          if (generateHlsPlaylists &&
              downloadedPlaylistSub.playlistPath != null) {
            playlistAttachments.add((
              subtitle: downloadedPlaylistSub,
              relativePlaylistUri: p.basename(
                downloadedPlaylistSub.playlistPath!,
              ),
            ));
          }
          _emitOverallUpdate(
            HlsOverallTaskUpdate(
              downloadId: downloadId,
              phase: HlsDownloadPhase.downloadingSubtitles,
              totalSegments: totalSegments,
              completedSegments: totalSegments,
              failedSegments: 0,
              progress: 0.92 + (0.04 * (i + 1) / externalSubtitles.length),
              totalExpectedFileSize: totalExpectedFileSize,
              downloadedBytes: downloadedBytes,
              totalSubtitles: externalSubtitles.length,
              completedSubtitles: i + 1,
              message: 'Downloaded subtitle ${i + 1}/${externalSubtitles.length}',
            ),
          );
          continue;
        }

        final isSrt = effectiveFormat == HlsSubtitleFormat.srt;
        final isVtt = effectiveFormat == HlsSubtitleFormat.vtt;
        final outputExt = (isSrt || isVtt)
            ? 'vtt'
            : SubtitleHelper.extensionForFormat(effectiveFormat);
        final outputName = '${baseStem}_ext_sub_${i}_$langTag.$outputExt';
        final outputPath = p.join(targetDirPath, outputName);

        final outputFile = File(outputPath);
        if (isSrt) {
          final vttContent = SubtitleHelper.srtToVtt(rawBody);
          await _writeAtomicString(outputFile, vttContent);
        } else if (isVtt) {
          final normalized = rawBody.startsWith('\uFEFF')
              ? rawBody.substring(1)
              : rawBody;
          await _writeAtomicString(outputFile, normalized);
        } else {
          await _writeAtomicBytes(outputFile, response.bodyBytes);
        }

        String? playlistPath;
        if (generateHlsPlaylists && (isVtt || isSrt)) {
          final playlistFileName = '${baseStem}_ext_sub_${i}_$langTag.m3u8';
          playlistPath = p.join(targetDirPath, playlistFileName);
          final playlistContent = SubtitleHelper.buildSingleFileVttPlaylist(
            vttFileName: outputName,
            durationSeconds: videoDurationSeconds,
          );
          await _writeAtomicString(File(playlistPath), playlistContent);
        }

        final downloadedSub = HlsDownloadedSubtitle(
          source: HlsSubtitleSource.external,
          language: extSub.language,
          name: displayName,
          format: isSrt ? HlsSubtitleFormat.vtt : effectiveFormat,
          filePath: outputPath,
          playlistPath: playlistPath,
          sourceUrl: extSub.url,
          isDefault: extSub.isDefault,
          autoSelect: extSub.autoSelect,
          isForced: extSub.isForced,
          convertedToVtt: isSrt,
        );
        subtitles.add(downloadedSub);

        if (generateHlsPlaylists && playlistPath != null) {
          playlistAttachments.add((
            subtitle: downloadedSub,
            relativePlaylistUri: p.basename(playlistPath),
          ));
        }

        _emitOverallUpdate(
          HlsOverallTaskUpdate(
            downloadId: downloadId,
            phase: HlsDownloadPhase.downloadingSubtitles,
            totalSegments: totalSegments,
            completedSegments: totalSegments,
            failedSegments: 0,
            progress: 0.92 + (0.04 * (i + 1) / externalSubtitles.length),
            totalExpectedFileSize: totalExpectedFileSize,
            downloadedBytes: downloadedBytes,
            totalSubtitles: externalSubtitles.length,
            completedSubtitles: i + 1,
            message: 'Downloaded subtitle ${i + 1}/${externalSubtitles.length}',
          ),
        );
      } catch (error, stackTrace) {
        if (error is HlsDownloadException &&
            (error.code == HlsErrorCode.downloadCanceled ||
                error.code == HlsErrorCode.downloadPaused)) {
          rethrow;
        }
        final failure = HlsSubtitleFailure(
          source: HlsSubtitleSource.external,
          url: extSub.url,
          language: extSub.language,
          name: displayName,
          message: error is HlsDownloadException
              ? error.message
              : 'Failed to download external subtitle: $error',
          error: error,
        );
        failures.add(failure);
        _log(
          options: options,
          level: HlsLogLevel.error,
          message: failure.message,
          error: error,
          stackTrace: stackTrace,
        );
        if (options.failOnSubtitleError) {
          throw HlsDownloadException(
            code: HlsErrorCode.subtitleDownloadFailed,
            message: failure.message,
            cause: error,
            stackTrace: stackTrace,
          );
        }
      }
    }

    return (
      subtitles: subtitles,
      failures: failures,
      playlistAttachments: playlistAttachments,
    );
  }

  Future<HlsDownloadedSubtitle> _downloadExternalSubtitlePlaylist({
    required String downloadId,
    required _HlsDownloadSession session,
    required int index,
    required String baseStem,
    required String langTag,
    required String displayName,
    required HlsExternalSubtitle extSub,
    required String targetDirPath,
    required String fallbackWorkDirPath,
    required Map<String, String> headers,
    required HlsDownloadOptions options,
    String? preloadedManifestContent,
  }) async {
    final playlistUri = Uri.parse(extSub.url);
    final manifestContent =
        preloadedManifestContent ??
        utf8.decode(
          (await _helper.fetchWithRetry(
            playlistUri,
            headers: headers,
            maxRetries: options.retryAttempts,
            errorCode: HlsErrorCode.subtitleDownloadFailed,
            label: 'external subtitle playlist',
          )).bodyBytes,
          allowMalformed: true,
        );

    final parsed = M3u8Parser.parse(manifestContent, playlistUri);
    if (parsed is! M3u8MediaPlaylist || parsed.segments.isEmpty) {
      throw HlsDownloadException(
        code: HlsErrorCode.subtitleDownloadFailed,
        message: 'External subtitle playlist has no segments: ${extSub.url}',
      );
    }

    var downloadDirPath = targetDirPath;
    (BaseDirectory, String, String) splitTarget;
    try {
      splitTarget = await Task.split(
        filePath: p.join(targetDirPath, 'placeholder.vtt'),
      );
    } catch (_) {
      downloadDirPath = p.join(fallbackWorkDirPath, 'ext_sub_$index');
      await Directory(downloadDirPath).create(recursive: true);
      splitTarget = await Task.split(
        filePath: p.join(downloadDirPath, 'placeholder.vtt'),
      );
    }

    final segmentContents = <String>[];
    final localSegNames = <String>[];
    final segTasks = <DownloadTask>[];

    for (var s = 0; s < parsed.segments.length; s++) {
      final seg = parsed.segments[s];
      final ext = p.posix.extension(seg.uri.path);
      final safeExt = (ext.isEmpty || ext.length > 8) ? '.vtt' : ext;
      final segName =
          '${baseStem}_ext_sub_${index}_${langTag}_seg_${s.toString().padLeft(4, '0')}$safeExt';
      localSegNames.add(segName);
      segTasks.add(
        DownloadTask(
          taskId: 'hls-ext-sub-$downloadId-$index-$s',
          url: seg.uri.toString(),
          headers: headers,
          filename: segName,
          directory: splitTarget.$2,
          baseDirectory: splitTarget.$1,
          group: downloadId,
          retries: options.retryAttempts,
          requiresWiFi: options.requiresWiFi,
          priority: _effectivePriority(options),
          stallTimeout: options.stallTimeout,
          options: _buildTaskOptions(options),
        ),
      );
    }

    final transfers = await _fileDownloader.transfers.startAll(segTasks);
    session.subtitleTransfers = [...session.subtitleTransfers, ...transfers];
    final results = await Future.wait(transfers.map((t) => t.result));

    final movedFromFallback =
        p.normalize(downloadDirPath) != p.normalize(targetDirPath);
    for (var s = 0; s < results.length; s++) {
      if (results[s].status != TaskStatus.complete) {
        throw HlsDownloadException(
          code: HlsErrorCode.subtitleDownloadFailed,
          message:
              'Failed to download subtitle segment ${s + 1}/${results.length}',
        );
      }
      final segFile = File(p.join(downloadDirPath, localSegNames[s]));
      final segContent = utf8.decode(
        await segFile.readAsBytes(),
        allowMalformed: true,
      );
      segmentContents.add(segContent);
      if (movedFromFallback) {
        await _moveFile(segFile.path, p.join(targetDirPath, localSegNames[s]));
      }
    }

    final mergedVtt = SubtitleHelper.mergeVttSegments(segmentContents);
    final mergedValidationError = SubtitleHelper.validateSubtitleContent(
      mergedVtt,
      HlsSubtitleFormat.vtt,
    );
    if (mergedValidationError != null) {
      throw HlsDownloadException(
        code: HlsErrorCode.subtitleDownloadFailed,
        message: '$mergedValidationError (${extSub.url})',
      );
    }

    final localPlaylistName = '${baseStem}_ext_sub_${index}_$langTag.m3u8';
    final localPlaylistPath = p.join(targetDirPath, localPlaylistName);
    final rewritten = M3u8Parser.rewriteMediaPlaylist(
      manifestContent,
      playlistUri,
      segmentLocalUris: localSegNames,
    );
    await _writeAtomicString(File(localPlaylistPath), rewritten);

    final mergedVttName = '${baseStem}_ext_sub_${index}_$langTag.vtt';
    final mergedVttPath = p.join(targetDirPath, mergedVttName);
    await _writeAtomicString(File(mergedVttPath), mergedVtt);

    return HlsDownloadedSubtitle(
      source: HlsSubtitleSource.external,
      language: extSub.language,
      name: displayName,
      format: HlsSubtitleFormat.vtt,
      filePath: mergedVttPath,
      playlistPath: localPlaylistPath,
      sourceUrl: extSub.url,
      isDefault: extSub.isDefault,
      autoSelect: extSub.autoSelect,
      isForced: extSub.isForced,
      convertedToVtt: true,
    );
  }

  Future<String> _locateLocalVideoPlaylist(String localPlaylistPath) async {
    final content = await File(localPlaylistPath).readAsString();
    final baseUri = Uri.file(localPlaylistPath);
    try {
      final parsed = M3u8Parser.parse(content, baseUri);
      if (parsed is M3u8MasterPlaylist && parsed.variants.isNotEmpty) {
        return parsed.variants.first.uri.toFilePath();
      }
    } on FormatException {
      // Treat as media playlist directly.
    }
    return localPlaylistPath;
  }

  TaskOptions? _buildTaskOptions(HlsDownloadOptions options) {
    final retryConfig = options.effectiveRetryConfig;
    if (retryConfig == null) {
      return null;
    }
    return TaskOptions(retryConfig: retryConfig);
  }

  int _effectivePriority(HlsDownloadOptions options) {
    if (options.transferHints?.contains(TransferHint.userInitiated) == true) {
      return 0;
    }
    if (options.transferHints?.contains(TransferHint.lowPriority) == true) {
      return 10;
    }
    return options.priority.clamp(0, 10);
  }

  void _checkControlState(
    _HlsDownloadSession session,
    String downloadId,
    int totalSegments,
  ) {
    if (session.control == _SessionControl.pause) {
      session.phase = HlsDownloadPhase.paused;
      throw const HlsDownloadException(
        code: HlsErrorCode.downloadPaused,
        message: 'Download paused',
      );
    }
    if (session.control == _SessionControl.cancel ||
        session.control == _SessionControl.delete) {
      session.phase = HlsDownloadPhase.canceled;
      _emitOverallUpdate(
        HlsOverallTaskUpdate(
          downloadId: downloadId,
          phase: HlsDownloadPhase.canceled,
          totalSegments: totalSegments,
          completedSegments: 0,
          failedSegments: 0,
          progress: 0.0,
          message: session.control == _SessionControl.delete
              ? 'Deleted'
              : 'Canceled',
        ),
      );
      throw const HlsDownloadException(
        code: HlsErrorCode.downloadCanceled,
        message: 'Download canceled',
      );
    }
  }

  StreamController<HlsOverallTaskUpdate> _overallControllerFor(
    String downloadId,
  ) {
    final existing = _overallUpdateControllers[downloadId];
    if (existing != null && !existing.isClosed) {
      return existing;
    }
    late final StreamController<HlsOverallTaskUpdate> controller;
    controller = StreamController<HlsOverallTaskUpdate>.broadcast(
      onListen: () {
        final latest = _latestOverallUpdates[downloadId];
        if (latest != null && !controller.isClosed) {
          controller.add(latest);
        }
      },
    );
    _overallUpdateControllers[downloadId] = controller;
    return controller;
  }

  void _emitOverallUpdate(HlsOverallTaskUpdate update) {
    _latestOverallUpdates[update.downloadId] = update;
    final session = _sessions[update.downloadId];
    if (session != null) {
      session.phase = update.phase;
    }
    final controller = _overallUpdateControllers[update.downloadId];
    if (controller != null && !controller.isClosed) {
      controller.add(update);
    }
  }

  Future<void> _closeOverallController(
    String downloadId, {
    bool keepLatestUpdate = false,
  }) async {
    final controller = _overallUpdateControllers.remove(downloadId);
    if (controller != null && !controller.isClosed) {
      await controller.close();
    }
    if (!keepLatestUpdate) {
      _latestOverallUpdates.remove(downloadId);
    }
  }

  Future<void> _cancelTasksForDownloadId(
    String downloadId,
    _HlsDownloadSession? session,
  ) async {
    try {
      await session?.videoTransfer?.cancel();
      for (final subTransfer in session?.subtitleTransfers ?? const []) {
        await subTransfer.cancel();
      }
      await _fileDownloader.cancelAll(group: downloadId);
      final records = await _fileDownloader.database.allRecords(
        group: downloadId,
      );
      if (records.isNotEmpty) {
        await _fileDownloader.cancelTasksWithIds(
          records.map((record) => record.taskId),
        );
      }
    } catch (_) {
      // Intentionally ignored.
    }
  }

  Future<void> _deleteStoredArtifactsForDownload(
    String downloadId,
    _HlsDownloadSession? session,
  ) async {
    final fileCandidates = <String>{};
    final dirCandidates = <String>{};

    if (session?.outputFilePath?.isNotEmpty == true) {
      fileCandidates.add(session!.outputFilePath!);
    }
    if (session?.playlistFilePath?.isNotEmpty == true) {
      fileCandidates.add(session!.playlistFilePath!);
    }
    if (session?.segmentDirectoryPath?.isNotEmpty == true) {
      dirCandidates.add(session!.segmentDirectoryPath!);
    }
    for (final sub in session?.subtitles ?? const <HlsDownloadedSubtitle>[]) {
      fileCandidates.addAll(sub.localPaths);
    }

    try {
      final records = await _fileDownloader.database.allRecords(
        group: downloadId,
      );
      for (final record in records) {
        if (record.task.taskId == 'hls-final-$downloadId') {
          try {
            final path = await record.task.filePath();
            if (path.trim().isNotEmpty) {
              fileCandidates.add(path);
            }
          } catch (_) {
            // Intentionally ignored.
          }
          if (record.task.metaData.isNotEmpty) {
            try {
              final meta = jsonDecode(record.task.metaData);
              if (meta is Map<String, dynamic>) {
                final playlistPath = meta['playlistFilePath'] as String?;
                if (playlistPath != null && playlistPath.isNotEmpty) {
                  fileCandidates.add(playlistPath);
                }
                final segDir = meta['segmentDirectoryPath'] as String?;
                if (segDir != null && segDir.isNotEmpty) {
                  dirCandidates.add(segDir);
                }
                final rawSubs = meta['subtitles'];
                if (rawSubs is List) {
                  for (final rawSub in rawSubs) {
                    if (rawSub is Map) {
                      final sub = HlsDownloadedSubtitle.fromJson(
                        Map<String, dynamic>.from(rawSub),
                      );
                      fileCandidates.addAll(sub.localPaths);
                    }
                  }
                }
              }
            } catch (_) {
              // Intentionally ignored.
            }
          }
        }
      }
    } catch (_) {
      // Intentionally ignored.
    }

    final appDocDir = await getApplicationDocumentsDirectory();
    dirCandidates.add(p.join(appDocDir.path, 'hls_downloads', downloadId));
    dirCandidates.add(p.join(appDocDir.path, 'hls_segments', downloadId));

    for (final path in fileCandidates) {
      await _safeDeleteFile(path);
    }
    for (final path in dirCandidates) {
      await _safeDeleteDirectory(path);
    }
  }

  Future<void> _deleteTaskRecordsByGroup(String group) async {
    try {
      final records = await _fileDownloader.database.allRecords(group: group);
      if (records.isEmpty) {
        return;
      }
      await _fileDownloader.database.deleteRecordsWithIds(
        records.map((record) => record.taskId),
      );
    } catch (_) {
      // Intentionally ignored.
    }
  }

  Future<String> _storeFinalOutputTaskRecord({
    required String downloadId,
    required String filePath,
    required String? playlistFilePath,
    required String segmentDirectoryPath,
    required String manifestUrl,
    required String resolvedPlaylistUrl,
    required String displayName,
    required int segmentCount,
    required HlsOutputMode outputMode,
    required List<HlsDownloadedSubtitle> subtitles,
  }) async {
    final finalTaskId = 'hls-final-$downloadId';
    final split = await Task.split(filePath: filePath);
    final outputFile = File(filePath);
    final length = await outputFile.exists() ? await outputFile.length() : 0;

    final finalTask = DownloadTask(
      taskId: finalTaskId,
      url: manifestUrl,
      filename: split.$3,
      directory: split.$2,
      baseDirectory: split.$1,
      group: downloadId,
      displayName: displayName,
      metaData: jsonEncode({
        'type': 'hls_final_output',
        'manifestUrl': manifestUrl,
        'resolvedMediaPlaylistUrl': resolvedPlaylistUrl,
        'playlistFilePath': playlistFilePath,
        'segmentDirectoryPath': segmentDirectoryPath,
        'segmentCount': segmentCount,
        'outputMode': outputMode.name,
        'subtitles': subtitles.map((s) => s.toJson()).toList(),
      }),
    );

    await _fileDownloader.database.updateRecord(
      TaskRecord(finalTask, TaskStatus.complete, 1.0, length),
    );

    return finalTaskId;
  }

  Future<void> _moveFile(String sourcePath, String destinationPath) async {
    final source = File(sourcePath);
    final destination = File(destinationPath);
    await destination.parent.create(recursive: true);
    if (await destination.exists()) {
      await destination.delete();
    }
    try {
      await source.rename(destination.path);
    } on FileSystemException {
      await source.copy(destination.path);
      await source.delete();
    }
  }

  Future<String> _copyDirectoryContents({
    required String sourceDir,
    required String targetDir,
    required String entryFileName,
  }) async {
    final src = Directory(sourceDir);
    await Directory(targetDir).create(recursive: true);
    await for (final entity in src.list(followLinks: false)) {
      if (entity is File) {
        final targetPath = p.join(targetDir, p.basename(entity.path));
        await entity.copy(targetPath);
      }
    }
    return p.join(targetDir, entryFileName);
  }

  Future<void> _writeAtomicString(File target, String content) async {
    await target.parent.create(recursive: true);
    final part = File('${target.path}.part');
    await part.writeAsString(content, encoding: utf8, flush: true);
    if (await target.exists()) {
      await target.delete();
    }
    await part.rename(target.path);
  }

  Future<void> _writeAtomicBytes(File target, List<int> bytes) async {
    await target.parent.create(recursive: true);
    final part = File('${target.path}.part');
    await part.writeAsBytes(bytes, flush: true);
    if (await target.exists()) {
      await target.delete();
    }
    await part.rename(target.path);
  }

  Future<void> _safeDeleteDirectory(String path) async {
    try {
      final directory = Directory(path);
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    } catch (_) {
      // Intentionally ignored.
    }
  }

  Future<void> _safeDeleteFile(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {
      // Intentionally ignored.
    }
  }

  void _log({
    required HlsDownloadOptions options,
    required HlsLogLevel level,
    required String message,
    Object? error,
    StackTrace? stackTrace,
  }) {
    final callback = options.logCallback ?? logCallback;
    if (callback == null || options.logLevel == HlsLogLevel.none) {
      return;
    }
    if (options.logLevel.index >= level.index) {
      callback(level, message, error, stackTrace);
    }
  }
}
