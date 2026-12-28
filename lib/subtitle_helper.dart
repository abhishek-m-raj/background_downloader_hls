import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/hls.dart';
import 'package:path/path.dart' as p;

import 'types.dart';

/// Utilities for detecting, converting, merging, extracting, and attaching
/// internal and external subtitle tracks to HLS downloads.
class SubtitleHelper {
  const SubtitleHelper._();

  static final RegExp _srtTimingPattern = RegExp(
    r'(\d{1,2}):(\d{2}):(\d{2}),(\d{3})\s*-->\s*(\d{1,2}):(\d{2}):(\d{2}),(\d{3})',
  );

  static final RegExp _shortSrtTimingPattern = RegExp(
    r'(\d{2}:\d{2}),(\d{3})\s*-->\s*(\d{2}:\d{2}),(\d{3})',
  );

  static final RegExp _vttTimingPattern = RegExp(
    r'(\d{1,2}):(\d{2}):(\d{2})\.(\d{3})\s*-->\s*(\d{1,2}):(\d{2}):(\d{2})\.(\d{3})',
  );

  static final RegExp _shortVttTimingPattern = RegExp(
    r'(\d{2}):(\d{2})\.(\d{3})\s*-->\s*(\d{2}):(\d{2})\.(\d{3})',
  );

  static final RegExp _ssaOverrideTagPattern = RegExp(r'\{\\[^}]*\}');

  static final RegExp _htmlErrorPattern = RegExp(
    r'^\s*(<!doctype\s+html|<html\b|<head\b|<body\b)',
    caseSensitive: false,
  );

  static final RegExp _mpegTsPattern = RegExp(r'MPEGTS:(\d+)');
  static final RegExp _localMapPattern = RegExp(
    r'LOCAL:(\d{1,2}:\d{2}:\d{2}\.\d{3})',
  );

  /// Detects a subtitle's format from its URL path (and optional body sniffing).
  static HlsSubtitleFormat detectFormat(String url, {String? content}) {
    final uri = Uri.tryParse(url);
    final ext = p.posix.extension(uri?.path ?? url).toLowerCase();
    switch (ext) {
      case '.vtt':
      case '.webvtt':
        return HlsSubtitleFormat.vtt;
      case '.srt':
        return HlsSubtitleFormat.srt;
      case '.m3u8':
      case '.m3u':
        return HlsSubtitleFormat.hlsPlaylist;
      case '.ass':
        return HlsSubtitleFormat.ass;
      case '.ssa':
        return HlsSubtitleFormat.ssa;
      case '.ttml':
      case '.dfxp':
      case '.xml':
        return HlsSubtitleFormat.ttml;
    }

    if (content != null) {
      final trimmed = _stripBom(content).trimLeft();
      if (trimmed.startsWith('#EXTM3U')) {
        return HlsSubtitleFormat.hlsPlaylist;
      }
      if (trimmed.startsWith('WEBVTT')) {
        return HlsSubtitleFormat.vtt;
      }
      if (trimmed.contains('-->') && _srtTimingPattern.hasMatch(trimmed)) {
        return HlsSubtitleFormat.srt;
      }
      if (trimmed.startsWith('[Script Info]')) {
        return HlsSubtitleFormat.ass;
      }
      if (trimmed.startsWith('<?xml') || trimmed.startsWith('<tt')) {
        return HlsSubtitleFormat.ttml;
      }
    }

    return HlsSubtitleFormat.unknown;
  }

  /// Returns a file extension suited for saving a subtitle of [format].
  static String extensionForFormat(HlsSubtitleFormat format) =>
      switch (format) {
        HlsSubtitleFormat.vtt => 'vtt',
        HlsSubtitleFormat.srt => 'srt',
        HlsSubtitleFormat.hlsPlaylist => 'm3u8',
        HlsSubtitleFormat.ass => 'ass',
        HlsSubtitleFormat.ssa => 'ssa',
        HlsSubtitleFormat.ttml => 'ttml',
        HlsSubtitleFormat.unknown => 'sub',
      };

  /// Normalizes a BCP-47 language tag (`en_US` -> `en-us`).
  static String normalizeLanguage(String? language) {
    final normalized = (language ?? '')
        .trim()
        .toLowerCase()
        .replaceAll('_', '-');
    return normalized.isEmpty ? 'und' : normalized;
  }

  /// Returns the primary subtag of a language tag (`en-us` -> `en`).
  static String primaryLanguageSubtag(String language) {
    final normalized = normalizeLanguage(language);
    final dashIndex = normalized.indexOf('-');
    return dashIndex == -1 ? normalized : normalized.substring(0, dashIndex);
  }

  /// Returns true if [candidate] matches [target] by exact tag or primary
  /// language subtag.
  static bool languageMatches(String candidate, String target) {
    final normCandidate = normalizeLanguage(candidate);
    final normTarget = normalizeLanguage(target);
    if (normCandidate == normTarget) {
      return true;
    }
    return primaryLanguageSubtag(normCandidate) ==
        primaryLanguageSubtag(normTarget);
  }

  /// Sanitizes a subtitle label/language fragment for safe filenames.
  static String sanitizeTag(String input, {String fallback = 'sub'}) {
    final cleaned = input
        .trim()
        .replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_')
        .replaceAll(RegExp(r'_+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    return cleaned.isEmpty ? fallback : cleaned;
  }

  /// Validates that downloaded subtitle [content] is non-empty and not an HTML
  /// error/login page masquerading as a subtitle file.
  ///
  /// Returns an error message describing the problem, or `null` if valid.
  static String? validateSubtitleContent(
    String content,
    HlsSubtitleFormat format,
  ) {
    final trimmed = _stripBom(content).trim();
    if (trimmed.isEmpty) {
      return 'Downloaded subtitle content is empty';
    }

    if (format != HlsSubtitleFormat.ttml &&
        _htmlErrorPattern.hasMatch(trimmed)) {
      return 'Downloaded subtitle response appears to be HTML rather than subtitle data';
    }

    if (format == HlsSubtitleFormat.vtt) {
      if (!trimmed.startsWith('WEBVTT') && !trimmed.contains('-->')) {
        return 'Downloaded WebVTT subtitle is missing WEBVTT header and cue timings';
      }
    } else if (format == HlsSubtitleFormat.srt) {
      if (!trimmed.contains('-->')) {
        return 'Downloaded SRT subtitle is missing cue timings';
      }
    }

    return null;
  }

  /// Converts SubRip (`.srt`) content to valid WebVTT (`.vtt`) content.
  static String srtToVtt(String srtContent) {
    final normalized = _normalizeNewlines(_stripBom(srtContent));
    final trimmed = normalized.trim();
    if (trimmed.isEmpty) {
      return 'WEBVTT\n';
    }
    if (trimmed.startsWith('WEBVTT')) {
      return '$trimmed\n';
    }

    final blocks = trimmed.split(RegExp(r'\n{2,}'));
    final buffer = StringBuffer('WEBVTT\n\n');
    var wroteCue = false;

    for (final rawBlock in blocks) {
      final lines = rawBlock
          .split('\n')
          .map((line) => line.trimRight())
          .where((line) => line.isNotEmpty)
          .toList();
      if (lines.isEmpty) {
        continue;
      }

      // Skip standalone numeric SRT cue index line if followed by a timing line.
      var startIndex = 0;
      if (lines.length >= 2 &&
          RegExp(r'^\d+$').hasMatch(lines[0].trim()) &&
          lines[1].contains('-->')) {
        startIndex = 1;
      }

      final cueLines = lines.sublist(startIndex);
      if (cueLines.isEmpty) {
        continue;
      }

      cueLines[0] = _convertSrtTimingLineToVtt(cueLines[0]);
      for (var i = 1; i < cueLines.length; i++) {
        cueLines[i] = cueLines[i].replaceAll(_ssaOverrideTagPattern, '');
      }
      if (wroteCue) {
        buffer.writeln();
      }
      for (final line in cueLines) {
        buffer.writeln(line);
      }
      wroteCue = true;
    }

    return buffer.toString();
  }

  static String _convertSrtTimingLineToVtt(String line) {
    if (_srtTimingPattern.hasMatch(line)) {
      return line.replaceAllMapped(
        _srtTimingPattern,
        (m) =>
            '${m.group(1)!.padLeft(2, '0')}:${m.group(2)}:${m.group(3)}.${m.group(4)} '
            '--> '
            '${m.group(5)!.padLeft(2, '0')}:${m.group(6)}:${m.group(7)}.${m.group(8)}',
      );
    }
    if (_shortSrtTimingPattern.hasMatch(line)) {
      return line.replaceAllMapped(
        _shortSrtTimingPattern,
        (m) =>
            '00:${m.group(1)}.${m.group(2)} --> 00:${m.group(3)}.${m.group(4)}',
      );
    }
    if (_vttTimingPattern.hasMatch(line)) {
      return line.replaceAllMapped(
        _vttTimingPattern,
        (m) =>
            '${m.group(1)!.padLeft(2, '0')}:${m.group(2)}:${m.group(3)}.${m.group(4)} '
            '--> '
            '${m.group(5)!.padLeft(2, '0')}:${m.group(6)}:${m.group(7)}.${m.group(8)}',
      );
    }
    return line;
  }

  /// Merges multiple WebVTT segment bodies into a single standalone WebVTT file,
  /// stripping duplicate `WEBVTT`/`X-TIMESTAMP-MAP` headers, adjusting cue
  /// timestamps when `X-TIMESTAMP-MAP` resets per segment, and deduplicating
  /// consecutive identical cues across segment boundaries.
  static String mergeVttSegments(List<String> segments) {
    final buffer = StringBuffer('WEBVTT\n\n');
    String? lastCueBlock;
    var wroteCue = false;

    int? baseMpegTs;
    int? baseLocalMs;
    int? lastCueEndMs;

    for (final rawSegment in segments) {
      final normalized = _normalizeNewlines(_stripBom(rawSegment)).trim();
      if (normalized.isEmpty) {
        continue;
      }

      int? segMpegTs;
      int? segLocalMs;
      final headerBlocks = normalized.split(RegExp(r'\n{2,}'));
      for (final rawBlock in headerBlocks) {
        final block = rawBlock.trim();
        if (block.startsWith('WEBVTT') || block.startsWith('X-TIMESTAMP-MAP')) {
          final mpegMatch = _mpegTsPattern.firstMatch(block);
          if (mpegMatch != null) {
            segMpegTs ??= int.tryParse(mpegMatch.group(1)!);
          }
          final localMatch = _localMapPattern.firstMatch(block);
          if (localMatch != null) {
            segLocalMs ??= _parseTimestampMs(localMatch.group(1)!);
          }
        }
      }

      if (baseMpegTs == null && segMpegTs != null) {
        baseMpegTs = segMpegTs;
        baseLocalMs = segLocalMs ?? 0;
      }

      // Compute potential offset only when MPEGTS actually advanced relative to
      // the first segment AND the first cue timestamp reset below the previous
      // segment's end time.
      var segmentOffsetMs = 0;
      if (baseMpegTs != null &&
          segMpegTs != null &&
          segMpegTs != baseMpegTs) {
        final candidateOffsetMs =
            ((segMpegTs - baseMpegTs) / 90.0).round() -
            ((segLocalMs ?? 0) - (baseLocalMs ?? 0));
        if (candidateOffsetMs > 0 && lastCueEndMs != null) {
          final firstCueStartMs = _findFirstCueStartMs(headerBlocks);
          if (firstCueStartMs != null && firstCueStartMs < lastCueEndMs) {
            segmentOffsetMs = candidateOffsetMs;
          }
        }
      }

      for (final rawBlock in headerBlocks) {
        final block = rawBlock.trim();
        if (block.isEmpty) {
          continue;
        }
        if (block.startsWith('WEBVTT')) {
          continue;
        }
        if (block.startsWith('X-TIMESTAMP-MAP')) {
          continue;
        }

        final adjustedBlock = segmentOffsetMs > 0
            ? _shiftCueBlockTimestamps(block, segmentOffsetMs)
            : block;

        final cueEndMs = _findCueEndMs(adjustedBlock);
        if (cueEndMs != null &&
            (lastCueEndMs == null || cueEndMs > lastCueEndMs)) {
          lastCueEndMs = cueEndMs;
        }

        if (adjustedBlock == lastCueBlock) {
          continue;
        }
        lastCueBlock = adjustedBlock;
        if (wroteCue) {
          buffer.writeln();
        }
        buffer.writeln(adjustedBlock);
        wroteCue = true;
      }
    }

    return buffer.toString();
  }

  static int? _findFirstCueStartMs(List<String> blocks) {
    for (final rawBlock in blocks) {
      final block = rawBlock.trim();
      if (block.startsWith('WEBVTT') ||
          block.startsWith('X-TIMESTAMP-MAP') ||
          block.startsWith('NOTE')) {
        continue;
      }
      final full = _vttTimingPattern.firstMatch(block);
      if (full != null) {
        return _parsePartsMs(
          int.parse(full.group(1)!),
          int.parse(full.group(2)!),
          int.parse(full.group(3)!),
          int.parse(full.group(4)!),
        );
      }
      final short = _shortVttTimingPattern.firstMatch(block);
      if (short != null) {
        return _parsePartsMs(
          0,
          int.parse(short.group(1)!),
          int.parse(short.group(2)!),
          int.parse(short.group(3)!),
        );
      }
    }
    return null;
  }

  static int? _findCueEndMs(String block) {
    final full = _vttTimingPattern.firstMatch(block);
    if (full != null) {
      return _parsePartsMs(
        int.parse(full.group(5)!),
        int.parse(full.group(6)!),
        int.parse(full.group(7)!),
        int.parse(full.group(8)!),
      );
    }
    final short = _shortVttTimingPattern.firstMatch(block);
    if (short != null) {
      return _parsePartsMs(
        0,
        int.parse(short.group(4)!),
        int.parse(short.group(5)!),
        int.parse(short.group(6)!),
      );
    }
    return null;
  }

  static String _shiftCueBlockTimestamps(String block, int offsetMs) {
    final lines = block.split('\n');
    for (var i = 0; i < lines.length; i++) {
      if (!lines[i].contains('-->')) {
        continue;
      }
      if (_vttTimingPattern.hasMatch(lines[i])) {
        lines[i] = lines[i].replaceAllMapped(_vttTimingPattern, (m) {
          final start =
              _parsePartsMs(
                int.parse(m.group(1)!),
                int.parse(m.group(2)!),
                int.parse(m.group(3)!),
                int.parse(m.group(4)!),
              ) +
              offsetMs;
          final end =
              _parsePartsMs(
                int.parse(m.group(5)!),
                int.parse(m.group(6)!),
                int.parse(m.group(7)!),
                int.parse(m.group(8)!),
              ) +
              offsetMs;
          return '${_formatTimestampMs(start)} --> ${_formatTimestampMs(end)}';
        });
      } else if (_shortVttTimingPattern.hasMatch(lines[i])) {
        lines[i] = lines[i].replaceAllMapped(_shortVttTimingPattern, (m) {
          final start =
              _parsePartsMs(
                0,
                int.parse(m.group(1)!),
                int.parse(m.group(2)!),
                int.parse(m.group(3)!),
              ) +
              offsetMs;
          final end =
              _parsePartsMs(
                0,
                int.parse(m.group(4)!),
                int.parse(m.group(5)!),
                int.parse(m.group(6)!),
              ) +
              offsetMs;
          return '${_formatTimestampMs(start)} --> ${_formatTimestampMs(end)}';
        });
      }
      break;
    }
    return lines.join('\n');
  }

  static int? _parseTimestampMs(String ts) {
    final match = RegExp(r'^(\d{1,2}):(\d{2}):(\d{2})\.(\d{3})$').firstMatch(ts);
    if (match == null) {
      return null;
    }
    return _parsePartsMs(
      int.parse(match.group(1)!),
      int.parse(match.group(2)!),
      int.parse(match.group(3)!),
      int.parse(match.group(4)!),
    );
  }

  static int _parsePartsMs(int hours, int minutes, int seconds, int millis) =>
      (((hours * 60) + minutes) * 60 + seconds) * 1000 + millis;

  static String _formatTimestampMs(int totalMs) {
    final clamped = totalMs < 0 ? 0 : totalMs;
    final hours = clamped ~/ 3600000;
    final minutes = (clamped % 3600000) ~/ 60000;
    final seconds = (clamped % 60000) ~/ 1000;
    final millis = clamped % 1000;
    return '${hours.toString().padLeft(2, '0')}:'
        '${minutes.toString().padLeft(2, '0')}:'
        '${seconds.toString().padLeft(2, '0')}.'
        '${millis.toString().padLeft(3, '0')}';
  }

  /// Builds a VOD HLS WebVTT media playlist referencing a single local `.vtt`
  /// file so HLS players can select it alongside video/audio renditions.
  static String buildSingleFileVttPlaylist({
    required String vttFileName,
    double durationSeconds = 0.0,
  }) {
    final effectiveDuration = durationSeconds > 0 ? durationSeconds : 36000.0;
    final targetDuration = effectiveDuration.ceil().clamp(1, 86400);
    final durationLabel = effectiveDuration.toStringAsFixed(3);
    return (StringBuffer()
          ..writeln('#EXTM3U')
          ..writeln('#EXT-X-VERSION:3')
          ..writeln('#EXT-X-TARGETDURATION:$targetDuration')
          ..writeln('#EXT-X-MEDIA-SEQUENCE:0')
          ..writeln('#EXT-X-PLAYLIST-TYPE:VOD')
          ..writeln('#EXTINF:$durationLabel,')
          ..writeln(vttFileName)
          ..writeln('#EXT-X-ENDLIST'))
        .toString();
  }

  /// Extracts local internal subtitle renditions from a rewritten local master
  /// playlist, optionally merging multi-segment WebVTT subtitle playlists into
  /// standalone `.vtt` sidecar files in the same directory.
  static Future<List<HlsDownloadedSubtitle>> extractInternalSubtitles({
    required String masterPlaylistPath,
    bool mergeSegmentsToVttFile = true,
    List<HlsMediaRendition> originalSubtitleRenditions = const [],
  }) async {
    final masterFile = File(masterPlaylistPath);
    if (!await masterFile.exists()) {
      return const [];
    }

    final masterContent = utf8.decode(
      await masterFile.readAsBytes(),
      allowMalformed: true,
    );
    final masterDir = masterFile.parent.path;
    final baseUri = Uri.file(masterPlaylistPath);

    final M3u8Playlist parsed;
    try {
      parsed = M3u8Parser.parse(masterContent, baseUri);
    } on FormatException {
      return const [];
    }

    if (parsed is! M3u8MasterPlaylist) {
      return const [];
    }

    final results = <HlsDownloadedSubtitle>[];
    final stem = p.basenameWithoutExtension(masterPlaylistPath);
    var subOrdinal = 0;

    for (var i = 0; i < parsed.mediaRenditions.length; i++) {
      final rendition = parsed.mediaRenditions[i];
      if (rendition.type.toUpperCase() != 'SUBTITLES' ||
          rendition.uri == null) {
        continue;
      }

      final localPlaylistPath = _resolveLocalUriToPath(
        rendition.uri!,
        masterDir,
      );
      if (localPlaylistPath == null || !await File(localPlaylistPath).exists()) {
        subOrdinal++;
        continue;
      }

      String? sidecarFilePath;
      var convertedToVtt = false;
      var format = HlsSubtitleFormat.hlsPlaylist;

      if (mergeSegmentsToVttFile) {
        final subPlaylistContent = utf8.decode(
          await File(localPlaylistPath).readAsBytes(),
          allowMalformed: true,
        );
        final subParsed = _tryParseMediaPlaylist(
          subPlaylistContent,
          Uri.file(localPlaylistPath),
        );
        if (subParsed != null && subParsed.segments.isNotEmpty) {
          final segmentContents = <String>[];
          var allVttLike = true;
          for (final seg in subParsed.segments) {
            final segPath = _resolveLocalUriToPath(seg.uri, masterDir);
            if (segPath == null) {
              allVttLike = false;
              break;
            }
            final ext = p.extension(segPath).toLowerCase();
            if (ext != '.vtt' && ext != '.webvtt' && ext != '.txt') {
              allVttLike = false;
              break;
            }
            final segFile = File(segPath);
            if (!await segFile.exists()) {
              continue;
            }
            segmentContents.add(
              utf8.decode(await segFile.readAsBytes(), allowMalformed: true),
            );
          }

          if (allVttLike && segmentContents.isNotEmpty) {
            final langTag = sanitizeTag(rendition.language ?? 'und');
            final mergedName = '${stem}_internal_sub_${i}_$langTag.vtt';
            final mergedPath = p.join(masterDir, mergedName);
            final mergedContent = segmentContents.length == 1
                ? _ensureVttHeader(segmentContents.first)
                : mergeVttSegments(segmentContents);
            await _writeAtomicFile(File(mergedPath), mergedContent);
            sidecarFilePath = mergedPath;
            format = HlsSubtitleFormat.vtt;
            convertedToVtt = segmentContents.length > 1;
          }
        }
      }

      final remoteSourceUrl = _matchOriginalSourceUrl(
        rendition: rendition,
        ordinal: subOrdinal,
        originalSubtitleRenditions: originalSubtitleRenditions,
      );
      subOrdinal++;

      results.add(
        HlsDownloadedSubtitle(
          source: HlsSubtitleSource.internal,
          language: rendition.language ?? 'und',
          name: rendition.name.isNotEmpty
              ? rendition.name
              : (rendition.language ?? 'Subtitle ${i + 1}'),
          format: format,
          filePath: sidecarFilePath,
          playlistPath: localPlaylistPath,
          sourceUrl: remoteSourceUrl ?? rendition.uri.toString(),
          isDefault: rendition.isDefault,
          autoSelect: rendition.autoSelect,
          isForced: rendition.isForced,
          convertedToVtt: convertedToVtt,
        ),
      );
    }

    return results;
  }

  static String? _matchOriginalSourceUrl({
    required HlsMediaRendition rendition,
    required int ordinal,
    required List<HlsMediaRendition> originalSubtitleRenditions,
  }) {
    if (originalSubtitleRenditions.isEmpty) {
      return null;
    }
    for (final candidate in originalSubtitleRenditions) {
      if (candidate.uri == null) {
        continue;
      }
      if (candidate.name == rendition.name &&
          normalizeLanguage(candidate.language) ==
              normalizeLanguage(rendition.language)) {
        return candidate.uri.toString();
      }
    }
    if (ordinal < originalSubtitleRenditions.length) {
      return originalSubtitleRenditions[ordinal].uri?.toString();
    }
    return null;
  }

  /// Attaches external HLS-compatible subtitle playlists (`.m3u8`) as
  /// `#EXT-X-MEDIA:TYPE=SUBTITLES` renditions inside [playlistPath].
  ///
  /// * If [playlistPath] is already a Master Playlist, preserves all existing
  ///   `AUDIO`, internal `SUBTITLES`, and `CLOSED-CAPTIONS` entries and appends
  ///   the external subtitle entries.
  /// * If [playlistPath] is a Media Playlist, copies it to
  ///   `<stem>_video.m3u8` and promotes [playlistPath] into a local Master
  ///   Playlist referencing both the video playlist and every external subtitle
  ///   playlist.
  static Future<String> attachExternalSubtitlesToPlaylist({
    required String playlistPath,
    required List<({HlsDownloadedSubtitle subtitle, String relativePlaylistUri})>
    externalEntries,
    int? bandwidth,
  }) async {
    if (externalEntries.isEmpty) {
      return playlistPath;
    }

    final playlistFile = File(playlistPath);
    if (!await playlistFile.exists()) {
      throw HlsDownloadException(
        code: HlsErrorCode.subtitleAttachFailed,
        message: 'Local HLS playlist not found: $playlistPath',
      );
    }

    final rawContent = await playlistFile.readAsString();
    final baseUri = Uri.file(playlistPath);
    final parsed = M3u8Parser.parse(rawContent, baseUri);
    final playlistDir = playlistFile.parent.path;
    final stem = p.basenameWithoutExtension(playlistPath);

    if (parsed is M3u8MasterPlaylist) {
      final updatedMaster = injectSubtitlesIntoMasterPlaylist(
        masterContent: rawContent,
        parsedMaster: parsed,
        externalEntries: externalEntries,
      );
      await _writeAtomicFile(playlistFile, updatedMaster);
      return playlistPath;
    }

    // Promote media playlist to master playlist so players can discover and
    // select the attached external subtitle tracks.
    final videoChildFileName = '${stem}_video.m3u8';
    final videoChildPath = p.join(playlistDir, videoChildFileName);
    await _writeAtomicFile(File(videoChildPath), rawContent);

    const groupId = 'subs';
    final usedNames = <String>{};
    var hasDefault = false;
    final subtitleRenditions = <(HlsMediaRendition, String)>[];
    for (final entry in externalEntries) {
      final uniqueName = _dedupeName(entry.subtitle.name, usedNames);
      final isDefault = entry.subtitle.isDefault && !hasDefault;
      if (isDefault) {
        hasDefault = true;
      }
      subtitleRenditions.add((
        HlsMediaRendition(
          type: 'SUBTITLES',
          groupId: groupId,
          name: uniqueName,
          language: entry.subtitle.language,
          isDefault: isDefault,
          autoSelect: entry.subtitle.autoSelect,
          isForced: entry.subtitle.isForced,
        ),
        entry.relativePlaylistUri,
      ));
    }

    final masterContent = M3u8Parser.buildLocalMasterPlaylist(
      variant: HlsVariant(
        uri: Uri.parse(videoChildFileName),
        bandwidth: bandwidth ?? 1000000,
        subtitlesGroupId: groupId,
      ),
      localVariantPlaylistUri: videoChildFileName,
      subtitleRenditions: subtitleRenditions,
      version: parsed is M3u8MediaPlaylist ? (parsed.version ?? 3) : 3,
    );

    await _writeAtomicFile(playlistFile, masterContent);
    return playlistPath;
  }

  /// Pure string transformation that appends external `#EXT-X-MEDIA:TYPE=SUBTITLES`
  /// entries into an existing master playlist while preserving existing audio,
  /// internal subtitles, and closed captions.
  static String injectSubtitlesIntoMasterPlaylist({
    required String masterContent,
    required M3u8MasterPlaylist parsedMaster,
    required List<({HlsDownloadedSubtitle subtitle, String relativePlaylistUri})>
    externalEntries,
  }) {
    if (externalEntries.isEmpty) {
      return masterContent;
    }

    final existingSubGroupId = _findExistingSubtitleGroupId(parsedMaster);
    final groupId = existingSubGroupId ?? 'subs';

    final usedNames = <String>{
      for (final r in parsedMaster.mediaRenditions)
        if (r.type.toUpperCase() == 'SUBTITLES' && r.groupId == groupId) r.name,
    };
    // RFC 8216 §4.3.4.1 forbids more than one DEFAULT=YES per GROUP-ID.
    var hasDefault = parsedMaster.mediaRenditions.any(
      (r) =>
          r.type.toUpperCase() == 'SUBTITLES' &&
          r.groupId == groupId &&
          r.isDefault,
    );

    final mediaLines = <String>[];
    for (final entry in externalEntries) {
      final sub = entry.subtitle;
      final uniqueName = _dedupeName(sub.name, usedNames);
      final isDefault = sub.isDefault && !hasDefault;
      if (isDefault) {
        hasDefault = true;
      }
      final attrs = <String>[
        'TYPE=SUBTITLES',
        'GROUP-ID=${_quoteAttr(groupId)}',
        'NAME=${_quoteAttr(uniqueName)}',
        if (sub.language.trim().isNotEmpty)
          'LANGUAGE=${_quoteAttr(sub.language.trim())}',
        'DEFAULT=${isDefault ? 'YES' : 'NO'}',
        'AUTOSELECT=${sub.autoSelect ? 'YES' : 'NO'}',
        if (sub.isForced) 'FORCED=YES',
        'URI=${_quoteAttr(entry.relativePlaylistUri)}',
      ];
      mediaLines.add('#EXT-X-MEDIA:${attrs.join(',')}');
    }

    final lines = _normalizeNewlines(_stripBom(masterContent)).split('\n');
    final out = StringBuffer();
    var insertedMedia = false;

    for (final rawLine in lines) {
      final line = rawLine.trimRight();
      if (line.trim().startsWith('#EXT-X-STREAM-INF:')) {
        if (!insertedMedia) {
          for (final mediaLine in mediaLines) {
            out.writeln(mediaLine);
          }
          insertedMedia = true;
        }
        final trimmedLine = line.trim();
        if (!RegExp(r'\bSUBTITLES=').hasMatch(trimmedLine)) {
          out.writeln('$trimmedLine,SUBTITLES=${_quoteAttr(groupId)}');
        } else {
          out.writeln(line);
        }
      } else {
        out.writeln(line);
      }
    }

    if (!insertedMedia) {
      for (final mediaLine in mediaLines) {
        out.writeln(mediaLine);
      }
    }

    return out.toString();
  }

  /// Resolves a list of external subtitles to download based on [policy] and
  /// the internal subtitle languages already present in the stream.
  static List<HlsExternalSubtitle> filterExternalSubtitles({
    required List<HlsExternalSubtitle> externalSubtitles,
    required HlsSubtitlePolicy policy,
    required Iterable<String> internalLanguages,
  }) {
    if (externalSubtitles.isEmpty ||
        policy == HlsSubtitlePolicy.none ||
        policy == HlsSubtitlePolicy.internalOnly) {
      return const [];
    }

    if (policy == HlsSubtitlePolicy.alwaysDownloadBoth ||
        policy == HlsSubtitlePolicy.externalOnly) {
      return List<HlsExternalSubtitle>.unmodifiable(externalSubtitles);
    }

    // externalIfMissing: only download external tracks whose language is not
    // already covered by an internal subtitle rendition.
    final internalList = internalLanguages.toList(growable: false);
    if (internalList.isEmpty) {
      return List<HlsExternalSubtitle>.unmodifiable(externalSubtitles);
    }
    return List<HlsExternalSubtitle>.unmodifiable(
      externalSubtitles.where(
        (ext) => !internalList.any(
          (internal) => languageMatches(internal, ext.language),
        ),
      ),
    );
  }

  static String? _findExistingSubtitleGroupId(M3u8MasterPlaylist master) {
    for (final v in master.variants) {
      final groupId = v.subtitlesGroupId;
      if (groupId != null && groupId.isNotEmpty) {
        return groupId;
      }
    }
    for (final r in master.mediaRenditions) {
      if (r.type.toUpperCase() == 'SUBTITLES' && r.groupId.isNotEmpty) {
        return r.groupId;
      }
    }
    return null;
  }

  static String _dedupeName(String baseName, Set<String> usedNames) {
    final cleaned = baseName.trim().isEmpty ? 'Subtitle' : baseName.trim();
    if (usedNames.add(cleaned)) {
      return cleaned;
    }
    var suffix = 2;
    while (!usedNames.add('$cleaned ($suffix)')) {
      suffix++;
    }
    return '$cleaned ($suffix)';
  }

  static String _quoteAttr(String value) {
    final cleaned = value.replaceAll('\r', '').replaceAll('\n', '');
    final escaped = cleaned.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
    return '"$escaped"';
  }

  static String _stripBom(String input) =>
      input.startsWith('\uFEFF') ? input.substring(1) : input;

  static String _normalizeNewlines(String input) =>
      input.replaceAll('\r\n', '\n').replaceAll('\r', '\n');

  static String _ensureVttHeader(String content) {
    final normalized = _normalizeNewlines(_stripBom(content)).trim();
    if (normalized.startsWith('WEBVTT')) {
      return '$normalized\n';
    }
    return 'WEBVTT\n\n$normalized\n';
  }

  static M3u8MediaPlaylist? _tryParseMediaPlaylist(
    String content,
    Uri baseUri,
  ) {
    try {
      final parsed = M3u8Parser.parse(content, baseUri);
      return parsed is M3u8MediaPlaylist ? parsed : null;
    } on FormatException {
      return null;
    }
  }

  static String? _resolveLocalUriToPath(Uri uri, String baseDir) {
    if (uri.scheme == 'file') {
      return uri.toFilePath();
    }
    if (uri.scheme.isEmpty) {
      return p.join(baseDir, Uri.decodeComponent(uri.path));
    }
    return null;
  }

  static Future<void> _writeAtomicFile(File target, String contents) async {
    final part = File('${target.path}.part');
    await part.writeAsString(contents, encoding: utf8, flush: true);
    if (await target.exists()) {
      await target.delete();
    }
    await part.rename(target.path);
  }
}
