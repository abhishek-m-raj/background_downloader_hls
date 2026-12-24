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
    r'(\d{1,2}:\d{2}:\d{2}),(\d{3})\s*-->\s*(\d{1,2}:\d{2}:\d{2}),(\d{3})',
  );

  static final RegExp _shortSrtTimingPattern = RegExp(
    r'(\d{2}:\d{2}),(\d{3})\s*-->\s*(\d{2}:\d{2}),(\d{3})',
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
        (m) => '${m.group(1)}.${m.group(2)} --> ${m.group(3)}.${m.group(4)}',
      );
    }
    if (_shortSrtTimingPattern.hasMatch(line)) {
      return line.replaceAllMapped(
        _shortSrtTimingPattern,
        (m) =>
            '00:${m.group(1)}.${m.group(2)} --> 00:${m.group(3)}.${m.group(4)}',
      );
    }
    return line;
  }

  /// Merges multiple WebVTT segment bodies into a single standalone WebVTT file,
  /// stripping duplicate `WEBVTT`/`X-TIMESTAMP-MAP` headers and deduplicating
  /// consecutive identical cues across segment boundaries.
  static String mergeVttSegments(List<String> segments) {
    final buffer = StringBuffer('WEBVTT\n\n');
    String? lastCueBlock;
    var wroteCue = false;

    for (final rawSegment in segments) {
      final normalized = _normalizeNewlines(_stripBom(rawSegment)).trim();
      if (normalized.isEmpty) {
        continue;
      }

      final blocks = normalized.split(RegExp(r'\n{2,}'));
      for (final rawBlock in blocks) {
        final block = rawBlock.trim();
        if (block.isEmpty) {
          continue;
        }
        // Skip segment-level WEBVTT header blocks and STYLE/REGION? Keep STYLE
        // only if first segment; skip redundant WEBVTT/X-TIMESTAMP-MAP headers.
        if (block.startsWith('WEBVTT')) {
          continue;
        }
        if (block.startsWith('X-TIMESTAMP-MAP')) {
          continue;
        }
        if (block == lastCueBlock) {
          continue;
        }
        lastCueBlock = block;
        if (wroteCue) {
          buffer.writeln();
        }
        buffer.writeln(block);
        wroteCue = true;
      }
    }

    return buffer.toString();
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
  }) async {
    final masterFile = File(masterPlaylistPath);
    if (!await masterFile.exists()) {
      return const [];
    }

    final masterContent = await masterFile.readAsString();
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
        continue;
      }

      String? sidecarFilePath;
      var convertedToVtt = false;
      var format = HlsSubtitleFormat.hlsPlaylist;

      if (mergeSegmentsToVttFile) {
        final subPlaylistContent = await File(localPlaylistPath).readAsString();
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
            segmentContents.add(await segFile.readAsString());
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
          sourceUrl: rendition.uri.toString(),
          isDefault: rendition.isDefault,
          autoSelect: rendition.autoSelect,
          isForced: rendition.isForced,
          convertedToVtt: convertedToVtt,
        ),
      );
    }

    return results;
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
    final subtitleRenditions = <(HlsMediaRendition, String)>[];
    for (final entry in externalEntries) {
      final uniqueName = _dedupeName(entry.subtitle.name, usedNames);
      subtitleRenditions.add((
        HlsMediaRendition(
          type: 'SUBTITLES',
          groupId: groupId,
          name: uniqueName,
          language: entry.subtitle.language,
          isDefault: entry.subtitle.isDefault,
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

    final mediaLines = <String>[];
    for (final entry in externalEntries) {
      final sub = entry.subtitle;
      final uniqueName = _dedupeName(sub.name, usedNames);
      final attrs = <String>[
        'TYPE=SUBTITLES',
        'GROUP-ID=${_quoteAttr(groupId)}',
        'NAME=${_quoteAttr(uniqueName)}',
        if (sub.language.trim().isNotEmpty)
          'LANGUAGE=${_quoteAttr(sub.language.trim())}',
        'DEFAULT=${sub.isDefault ? 'YES' : 'NO'}',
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
