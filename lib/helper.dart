import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:background_downloader/hls.dart';
import 'package:encrypt/encrypt.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import 'types.dart';

/// Manifest parsing, resilient HTTP fetching, validation, and AES-128 segment
/// combination utilities backing [HlsDownloader].
class DownloaderHelper {
  DownloaderHelper({http.Client? httpClient})
    : _httpClient = httpClient ?? http.Client();

  final http.Client _httpClient;

  static const Set<int> _retryableStatusCodes = {
    408,
    429,
    500,
    502,
    503,
    504,
  };

  void dispose() {
    _httpClient.close();
  }

  String generateId() =>
      DateTime.now().toUtc().microsecondsSinceEpoch.toString();

  String sanitizeFileName(String fileName) {
    return fileName
        .trim()
        .replaceAll(RegExp(r'[<>:"/\\|?*]'), '')
        .replaceAll(RegExp(r'\s+'), ' ');
  }

  String buildOutputFileName(String fileName, String defaultExtension) {
    final sanitized = sanitizeFileName(fileName);
    if (sanitized.isEmpty) {
      throw const HlsDownloadException(
        code: HlsErrorCode.invalidFileName,
        message: 'fileName cannot be empty after sanitization',
      );
    }

    final existingExtension = p.extension(sanitized);
    if (existingExtension.isNotEmpty) {
      return sanitized;
    }

    final normalizedExtension = defaultExtension.trim().replaceFirst('.', '');
    if (normalizedExtension.isEmpty) {
      throw const HlsDownloadException(
        code: HlsErrorCode.invalidOptions,
        message: 'outputFileExtension cannot be empty',
      );
    }
    return '$sanitized.$normalizedExtension';
  }

  String segmentFileName(int index) =>
      '${index.toString().padLeft(6, '0')}.part';

  void validateDownloadRequest({
    required String manifestUrl,
    required String fileName,
    required HlsDownloadOptions options,
  }) {
    final parsed = Uri.tryParse(manifestUrl);
    if (parsed == null ||
        !(parsed.isScheme('http') || parsed.isScheme('https'))) {
      throw const HlsDownloadException(
        code: HlsErrorCode.invalidUrl,
        message: 'manifestUrl must be a valid http(s) URL',
      );
    }

    if (sanitizeFileName(fileName).isEmpty) {
      throw const HlsDownloadException(
        code: HlsErrorCode.invalidFileName,
        message: 'fileName cannot be empty',
      );
    }

    if (options.retryAttempts < 0) {
      throw const HlsDownloadException(
        code: HlsErrorCode.invalidOptions,
        message: 'retryAttempts cannot be negative',
      );
    }

    if (options.maxConcurrentSegments < 1 ||
        options.maxConcurrentSegments > 16) {
      throw const HlsDownloadException(
        code: HlsErrorCode.invalidOptions,
        message: 'maxConcurrentSegments must be between 1 and 16',
      );
    }

    if (options.outputFileExtension.trim().isEmpty) {
      throw const HlsDownloadException(
        code: HlsErrorCode.invalidOptions,
        message: 'outputFileExtension cannot be empty',
      );
    }

    if (options.outputDirectoryPath != null &&
        options.outputDirectoryPath!.trim().isEmpty) {
      throw const HlsDownloadException(
        code: HlsErrorCode.invalidOptions,
        message: 'outputDirectoryPath cannot be blank',
      );
    }

    if (options.customHeaders.keys.any((key) => key.trim().isEmpty)) {
      throw const HlsDownloadException(
        code: HlsErrorCode.invalidOptions,
        message: 'customHeaders cannot contain blank keys',
      );
    }

    for (final subtitle in options.externalSubtitles) {
      final subUri = Uri.tryParse(subtitle.url);
      if (subUri == null ||
          !(subUri.isScheme('http') || subUri.isScheme('https'))) {
        throw HlsDownloadException(
          code: HlsErrorCode.invalidUrl,
          message:
              'External subtitle URL must be a valid http(s) URL: ${subtitle.url}',
        );
      }
      final subHeaders = subtitle.headers;
      if (subHeaders != null &&
          subHeaders.keys.any((key) => key.trim().isEmpty)) {
        throw const HlsDownloadException(
          code: HlsErrorCode.invalidOptions,
          message: 'External subtitle headers cannot contain blank keys',
        );
      }
    }
  }

  /// Resolves an HLS manifest (master or media playlist) using
  /// `background_downloader`'s RFC 8216 [M3u8Parser], with retry/backoff for
  /// transient HTTP errors and a lenient fallback line parser for malformed
  /// playlists.
  Future<HlsResolvedManifest> resolveManifest({
    required String manifestUrl,
    required Map<String, String> customHeaders,
    required HlsVariantSelection variantSelection,
    int? targetBandwidth,
    String? preferredAudioLanguage,
    HlsSubtitleSelection subtitleSelection = HlsSubtitleSelection.all,
    List<String>? subtitleLanguages,
    int maxRetries = 3,
    Duration requestTimeout = const Duration(seconds: 20),
  }) async {
    final rootUri = Uri.parse(manifestUrl);
    return _resolveMediaPlaylist(
      originalUri: rootUri,
      currentUri: rootUri,
      customHeaders: customHeaders,
      variantSelection: variantSelection,
      targetBandwidth: targetBandwidth,
      preferredAudioLanguage: preferredAudioLanguage,
      subtitleSelection: subtitleSelection,
      subtitleLanguages: subtitleLanguages,
      maxRetries: maxRetries,
      requestTimeout: requestTimeout,
      depth: 0,
      isFromMaster: false,
      hasSeparateAudio: false,
      hasClosedCaptions: false,
      selectedVariant: null,
      subtitleRenditions: const [],
    );
  }

  Future<HlsResolvedManifest> _resolveMediaPlaylist({
    required Uri originalUri,
    required Uri currentUri,
    required Map<String, String> customHeaders,
    required HlsVariantSelection variantSelection,
    required int? targetBandwidth,
    required String? preferredAudioLanguage,
    required HlsSubtitleSelection subtitleSelection,
    required List<String>? subtitleLanguages,
    required int maxRetries,
    required Duration requestTimeout,
    required int depth,
    required bool isFromMaster,
    required bool hasSeparateAudio,
    required bool hasClosedCaptions,
    required HlsVariant? selectedVariant,
    required List<HlsMediaRendition> subtitleRenditions,
  }) async {
    if (depth > 5) {
      throw const HlsDownloadException(
        code: HlsErrorCode.playlistParseFailed,
        message: 'Exceeded maximum playlist nesting while resolving variants',
      );
    }

    final response = await _getWithRetry(
      currentUri,
      headers: customHeaders,
      maxRetries: maxRetries,
      timeout: requestTimeout,
      errorCode: HlsErrorCode.playlistParseFailed,
      label: 'playlist',
    );

    final content = utf8.decode(response.bodyBytes, allowMalformed: true);
    M3u8Playlist? parsed;
    try {
      parsed = M3u8Parser.parse(content, currentUri);
    } on FormatException {
      parsed = null;
    }

    if (parsed is M3u8MasterPlaylist) {
      if (parsed.variants.isEmpty) {
        throw const HlsDownloadException(
          code: HlsErrorCode.emptyPlaylist,
          message: 'Master playlist does not contain any variants',
        );
      }

      final chosenVariant = M3u8Parser.selectVariant(
        parsed,
        selection: variantSelection,
        targetBandwidth: targetBandwidth,
      );
      final chosenAudio = M3u8Parser.selectAudioRendition(
        parsed,
        chosenVariant,
        preferredLanguage: preferredAudioLanguage,
      );
      final separateAudio =
          chosenAudio != null &&
          chosenAudio.uri != null &&
          chosenAudio.uri != chosenVariant.uri;

      final effectiveAudioLang =
          chosenAudio?.language ??
          chosenAudio?.assocLanguage ??
          preferredAudioLanguage;
      final chosenSubtitles = M3u8Parser.selectSubtitleRenditions(
        parsed,
        chosenVariant,
        selection: subtitleSelection,
        languages: subtitleLanguages,
        preferredAudioLanguage: effectiveAudioLang,
      );
      final closedCaptions = M3u8Parser.selectClosedCaptionsRenditions(
        parsed,
        chosenVariant,
      );

      return _resolveMediaPlaylist(
        originalUri: originalUri,
        currentUri: chosenVariant.uri,
        customHeaders: customHeaders,
        variantSelection: variantSelection,
        targetBandwidth: targetBandwidth,
        preferredAudioLanguage: preferredAudioLanguage,
        subtitleSelection: subtitleSelection,
        subtitleLanguages: subtitleLanguages,
        maxRetries: maxRetries,
        requestTimeout: requestTimeout,
        depth: depth + 1,
        isFromMaster: true,
        hasSeparateAudio: separateAudio,
        hasClosedCaptions: closedCaptions.isNotEmpty,
        selectedVariant: chosenVariant,
        subtitleRenditions: chosenSubtitles,
      );
    }

    if (parsed is M3u8MediaPlaylist) {
      final segments = _extractSegmentsFromMediaPlaylist(parsed);
      if (segments.isNotEmpty) {
        final isEncrypted = segments.any(
          (segment) => segment.encryptionKeyUri != null,
        );
        final totalDuration = parsed.segments.fold<double>(
          0.0,
          (sum, segment) => sum + segment.duration,
        );
        return HlsResolvedManifest(
          originalManifestUri: originalUri,
          mediaPlaylistUri: currentUri,
          segments: segments,
          isMasterPlaylist: isFromMaster,
          isVod: parsed.isVod,
          isEncrypted: isEncrypted,
          hasSeparateAudio: hasSeparateAudio,
          hasClosedCaptions: hasClosedCaptions,
          subtitleRenditions: subtitleRenditions,
          totalDurationSeconds: totalDuration,
          selectedVariant: selectedVariant,
        );
      }
    }

    final fallbackSegments = _extractSegmentsFallback(content, currentUri);
    if (fallbackSegments.isEmpty) {
      throw const HlsDownloadException(
        code: HlsErrorCode.emptyPlaylist,
        message: 'No downloadable segments were found in playlist',
      );
    }

    final isEncrypted = fallbackSegments.any(
      (segment) => segment.encryptionKeyUri != null,
    );
    final totalDuration = fallbackSegments.fold<double>(
      0.0,
      (sum, segment) => sum + segment.duration,
    );
    final isVod =
        content.contains('#EXT-X-ENDLIST') ||
        content.toUpperCase().contains('#EXT-X-PLAYLIST-TYPE:VOD');

    return HlsResolvedManifest(
      originalManifestUri: originalUri,
      mediaPlaylistUri: currentUri,
      segments: fallbackSegments,
      isMasterPlaylist: isFromMaster,
      isVod: isVod,
      isEncrypted: isEncrypted,
      hasSeparateAudio: hasSeparateAudio,
      hasClosedCaptions: hasClosedCaptions,
      subtitleRenditions: subtitleRenditions,
      totalDurationSeconds: totalDuration,
      selectedVariant: selectedVariant,
    );
  }

  /// Parses a rewritten local media playlist produced by `HlsDownloadTask` into
  /// ordered local segment entries (including local key file URIs when present).
  Future<List<HlsSegmentEntry>> parseLocalMediaPlaylist(
    String localPlaylistPath,
  ) async {
    final file = File(localPlaylistPath);
    if (!await file.exists()) {
      throw HlsDownloadException(
        code: HlsErrorCode.playlistParseFailed,
        message: 'Local media playlist not found: $localPlaylistPath',
      );
    }
    final content = await file.readAsString();
    final baseUri = Uri.file(localPlaylistPath);
    try {
      final parsed = M3u8Parser.parse(content, baseUri);
      if (parsed is M3u8MediaPlaylist) {
        final segments = _extractSegmentsFromMediaPlaylist(parsed);
        if (segments.isNotEmpty) {
          return segments;
        }
      }
    } on FormatException {
      // Fall through to lenient parser.
    }
    return _extractSegmentsFallback(content, baseUri);
  }

  List<HlsSegmentEntry> _extractSegmentsFromMediaPlaylist(
    M3u8MediaPlaylist playlist,
  ) {
    final entries = <HlsSegmentEntry>[];
    final emittedInitUris = <String>{};

    for (final segment in playlist.segments) {
      final initMap = segment.initMap;
      if (initMap != null) {
        final initUriString = initMap.uri.toString();
        if (emittedInitUris.add(initUriString)) {
          entries.add(
            HlsSegmentEntry(
              uri: initMap.uri,
              sequenceNumber: segment.sequence,
              isInitializationSegment: true,
              byteRangeHeader: initMap.byteRange?.toRangeHeader(
                initMap.byteRange!.resolveStart(0),
              ),
            ),
          );
        }
      }

      final key = segment.key;
      final isEncrypted =
          key != null &&
          key.uri != null &&
          key.method.toUpperCase() != 'NONE';
      entries.add(
        HlsSegmentEntry(
          uri: segment.uri,
          sequenceNumber: segment.sequence,
          duration: segment.duration,
          encryptionKeyUri: isEncrypted ? key.uri : null,
          encryptionIvHex: isEncrypted ? key.iv : null,
          byteRangeHeader: segment.byteRange?.toRangeHeader(
            segment.byteRange!.resolveStart(0),
          ),
        ),
      );
    }

    return entries;
  }

  List<HlsSegmentEntry> _extractSegmentsFallback(
    String content,
    Uri playlistUri,
  ) {
    final entries = <HlsSegmentEntry>[];
    String? currentKeyUri;
    String? currentIvHex;
    var pendingDuration = 0.0;
    var sequenceNumber = 0;

    for (final rawLine in const LineSplitter().convert(content)) {
      final line = rawLine.trim();
      if (line.isEmpty) {
        continue;
      }

      if (line.startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
        final value = line.substring('#EXT-X-MEDIA-SEQUENCE:'.length).trim();
        final parsed = int.tryParse(value);
        if (parsed != null) {
          sequenceNumber = parsed;
        }
        continue;
      }

      if (line.startsWith('#EXTINF:')) {
        final payload = line.substring('#EXTINF:'.length);
        final commaIdx = payload.indexOf(',');
        final durStr = commaIdx == -1 ? payload : payload.substring(0, commaIdx);
        pendingDuration = double.tryParse(durStr.trim()) ?? 0.0;
        continue;
      }

      if (line.startsWith('#EXT-X-KEY:')) {
        final attributes = M3u8Parser.parseAttributes(
          line.substring('#EXT-X-KEY:'.length),
        );
        final method = attributes['METHOD']?.toUpperCase();
        if (method == 'NONE') {
          currentKeyUri = null;
          currentIvHex = null;
        } else {
          final keyUri = attributes['URI'];
          currentKeyUri = keyUri == null
              ? null
              : playlistUri.resolve(keyUri).toString();
          currentIvHex = attributes['IV'];
        }
        continue;
      }

      if (line.startsWith('#')) {
        continue;
      }

      entries.add(
        HlsSegmentEntry(
          uri: playlistUri.resolve(line),
          sequenceNumber: sequenceNumber,
          duration: pendingDuration,
          encryptionKeyUri: currentKeyUri == null
              ? null
              : Uri.parse(currentKeyUri),
          encryptionIvHex: currentIvHex,
        ),
      );
      pendingDuration = 0.0;
      sequenceNumber++;
    }

    return entries;
  }

  /// Fetches a remote resource with exponential backoff and jitter for
  /// transient failures.
  Future<http.Response> fetchWithRetry(
    Uri uri, {
    Map<String, String> headers = const {},
    int maxRetries = 3,
    Duration timeout = const Duration(seconds: 20),
    String errorCode = HlsErrorCode.unexpected,
    String label = 'resource',
  }) => _getWithRetry(
    uri,
    headers: headers,
    maxRetries: maxRetries,
    timeout: timeout,
    errorCode: errorCode,
    label: label,
  );

  Future<http.Response> _getWithRetry(
    Uri uri, {
    required Map<String, String> headers,
    required int maxRetries,
    required Duration timeout,
    required String errorCode,
    required String label,
  }) async {
    final attempts = maxRetries.clamp(0, 10) + 1;
    Object? lastError;
    StackTrace? lastStackTrace;
    final rng = math.Random();

    for (var attempt = 1; attempt <= attempts; attempt++) {
      try {
        final response = await _httpClient
            .get(uri, headers: headers)
            .timeout(timeout);
        if (response.statusCode >= 200 && response.statusCode < 300) {
          return response;
        }
        final isRetryable = _retryableStatusCodes.contains(response.statusCode);
        if (!isRetryable || attempt == attempts) {
          throw HlsDownloadException(
            code: errorCode,
            message:
                'Failed to fetch $label: HTTP ${response.statusCode} for $uri',
          );
        }
        lastError = 'HTTP ${response.statusCode}';
      } on HlsDownloadException {
        rethrow;
      } catch (error, stackTrace) {
        lastError = error;
        lastStackTrace = stackTrace;
        if (attempt == attempts) {
          throw HlsDownloadException(
            code: errorCode,
            message: 'Failed to fetch $label for $uri',
            cause: error,
            stackTrace: stackTrace,
          );
        }
      }

      final baseMs = 300 * (1 << (attempt - 1));
      final jitterMs = rng.nextInt(150);
      await Future<void>.delayed(
        Duration(milliseconds: math.min(baseMs, 5000) + jitterMs),
      );
    }

    throw HlsDownloadException(
      code: errorCode,
      message: 'Failed to fetch $label for $uri',
      cause: lastError,
      stackTrace: lastStackTrace,
    );
  }

  /// Combines downloaded segments (decrypting AES-128 when needed) into
  /// [outputFilePath] using an atomic `.part` -> rename write.
  ///
  /// Segments can be supplied either via [segmentPaths] (matching [segments]
  /// 1:1) or resolved from `segmentDirectoryPath/segmentFileName(i + 1)` or
  /// `file://` URIs inside [segments].
  Future<void> combineSegmentsToFile({
    required List<HlsSegmentEntry> segments,
    required String segmentDirectoryPath,
    required String outputFilePath,
    required Map<String, String> customHeaders,
    List<String>? segmentPaths,
    int maxRetries = 3,
  }) async {
    if (segments.isEmpty) {
      throw const HlsDownloadException(
        code: HlsErrorCode.emptyPlaylist,
        message: 'No segments to combine',
      );
    }

    final encryptionKeys = await _loadOrFetchEncryptionKeys(
      segments: segments,
      customHeaders: customHeaders,
      maxRetries: maxRetries,
    );

    final outputFile = File(outputFilePath);
    if (!await outputFile.parent.exists()) {
      await outputFile.parent.create(recursive: true);
    }

    final tempFile = File('$outputFilePath.part');
    final sink = tempFile.openWrite(mode: FileMode.write);
    var completedWrite = false;
    try {
      for (var i = 0; i < segments.length; i++) {
        final segment = segments[i];
        final segmentPath = _resolveSegmentPath(
          segment: segment,
          index: i,
          segmentDirectoryPath: segmentDirectoryPath,
          segmentPaths: segmentPaths,
        );
        final segmentFile = File(segmentPath);
        if (!await segmentFile.exists()) {
          throw HlsDownloadException(
            code: HlsErrorCode.segmentMissing,
            message: 'Missing downloaded segment: $segmentPath',
          );
        }

        final keyUriString = segment.encryptionKeyUri?.toString();
        if (keyUriString != null) {
          final keyBytes = encryptionKeys[keyUriString];
          if (keyBytes == null) {
            throw HlsDownloadException(
              code: HlsErrorCode.encryptionKeyFetchFailed,
              message: 'Missing encryption key bytes for $keyUriString',
            );
          }
          final encryptedBytes = await segmentFile.readAsBytes();
          final decrypted = _decryptSegment(
            encryptedBytes: encryptedBytes,
            keyBytes: keyBytes,
            sequenceNumber: segment.sequenceNumber,
            ivHex: segment.encryptionIvHex,
          );
          sink.add(decrypted);
        } else {
          await sink.addStream(segmentFile.openRead());
        }
      }
      await sink.flush();
      completedWrite = true;
    } on HlsDownloadException {
      rethrow;
    } catch (error, stackTrace) {
      throw HlsDownloadException(
        code: HlsErrorCode.combineFailed,
        message: 'Failed while combining segments',
        cause: error,
        stackTrace: stackTrace,
      );
    } finally {
      await sink.close();
      if (!completedWrite && await tempFile.exists()) {
        try {
          await tempFile.delete();
        } catch (_) {
          // Intentionally ignored.
        }
      }
    }

    if (await outputFile.exists()) {
      await outputFile.delete();
    }
    await tempFile.rename(outputFile.path);
  }

  String _resolveSegmentPath({
    required HlsSegmentEntry segment,
    required int index,
    required String segmentDirectoryPath,
    required List<String>? segmentPaths,
  }) {
    if (segmentPaths != null && index < segmentPaths.length) {
      return segmentPaths[index];
    }
    if (segment.uri.scheme == 'file') {
      return segment.uri.toFilePath();
    }
    return p.join(segmentDirectoryPath, segmentFileName(index + 1));
  }

  Future<Map<String, Uint8List>> _loadOrFetchEncryptionKeys({
    required List<HlsSegmentEntry> segments,
    required Map<String, String> customHeaders,
    required int maxRetries,
  }) async {
    final keys = <String, Uint8List>{};
    final keyUris = segments
        .map((entry) => entry.encryptionKeyUri)
        .whereType<Uri>()
        .toSet();

    for (final keyUri in keyUris) {
      final keyUriStr = keyUri.toString();
      if (keyUri.scheme == 'file') {
        final keyFile = File(keyUri.toFilePath());
        if (!await keyFile.exists()) {
          throw HlsDownloadException(
            code: HlsErrorCode.encryptionKeyFetchFailed,
            message: 'Missing local encryption key file: ${keyFile.path}',
          );
        }
        keys[keyUriStr] = await keyFile.readAsBytes();
        continue;
      }

      final response = await _getWithRetry(
        keyUri,
        headers: customHeaders,
        maxRetries: maxRetries,
        timeout: const Duration(seconds: 20),
        errorCode: HlsErrorCode.encryptionKeyFetchFailed,
        label: 'encryption key',
      );
      keys[keyUriStr] = response.bodyBytes;
    }
    return keys;
  }

  Uint8List _decryptSegment({
    required Uint8List encryptedBytes,
    required Uint8List keyBytes,
    required int sequenceNumber,
    required String? ivHex,
  }) {
    if (keyBytes.length != 16 &&
        keyBytes.length != 24 &&
        keyBytes.length != 32) {
      throw HlsDownloadException(
        code: HlsErrorCode.combineFailed,
        message: 'Unsupported AES key length: ${keyBytes.length} bytes',
      );
    }

    final ivBytes = _resolveIvBytes(
      ivHex: ivHex,
      sequenceNumber: sequenceNumber,
    );

    try {
      final encrypter = Encrypter(
        AES(Key(keyBytes), mode: AESMode.cbc, padding: null),
      );
      return Uint8List.fromList(
        encrypter.decryptBytes(Encrypted(encryptedBytes), iv: IV(ivBytes)),
      );
    } catch (_) {
      final encrypter = Encrypter(AES(Key(keyBytes), mode: AESMode.cbc));
      return Uint8List.fromList(
        encrypter.decryptBytes(Encrypted(encryptedBytes), iv: IV(ivBytes)),
      );
    }
  }

  Uint8List _resolveIvBytes({
    required String? ivHex,
    required int sequenceNumber,
  }) {
    if (ivHex == null || ivHex.isEmpty) {
      final iv = Uint8List(16);
      final data = ByteData.sublistView(iv);
      data.setUint64(8, sequenceNumber);
      return iv;
    }

    var normalized = ivHex.trim();
    if (normalized.startsWith('0x') || normalized.startsWith('0X')) {
      normalized = normalized.substring(2);
    }

    final rawBytes = _decodeHex(normalized);
    if (rawBytes.length == 16) {
      return rawBytes;
    }
    if (rawBytes.length > 16) {
      return Uint8List.fromList(rawBytes.sublist(rawBytes.length - 16));
    }

    final padded = Uint8List(16);
    padded.setRange(16 - rawBytes.length, 16, rawBytes);
    return padded;
  }

  Uint8List _decodeHex(String hex) {
    var normalized = hex;
    if (normalized.length.isOdd) {
      normalized = '0$normalized';
    }
    final bytes = Uint8List(normalized.length ~/ 2);
    for (var i = 0; i < bytes.length; i++) {
      final start = i * 2;
      final value = normalized.substring(start, start + 2);
      bytes[i] = int.parse(value, radix: 16);
    }
    return bytes;
  }
}
