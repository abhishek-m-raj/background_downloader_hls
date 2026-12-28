import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/hls.dart';

/// Logging verbosity levels for [HlsDownloader].
enum HlsLogLevel { none, error, info, debug }

/// High-level lifecycle phases reported via [HlsOverallTaskUpdate].
enum HlsDownloadPhase {
  preparing,
  downloading,
  downloadingSubtitles,
  combining,
  attachingSubtitles,
  paused,
  canceled,
  completed,
  failed,
}

/// Supported subtitle container/text formats.
enum HlsSubtitleFormat { vtt, srt, hlsPlaylist, ass, ssa, ttml, unknown }

/// Origin of a downloaded subtitle track.
enum HlsSubtitleSource { internal, external }

/// Controls which subtitle sources are downloaded when both internal HLS
/// subtitle renditions and external subtitle URLs are present.
enum HlsSubtitlePolicy {
  /// Always downloads both internal HLS subtitle renditions and all supplied
  /// external subtitles.
  alwaysDownloadBoth,

  /// Downloads internal HLS subtitle renditions when present, and only
  /// downloads external subtitles if no matching internal subtitle exists.
  externalIfMissing,

  /// Downloads only internal HLS subtitle renditions declared in the manifest.
  internalOnly,

  /// Downloads only caller-supplied external subtitles.
  externalOnly,

  /// Skips downloading all separate subtitle tracks.
  none,
}

/// Callback signature for structured logging.
typedef HlsLogCallback =
    void Function(
      HlsLogLevel level,
      String message, [
      Object? error,
      StackTrace? stackTrace,
    ]);

/// Optional pluggable hook used to mux/embed downloaded subtitles (and
/// optionally demuxed audio from a local playlist) directly into a single
/// container file (e.g., `.mp4` or `.mkv` via FFmpeg or a native toolchain).
///
/// Returning `null` skips container muxing cleanly and keeps the sidecar /
/// local playlist attachments.
typedef HlsSubtitleMuxer = Future<HlsMuxResult?> Function(HlsMuxRequest request);

/// Caller-supplied external subtitle track to download and attach to the video.
class HlsExternalSubtitle {
  const HlsExternalSubtitle({
    required this.url,
    this.language = 'und',
    this.name,
    this.format,
    this.isDefault = false,
    this.autoSelect = true,
    this.isForced = false,
    this.headers,
  });

  /// HTTP(S) URL to a `.vtt`, `.srt`, `.m3u8` subtitle playlist, `.ass`, `.ssa`,
  /// `.ttml`, or similar subtitle resource.
  final String url;

  /// BCP-47 language tag (e.g., `'en'`, `'es-MX'`, `'ja'`).
  final String language;

  /// Human-readable track name displayed by media players.
  final String? name;

  /// Optional explicit format. Auto-detected from URL/content when omitted.
  final HlsSubtitleFormat? format;

  /// Whether this subtitle track should be marked `DEFAULT=YES` in HLS.
  final bool isDefault;

  /// Whether this subtitle track should be marked `AUTOSELECT=YES` in HLS.
  final bool autoSelect;

  /// Whether this subtitle track should be marked `FORCED=YES` in HLS.
  final bool isForced;

  /// Optional per-subtitle HTTP headers merged over [HlsDownloadOptions.customHeaders].
  final Map<String, String>? headers;

  Map<String, dynamic> toJson() => {
    'url': url,
    'language': language,
    if (name != null) 'name': name,
    if (format != null) 'format': format!.name,
    'isDefault': isDefault,
    'autoSelect': autoSelect,
    'isForced': isForced,
  };
}

/// Metadata for a subtitle track successfully downloaded and attached to the
/// video (either inside the local `.m3u8` manifest, as a sidecar file, or
/// embedded via [HlsSubtitleMuxer]).
class HlsDownloadedSubtitle {
  const HlsDownloadedSubtitle({
    required this.source,
    required this.language,
    required this.name,
    required this.format,
    this.filePath,
    this.playlistPath,
    this.sourceUrl,
    this.isDefault = false,
    this.autoSelect = true,
    this.isForced = false,
    this.convertedToVtt = false,
  });

  final HlsSubtitleSource source;
  final String language;
  final String name;
  final HlsSubtitleFormat format;

  /// Local standalone subtitle file path (e.g., `.vtt`, `.ass`, `.ttml`).
  final String? filePath;

  /// Local HLS subtitle media playlist path (`.m3u8`), when available.
  final String? playlistPath;

  /// Original remote URL or manifest-resolved URL.
  final String? sourceUrl;

  final bool isDefault;
  final bool autoSelect;
  final bool isForced;

  /// True when an `.srt` file was converted to `.vtt` or multi-segment `.vtt`
  /// fragments were merged into a standalone `.vtt` file.
  final bool convertedToVtt;

  /// All local filesystem paths associated with this subtitle entry.
  List<String> get localPaths => [
    if (filePath != null && filePath!.isNotEmpty) filePath!,
    if (playlistPath != null &&
        playlistPath!.isNotEmpty &&
        playlistPath != filePath)
      playlistPath!,
  ];

  Map<String, dynamic> toJson() => {
    'source': source.name,
    'language': language,
    'name': name,
    'format': format.name,
    if (filePath != null) 'filePath': filePath,
    if (playlistPath != null) 'playlistPath': playlistPath,
    if (sourceUrl != null) 'sourceUrl': sourceUrl,
    'isDefault': isDefault,
    'autoSelect': autoSelect,
    'isForced': isForced,
    'convertedToVtt': convertedToVtt,
  };

  factory HlsDownloadedSubtitle.fromJson(Map<String, dynamic> json) {
    final sourceRaw = json['source'] as String?;
    final formatRaw = json['format'] as String?;
    return HlsDownloadedSubtitle(
      source: HlsSubtitleSource.values.firstWhere(
        (v) => v.name == sourceRaw,
        orElse: () => HlsSubtitleSource.external,
      ),
      language: json['language'] as String? ?? 'und',
      name: json['name'] as String? ?? 'Subtitle',
      format: HlsSubtitleFormat.values.firstWhere(
        (v) => v.name == formatRaw,
        orElse: () => HlsSubtitleFormat.unknown,
      ),
      filePath: json['filePath'] as String?,
      playlistPath: json['playlistPath'] as String?,
      sourceUrl: json['sourceUrl'] as String?,
      isDefault: json['isDefault'] as bool? ?? false,
      autoSelect: json['autoSelect'] as bool? ?? true,
      isForced: json['isForced'] as bool? ?? false,
      convertedToVtt: json['convertedToVtt'] as bool? ?? false,
    );
  }
}

/// Non-fatal subtitle failure recorded when [HlsDownloadOptions.failOnSubtitleError]
/// is `false`.
class HlsSubtitleFailure {
  const HlsSubtitleFailure({
    required this.source,
    required this.url,
    required this.language,
    required this.message,
    this.name,
    this.error,
  });

  final HlsSubtitleSource source;
  final String url;
  final String language;
  final String? name;
  final String message;
  final Object? error;

  @override
  String toString() =>
      'HlsSubtitleFailure(${source.name}, $language, $url): $message';
}

/// Input passed to an [HlsSubtitleMuxer] callback after video and subtitle
/// downloads finish.
class HlsMuxRequest {
  const HlsMuxRequest({
    required this.downloadId,
    required this.videoFilePath,
    required this.outputFilePath,
    required this.subtitles,
    required this.options,
    this.localPlaylistPath,
  });

  final String downloadId;

  /// Path to the stitched/decrypted video file (or local `.m3u8` if in
  /// [HlsOutputMode.localPlaylist] mode or demuxed audio was present).
  final String videoFilePath;

  /// Suggested destination path for the muxed output file.
  final String outputFilePath;

  /// Downloaded internal and external subtitles to embed.
  final List<HlsDownloadedSubtitle> subtitles;

  /// Optional rewritten local master/media `.m3u8` playlist path.
  final String? localPlaylistPath;

  final HlsDownloadOptions options;
}

/// Result returned by an [HlsSubtitleMuxer] callback.
class HlsMuxResult {
  const HlsMuxResult({
    required this.outputFilePath,
    this.attachedSubtitlePaths = const [],
    this.deleteSidecarsAfterMux = false,
  });

  /// Final path of the muxed media container.
  final String outputFilePath;

  /// Subtitle paths that were embedded into [outputFilePath].
  final List<String> attachedSubtitlePaths;

  /// Whether sidecar subtitle files embedded into the container should be
  /// removed after successful muxing.
  final bool deleteSidecarsAfterMux;
}

/// Configuration for [HlsDownloader.downloadToFile].
class HlsDownloadOptions {
  const HlsDownloadOptions({
    this.downloadId,
    this.retryAttempts = 3,
    this.customHeaders = const {},
    this.variantSelection = HlsVariantSelection.highestBandwidth,
    this.targetBandwidth,
    this.preferredAudioLanguage,
    this.combineSegments = true,
    this.outputMode,
    this.fallbackToLocalPlaylist = false,
    this.deleteSegmentsAfterCombine = true,
    this.keepTempFilesOnFailure = false,
    this.outputFileExtension = 'mp4',
    this.outputDirectoryPath,
    this.maxConcurrentSegments = 4,
    this.allowLivePlaylist = false,
    this.requiresWiFi = false,
    this.priority = 5,
    this.stallTimeout = const Duration(seconds: 60),
    this.retryConfig,
    this.transferHints = const [TransferHint.unreliableNetwork],
    this.notificationConfig,
    this.registerPluginsInBackground = false,
    this.subtitlePolicy = HlsSubtitlePolicy.alwaysDownloadBoth,
    this.subtitleSelection,
    this.subtitleLanguages,
    this.externalSubtitles = const [],
    this.attachSubtitlesToPlaylist = true,
    this.failOnSubtitleError = false,
    this.subtitleMuxer,
    this.batchProgressCallback,
    this.logLevel = HlsLogLevel.error,
    this.logCallback,
  });

  final String? downloadId;
  final int retryAttempts;
  final Map<String, String> customHeaders;
  final HlsVariantSelection variantSelection;

  /// Target bitrate (bps) used when [variantSelection] is
  /// [HlsVariantSelection.closestBandwidth].
  final int? targetBandwidth;

  /// Optional BCP-47 preferred audio rendition language (e.g., `'en'`, `'es'`).
  final String? preferredAudioLanguage;

  /// Legacy flag controlling default output mode when [outputMode] is `null`.
  ///
  /// When `true` (default), resolves to [HlsOutputMode.stitchSegments].
  /// When `false`, resolves to [HlsOutputMode.localPlaylist].
  final bool combineSegments;

  /// Explicit output mode overriding [combineSegments].
  ///
  /// * [HlsOutputMode.localPlaylist]: saves a rewritten local `.m3u8` playlist
  ///   alongside segments, keys, audio, and attached internal + external
  ///   subtitle renditions.
  /// * [HlsOutputMode.stitchSegments]: combines video segments (decrypting
  ///   AES-128 when needed) into a single file and saves/attaches subtitles via
  ///   sidecar files and/or [subtitleMuxer].
  final HlsOutputMode? outputMode;

  /// When `true` and [effectiveOutputMode] is [HlsOutputMode.stitchSegments],
  /// automatically falls back to [HlsOutputMode.localPlaylist] (into a
  /// per-download subdirectory under [outputDirectoryPath]) if the stream has
  /// separate demuxed audio renditions and no [subtitleMuxer] is provided.
  final bool fallbackToLocalPlaylist;

  final bool deleteSegmentsAfterCombine;
  final bool keepTempFilesOnFailure;
  final String outputFileExtension;
  final String? outputDirectoryPath;

  /// Maximum concurrent segment/playlist sub-tasks (`1..16`).
  final int maxConcurrentSegments;

  /// Whether live playlists without `#EXT-X-ENDLIST` are accepted.
  final bool allowLivePlaylist;

  /// Forwarded to `background_downloader` tasks.
  final bool requiresWiFi;

  /// Forwarded to `background_downloader` tasks (`0` highest .. `10` lowest).
  final int priority;

  /// Watchdog timeout before stalled transfers are automatically recovered.
  final Duration? stallTimeout;

  /// Optional progress-aware retry configuration from `background_downloader`.
  ///
  /// Defaults to [RetryConfig.unreliableNetwork] when [transferHints] contains
  /// [TransferHint.unreliableNetwork].
  final RetryConfig? retryConfig;

  /// Composable tuning hints passed to `background_downloader` tasks.
  final List<TransferHint>? transferHints;

  /// Optional system notification configuration for the download transfer.
  final TaskNotificationConfig? notificationConfig;

  /// Passed to `registerHlsLogicalTaskHandler(registerPlugins: ...)` when
  /// initializing background execution.
  final bool registerPluginsInBackground;

  /// Policy deciding whether internal and/or external subtitles are downloaded.
  ///
  /// Defaults to [HlsSubtitlePolicy.alwaysDownloadBoth].
  final HlsSubtitlePolicy subtitlePolicy;

  /// Explicit internal HLS subtitle selection strategy.
  ///
  /// When omitted and internal subtitles are enabled by [subtitlePolicy],
  /// defaults to [HlsSubtitleSelection.selectedLanguages] if
  /// [subtitleLanguages] is non-empty, or [HlsSubtitleSelection.all] otherwise.
  final HlsSubtitleSelection? subtitleSelection;

  /// Optional BCP-47 language filter for internal HLS subtitle renditions.
  final List<String>? subtitleLanguages;

  /// External subtitle tracks (`.vtt`, `.srt`, `.m3u8`, `.ass`, `.ttml`, etc.)
  /// to download and attach to the video.
  final List<HlsExternalSubtitle> externalSubtitles;

  /// When `true`, attaches downloaded external WebVTT/SRT/M3U8 subtitles as
  /// `#EXT-X-MEDIA:TYPE=SUBTITLES` entries in the rewritten local `.m3u8`
  /// playlist (promoting a media playlist to a master playlist when needed).
  final bool attachSubtitlesToPlaylist;

  /// When `true`, fails the entire download if an external subtitle fails to
  /// download or convert. Defaults to `false` so video downloads stay resilient
  /// against flaky subtitle hosts.
  final bool failOnSubtitleError;

  /// Optional pluggable muxer hook invoked after video + subtitles finish to
  /// embed subtitles directly into a single media container.
  final HlsSubtitleMuxer? subtitleMuxer;

  final BatchProgressCallback? batchProgressCallback;
  final HlsLogLevel logLevel;
  final HlsLogCallback? logCallback;

  /// Resolved output mode combining [outputMode] and [combineSegments].
  HlsOutputMode get effectiveOutputMode =>
      outputMode ??
      (combineSegments
          ? HlsOutputMode.stitchSegments
          : HlsOutputMode.localPlaylist);

  /// Resolved internal HLS subtitle selection strategy.
  HlsSubtitleSelection get effectiveSubtitleSelection {
    if (subtitlePolicy == HlsSubtitlePolicy.none ||
        subtitlePolicy == HlsSubtitlePolicy.externalOnly) {
      return HlsSubtitleSelection.none;
    }
    if (subtitleSelection != null) {
      return subtitleSelection!;
    }
    if (subtitleLanguages != null && subtitleLanguages!.isNotEmpty) {
      return HlsSubtitleSelection.selectedLanguages;
    }
    return HlsSubtitleSelection.all;
  }

  /// Effective [RetryConfig] forwarded via [TaskOptions].
  RetryConfig? get effectiveRetryConfig {
    if (retryConfig != null) {
      return retryConfig;
    }
    if (transferHints?.contains(TransferHint.unreliableNetwork) == true) {
      return const RetryConfig.unreliableNetwork();
    }
    return null;
  }

  HlsDownloadOptions copyWith({
    String? downloadId,
    int? retryAttempts,
    Map<String, String>? customHeaders,
    HlsVariantSelection? variantSelection,
    int? targetBandwidth,
    String? preferredAudioLanguage,
    bool? combineSegments,
    HlsOutputMode? outputMode,
    bool? fallbackToLocalPlaylist,
    bool? deleteSegmentsAfterCombine,
    bool? keepTempFilesOnFailure,
    String? outputFileExtension,
    String? outputDirectoryPath,
    int? maxConcurrentSegments,
    bool? allowLivePlaylist,
    bool? requiresWiFi,
    int? priority,
    Duration? stallTimeout,
    RetryConfig? retryConfig,
    List<TransferHint>? transferHints,
    TaskNotificationConfig? notificationConfig,
    bool? registerPluginsInBackground,
    HlsSubtitlePolicy? subtitlePolicy,
    HlsSubtitleSelection? subtitleSelection,
    List<String>? subtitleLanguages,
    List<HlsExternalSubtitle>? externalSubtitles,
    bool? attachSubtitlesToPlaylist,
    bool? failOnSubtitleError,
    HlsSubtitleMuxer? subtitleMuxer,
    BatchProgressCallback? batchProgressCallback,
    HlsLogLevel? logLevel,
    HlsLogCallback? logCallback,
  }) {
    return HlsDownloadOptions(
      downloadId: downloadId ?? this.downloadId,
      retryAttempts: retryAttempts ?? this.retryAttempts,
      customHeaders: customHeaders ?? this.customHeaders,
      variantSelection: variantSelection ?? this.variantSelection,
      targetBandwidth: targetBandwidth ?? this.targetBandwidth,
      preferredAudioLanguage:
          preferredAudioLanguage ?? this.preferredAudioLanguage,
      combineSegments: combineSegments ?? this.combineSegments,
      outputMode: outputMode ?? this.outputMode,
      fallbackToLocalPlaylist:
          fallbackToLocalPlaylist ?? this.fallbackToLocalPlaylist,
      deleteSegmentsAfterCombine:
          deleteSegmentsAfterCombine ?? this.deleteSegmentsAfterCombine,
      keepTempFilesOnFailure:
          keepTempFilesOnFailure ?? this.keepTempFilesOnFailure,
      outputFileExtension: outputFileExtension ?? this.outputFileExtension,
      outputDirectoryPath: outputDirectoryPath ?? this.outputDirectoryPath,
      maxConcurrentSegments:
          maxConcurrentSegments ?? this.maxConcurrentSegments,
      allowLivePlaylist: allowLivePlaylist ?? this.allowLivePlaylist,
      requiresWiFi: requiresWiFi ?? this.requiresWiFi,
      priority: priority ?? this.priority,
      stallTimeout: stallTimeout ?? this.stallTimeout,
      retryConfig: retryConfig ?? this.retryConfig,
      transferHints: transferHints ?? this.transferHints,
      notificationConfig: notificationConfig ?? this.notificationConfig,
      registerPluginsInBackground:
          registerPluginsInBackground ?? this.registerPluginsInBackground,
      subtitlePolicy: subtitlePolicy ?? this.subtitlePolicy,
      subtitleSelection: subtitleSelection ?? this.subtitleSelection,
      subtitleLanguages: subtitleLanguages ?? this.subtitleLanguages,
      externalSubtitles: externalSubtitles ?? this.externalSubtitles,
      attachSubtitlesToPlaylist:
          attachSubtitlesToPlaylist ?? this.attachSubtitlesToPlaylist,
      failOnSubtitleError: failOnSubtitleError ?? this.failOnSubtitleError,
      subtitleMuxer: subtitleMuxer ?? this.subtitleMuxer,
      batchProgressCallback:
          batchProgressCallback ?? this.batchProgressCallback,
      logLevel: logLevel ?? this.logLevel,
      logCallback: logCallback ?? this.logCallback,
    );
  }
}

/// Aggregated progress and status snapshot emitted by [HlsDownloader.listen].
class HlsOverallTaskUpdate {
  const HlsOverallTaskUpdate({
    required this.downloadId,
    required this.phase,
    required this.totalSegments,
    required this.completedSegments,
    required this.failedSegments,
    required this.progress,
    this.totalExpectedFileSize,
    this.downloadedBytes,
    this.networkSpeed,
    this.timeRemaining,
    this.totalSubtitles = 0,
    this.completedSubtitles = 0,
    this.holdReason,
    this.message,
    this.latestTaskUpdate,
  });

  final String downloadId;
  final HlsDownloadPhase phase;
  final int totalSegments;
  final int completedSegments;
  final int failedSegments;
  final double progress;
  final int? totalExpectedFileSize;
  final int? downloadedBytes;
  final double? networkSpeed;
  final Duration? timeRemaining;
  final int totalSubtitles;
  final int completedSubtitles;
  final TransferHoldReason? holdReason;
  final String? message;
  final TaskUpdate? latestTaskUpdate;

  bool get isTerminal =>
      phase == HlsDownloadPhase.completed ||
      phase == HlsDownloadPhase.failed ||
      phase == HlsDownloadPhase.canceled;
}

/// Parsed playlist inspection result returned by `DownloaderHelper.resolveManifest`.
class HlsResolvedManifest {
  const HlsResolvedManifest({
    required this.originalManifestUri,
    required this.mediaPlaylistUri,
    required this.segments,
    this.isMasterPlaylist = false,
    this.isVod = true,
    this.isEncrypted = false,
    this.hasSeparateAudio = false,
    this.hasClosedCaptions = false,
    this.subtitleRenditions = const [],
    this.totalDurationSeconds = 0.0,
    this.selectedVariant,
  });

  final Uri originalManifestUri;
  final Uri mediaPlaylistUri;
  final List<HlsSegmentEntry> segments;
  final bool isMasterPlaylist;
  final bool isVod;
  final bool isEncrypted;
  final bool hasSeparateAudio;
  final bool hasClosedCaptions;
  final List<HlsMediaRendition> subtitleRenditions;
  final double totalDurationSeconds;
  final HlsVariant? selectedVariant;
}

/// Single media segment resolved from an HLS media playlist.
class HlsSegmentEntry {
  const HlsSegmentEntry({
    required this.uri,
    required this.sequenceNumber,
    this.duration = 0.0,
    this.encryptionKeyUri,
    this.encryptionIvHex,
    this.isInitializationSegment = false,
    this.byteRangeHeader,
  });

  final Uri uri;
  final int sequenceNumber;
  final double duration;
  final Uri? encryptionKeyUri;
  final String? encryptionIvHex;
  final bool isInitializationSegment;
  final String? byteRangeHeader;
}

/// Final outcome returned by [HlsDownloader.downloadToFile].
class HlsDownloadResult {
  const HlsDownloadResult({
    required this.downloadId,
    required this.finalTaskId,
    required this.manifestUrl,
    required this.resolvedMediaPlaylistUrl,
    required this.segmentDirectoryPath,
    required this.outputFilePath,
    required this.segmentCount,
    required this.failedSegmentCount,
    this.batch,
    this.playlistFilePath,
    this.outputMode = HlsOutputMode.stitchSegments,
    this.subtitles = const [],
    this.subtitleFailures = const [],
    this.attachedToContainer = false,
  });

  final String downloadId;
  final String? finalTaskId;
  final String manifestUrl;
  final String resolvedMediaPlaylistUrl;
  final String segmentDirectoryPath;

  /// Primary output file path: the combined/muxed video file in
  /// [HlsOutputMode.stitchSegments] mode, or the rewritten local `.m3u8`
  /// playlist in [HlsOutputMode.localPlaylist] mode.
  final String? outputFilePath;

  /// Path to the rewritten local `.m3u8` playlist (with attached internal and
  /// external subtitles), when present.
  final String? playlistFilePath;

  final HlsOutputMode outputMode;
  final int segmentCount;
  final int failedSegmentCount;
  final Batch? batch;

  /// All successfully downloaded internal and external subtitles attached to
  /// this video.
  final List<HlsDownloadedSubtitle> subtitles;

  /// Non-fatal subtitle failures encountered when
  /// [HlsDownloadOptions.failOnSubtitleError] is `false`.
  final List<HlsSubtitleFailure> subtitleFailures;

  /// Whether [HlsDownloadOptions.subtitleMuxer] embedded subtitles into the
  /// output media container.
  final bool attachedToContainer;

  bool get isSuccess => failedSegmentCount == 0;

  bool get hasSubtitles => subtitles.isNotEmpty;
}

/// Machine-readable error codes for [HlsDownloadException].
class HlsErrorCode {
  HlsErrorCode._();

  static const String invalidUrl = 'invalid_url';
  static const String invalidFileName = 'invalid_file_name';
  static const String invalidOptions = 'invalid_options';
  static const String playlistParseFailed = 'playlist_parse_failed';
  static const String emptyPlaylist = 'empty_playlist';
  static const String livePlaylistNotSupported = 'live_playlist_not_supported';
  static const String segmentDownloadFailed = 'segment_download_failed';
  static const String segmentMissing = 'segment_missing';
  static const String encryptionKeyFetchFailed = 'encryption_key_fetch_failed';
  static const String combineFailed = 'combine_failed';
  static const String subtitleDownloadFailed = 'subtitle_download_failed';
  static const String subtitleAttachFailed = 'subtitle_attach_failed';
  static const String storagePermissionDenied = 'storage_permission_denied';
  static const String downloadNotFound = 'download_not_found';
  static const String downloadAlreadyRunning = 'download_already_running';
  static const String downloadPaused = 'download_paused';
  static const String downloadCanceled = 'download_canceled';
  static const String unexpected = 'unexpected';
}

/// Typed exception thrown by [HlsDownloader] and helpers.
class HlsDownloadException implements Exception {
  const HlsDownloadException({
    required this.code,
    required this.message,
    this.cause,
    this.stackTrace,
  });

  final String code;
  final String message;
  final Object? cause;
  final StackTrace? stackTrace;

  @override
  String toString() => 'HlsDownloadException($code): $message';
}
