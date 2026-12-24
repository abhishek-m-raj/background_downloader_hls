import 'dart:io';

import 'package:background_downloader_hls/background_downloader_hls.dart';
import 'package:background_downloader_hls/helper.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;

void main() {
  group('DownloaderHelper', () {
    test('sanitizes file names', () {
      final helper = DownloaderHelper();
      expect(helper.sanitizeFileName('my<bad>:name?.mp4'), 'mybadname.mp4');
      helper.dispose();
    });

    test('builds output file name with extension when missing', () {
      final helper = DownloaderHelper();
      expect(helper.buildOutputFileName('video_name', 'mp4'), 'video_name.mp4');
      expect(
        helper.buildOutputFileName('video_name.mkv', 'mp4'),
        'video_name.mkv',
      );
      helper.dispose();
    });

    test('resolves master playlist with audio, subtitles, and closed captions',
        () async {
      const masterContent = '''
#EXTM3U
#EXT-X-VERSION:4
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="audio_en.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="subs_en.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="Spanish",LANGUAGE="es",DEFAULT=NO,AUTOSELECT=YES,URI="subs_es.m3u8"
#EXT-X-MEDIA:TYPE=CLOSED-CAPTIONS,GROUP-ID="cc",NAME="CC1",LANGUAGE="en",INSTREAM-ID="CC1"
#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,AUDIO="audio",SUBTITLES="subs",CLOSED-CAPTIONS="cc"
low.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2400000,RESOLUTION=1280x720,AUDIO="audio",SUBTITLES="subs",CLOSED-CAPTIONS="cc"
high.m3u8
''';
      const highMediaContent = '''
#EXTM3U
#EXT-X-TARGETDURATION:6
#EXT-X-MEDIA-SEQUENCE:0
#EXT-X-PLAYLIST-TYPE:VOD
#EXTINF:6.0,
seg0.ts
#EXTINF:4.5,
seg1.ts
#EXT-X-ENDLIST
''';
      final client = MockClient((request) async {
        if (request.url.path.endsWith('master.m3u8')) {
          return http.Response(masterContent, 200);
        }
        if (request.url.path.endsWith('high.m3u8')) {
          return http.Response(highMediaContent, 200);
        }
        return http.Response('Not Found', 404);
      });

      final helper = DownloaderHelper(httpClient: client);
      final manifest = await helper.resolveManifest(
        manifestUrl: 'https://example.com/stream/master.m3u8',
        customHeaders: const {},
        variantSelection: HlsVariantSelection.highestBandwidth,
        preferredAudioLanguage: 'en',
        subtitleSelection: HlsSubtitleSelection.all,
      );

      expect(manifest.isMasterPlaylist, true);
      expect(manifest.isVod, true);
      expect(manifest.hasSeparateAudio, true);
      expect(manifest.hasClosedCaptions, true);
      expect(manifest.subtitleRenditions.length, 2);
      expect(manifest.segments.length, 2);
      expect(manifest.totalDurationSeconds, closeTo(10.5, 0.001));
      expect(
        manifest.mediaPlaylistUri.toString(),
        'https://example.com/stream/high.m3u8',
      );
      helper.dispose();
    });

    test('retries transient HTTP 503 responses when resolving playlist',
        () async {
      var attempts = 0;
      const mediaContent = '''
#EXTM3U
#EXT-X-TARGETDURATION:5
#EXTINF:5.0,
seg0.ts
#EXT-X-ENDLIST
''';
      final client = MockClient((request) async {
        attempts++;
        if (attempts < 3) {
          return http.Response('Service Unavailable', 503);
        }
        return http.Response(mediaContent, 200);
      });

      final helper = DownloaderHelper(httpClient: client);
      final manifest = await helper.resolveManifest(
        manifestUrl: 'https://example.com/playlist.m3u8',
        customHeaders: const {},
        variantSelection: HlsVariantSelection.highestBandwidth,
        maxRetries: 2,
      );

      expect(attempts, 3);
      expect(manifest.segments.length, 1);
      helper.dispose();
    });

    test('falls back to lenient parser when #EXTM3U header is missing',
        () async {
      const quirkyContent = '''
#EXTINF:4.0,
chunk_0.ts
#EXTINF:4.0,
chunk_1.ts
#EXT-X-ENDLIST
''';
      final client = MockClient(
        (_) async => http.Response(quirkyContent, 200),
      );
      final helper = DownloaderHelper(httpClient: client);
      final manifest = await helper.resolveManifest(
        manifestUrl: 'https://example.com/quirky.m3u8',
        customHeaders: const {},
        variantSelection: HlsVariantSelection.highestBandwidth,
      );

      expect(manifest.segments.length, 2);
      expect(manifest.isVod, true);
      expect(manifest.totalDurationSeconds, closeTo(8.0, 0.001));
      helper.dispose();
    });

    test('combines local segments atomically and removes temp .part file',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('hls_combine_test');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final seg1 = File(p.join(tempDir.path, '000001.part'));
      final seg2 = File(p.join(tempDir.path, '000002.part'));
      await seg1.writeAsBytes([1, 2, 3]);
      await seg2.writeAsBytes([4, 5, 6]);

      final outputPath = p.join(tempDir.path, 'merged.mp4');
      final helper = DownloaderHelper();
      await helper.combineSegmentsToFile(
        segments: [
          HlsSegmentEntry(uri: seg1.uri, sequenceNumber: 0),
          HlsSegmentEntry(uri: seg2.uri, sequenceNumber: 1),
        ],
        segmentDirectoryPath: tempDir.path,
        outputFilePath: outputPath,
        customHeaders: const {},
      );

      expect(await File(outputPath).readAsBytes(), [1, 2, 3, 4, 5, 6]);
      expect(await File('$outputPath.part').exists(), false);
      helper.dispose();
    });
  });

  group('HlsDownloadOptions', () {
    test('copyWith overrides selected values and defaults subtitle policy', () {
      const options = HlsDownloadOptions(retryAttempts: 3);
      expect(options.subtitlePolicy, HlsSubtitlePolicy.alwaysDownloadBoth);
      expect(options.effectiveSubtitleSelection, HlsSubtitleSelection.all);
      expect(options.effectiveOutputMode, HlsOutputMode.stitchSegments);
      expect(options.effectiveRetryConfig, isNotNull);

      final updated = options.copyWith(
        retryAttempts: 5,
        outputFileExtension: 'ts',
        outputMode: HlsOutputMode.localPlaylist,
        subtitleLanguages: const ['en', 'es'],
      );

      expect(updated.retryAttempts, 5);
      expect(updated.outputFileExtension, 'ts');
      expect(updated.effectiveOutputMode, HlsOutputMode.localPlaylist);
      expect(
        updated.effectiveSubtitleSelection,
        HlsSubtitleSelection.selectedLanguages,
      );
    });

    test('externalOnly and none policies disable internal subtitle selection',
        () {
      const externalOnly = HlsDownloadOptions(
        subtitlePolicy: HlsSubtitlePolicy.externalOnly,
      );
      const nonePolicy = HlsDownloadOptions(
        subtitlePolicy: HlsSubtitlePolicy.none,
      );

      expect(
        externalOnly.effectiveSubtitleSelection,
        HlsSubtitleSelection.none,
      );
      expect(nonePolicy.effectiveSubtitleSelection, HlsSubtitleSelection.none);
    });
  });

  group('HlsDownloader validation', () {
    test('throws invalid_url for malformed manifest', () {
      final helper = DownloaderHelper();
      expect(
        () => helper.validateDownloadRequest(
          manifestUrl: 'not-a-url',
          fileName: 'video',
          options: const HlsDownloadOptions(),
        ),
        throwsA(
          isA<HlsDownloadException>().having(
            (error) => error.code,
            'code',
            HlsErrorCode.invalidUrl,
          ),
        ),
      );
      helper.dispose();
    });

    test('throws invalid_url for malformed external subtitle URL', () {
      final helper = DownloaderHelper();
      expect(
        () => helper.validateDownloadRequest(
          manifestUrl: 'https://example.com/playlist.m3u8',
          fileName: 'video',
          options: const HlsDownloadOptions(
            externalSubtitles: [
              HlsExternalSubtitle(url: 'ftp://invalid.example/sub.srt'),
            ],
          ),
        ),
        throwsA(
          isA<HlsDownloadException>().having(
            (error) => error.code,
            'code',
            HlsErrorCode.invalidUrl,
          ),
        ),
      );
      helper.dispose();
    });

    test('throws invalid_file_name for blank output name', () {
      final helper = DownloaderHelper();
      expect(
        () => helper.validateDownloadRequest(
          manifestUrl: 'https://example.com/playlist.m3u8',
          fileName: '   ',
          options: const HlsDownloadOptions(),
        ),
        throwsA(
          isA<HlsDownloadException>().having(
            (error) => error.code,
            'code',
            HlsErrorCode.invalidFileName,
          ),
        ),
      );
      helper.dispose();
    });

    test('throws invalid_options for negative retryAttempts', () {
      final helper = DownloaderHelper();
      expect(
        () => helper.validateDownloadRequest(
          manifestUrl: 'https://example.com/playlist.m3u8',
          fileName: 'video',
          options: const HlsDownloadOptions(retryAttempts: -1),
        ),
        throwsA(
          isA<HlsDownloadException>().having(
            (error) => error.code,
            'code',
            HlsErrorCode.invalidOptions,
          ),
        ),
      );
      helper.dispose();
    });

    test('throws invalid_options for out-of-range maxConcurrentSegments', () {
      final helper = DownloaderHelper();
      expect(
        () => helper.validateDownloadRequest(
          manifestUrl: 'https://example.com/playlist.m3u8',
          fileName: 'video',
          options: const HlsDownloadOptions(maxConcurrentSegments: 20),
        ),
        throwsA(
          isA<HlsDownloadException>().having(
            (error) => error.code,
            'code',
            HlsErrorCode.invalidOptions,
          ),
        ),
      );
      helper.dispose();
    });
  });

  group('SubtitleHelper', () {
    test('detects subtitle formats from URL and content', () {
      expect(
        SubtitleHelper.detectFormat('https://cdn.example/en.vtt?token=1'),
        HlsSubtitleFormat.vtt,
      );
      expect(
        SubtitleHelper.detectFormat('https://cdn.example/en.srt'),
        HlsSubtitleFormat.srt,
      );
      expect(
        SubtitleHelper.detectFormat('https://cdn.example/sub.m3u8'),
        HlsSubtitleFormat.hlsPlaylist,
      );
      expect(
        SubtitleHelper.detectFormat(
          'https://cdn.example/sub?id=42',
          content: 'WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nHello',
        ),
        HlsSubtitleFormat.vtt,
      );
      expect(
        SubtitleHelper.detectFormat(
          'https://cdn.example/sub?id=43',
          content: '1\n00:00:01,000 --> 00:00:02,000\nHello',
        ),
        HlsSubtitleFormat.srt,
      );
    });

    test('converts SRT to valid WebVTT', () {
      const srt = '\uFEFF1\r\n'
          '00:00:01,250 --> 00:00:03,500\r\n'
          'Hello, world!\r\n\r\n'
          '2\r\n'
          '00:00:04,000 --> 00:00:06,750\r\n'
          'Second line\r\n'
          'Continued\r\n';

      final vtt = SubtitleHelper.srtToVtt(srt);
      expect(vtt, startsWith('WEBVTT\n\n'));
      expect(vtt, contains('00:00:01.250 --> 00:00:03.500'));
      expect(vtt, contains('00:00:04.000 --> 00:00:06.750'));
      expect(vtt, isNot(contains('\r')));
      expect(vtt, isNot(contains('1\n00:00')));
    });

    test('merges WebVTT segments and deduplicates boundary cues', () {
      final merged = SubtitleHelper.mergeVttSegments([
        'WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:900000,LOCAL:00:00:00.000\n\n'
            '00:00:01.000 --> 00:00:03.000\nCue One\n\n'
            '00:00:03.000 --> 00:00:05.000\nCue Two\n',
        'WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:900000,LOCAL:00:00:00.000\n\n'
            '00:00:03.000 --> 00:00:05.000\nCue Two\n\n'
            '00:00:05.000 --> 00:00:07.000\nCue Three\n',
      ]);

      expect(merged.split('WEBVTT').length - 1, 1);
      expect(merged.split('Cue Two').length - 1, 1);
      expect(merged, contains('Cue One'));
      expect(merged, contains('Cue Three'));
    });

    test('builds single-file WebVTT media playlist', () {
      final playlist = SubtitleHelper.buildSingleFileVttPlaylist(
        vttFileName: 'movie_ext_sub_0_en.vtt',
        durationSeconds: 123.4,
      );
      expect(playlist, contains('#EXTM3U'));
      expect(playlist, contains('#EXT-X-TARGETDURATION:124'));
      expect(playlist, contains('#EXTINF:123.400,'));
      expect(playlist, contains('movie_ext_sub_0_en.vtt'));
      expect(playlist, contains('#EXT-X-ENDLIST'));
    });

    test('attaches external subtitles into existing master playlist',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('hls_sub_master');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final masterPath = p.join(tempDir.path, 'video.m3u8');
      await File(masterPath).writeAsString('''
#EXTM3U
#EXT-X-VERSION:4
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="video_sub_0.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=1500000,SUBTITLES="subs"
video_video.m3u8
''');

      await SubtitleHelper.attachExternalSubtitlesToPlaylist(
        playlistPath: masterPath,
        externalEntries: const [
          (
            subtitle: HlsDownloadedSubtitle(
              source: HlsSubtitleSource.external,
              language: 'en',
              name: 'English',
              format: HlsSubtitleFormat.vtt,
              isDefault: false,
            ),
            relativePlaylistUri: 'video_ext_sub_0_en.m3u8',
          ),
        ],
      );

      final updated = await File(masterPath).readAsString();
      expect(updated, contains('NAME="English"'));
      expect(updated, contains('NAME="English (2)"'));
      expect(updated, contains('URI="video_sub_0.m3u8"'));
      expect(updated, contains('URI="video_ext_sub_0_en.m3u8"'));
    });

    test('promotes media playlist to master playlist when attaching externals',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('hls_sub_promote');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final mediaPath = p.join(tempDir.path, 'movie.m3u8');
      await File(mediaPath).writeAsString('''
#EXTM3U
#EXT-X-TARGETDURATION:6
#EXTINF:6.0,
movie_seg_00000.ts
#EXT-X-ENDLIST
''');

      await SubtitleHelper.attachExternalSubtitlesToPlaylist(
        playlistPath: mediaPath,
        bandwidth: 2000000,
        externalEntries: const [
          (
            subtitle: HlsDownloadedSubtitle(
              source: HlsSubtitleSource.external,
              language: 'fr',
              name: 'French',
              format: HlsSubtitleFormat.vtt,
              isDefault: true,
            ),
            relativePlaylistUri: 'movie_ext_sub_0_fr.m3u8',
          ),
        ],
      );

      final promotedMaster = await File(mediaPath).readAsString();
      expect(promotedMaster, contains('TYPE=SUBTITLES'));
      expect(promotedMaster, contains('LANGUAGE="fr"'));
      expect(promotedMaster, contains('SUBTITLES="subs"'));
      expect(promotedMaster, contains('movie_video.m3u8'));
      expect(await File(p.join(tempDir.path, 'movie_video.m3u8')).exists(), true);
    });

    test('extracts internal subtitles and merges multi-segment WebVTT',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('hls_sub_extract');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      await File(p.join(tempDir.path, 'sub_0_seg_0.vtt')).writeAsString(
        'WEBVTT\n\n00:00:00.000 --> 00:00:02.000\nLine 1\n',
      );
      await File(p.join(tempDir.path, 'sub_0_seg_1.vtt')).writeAsString(
        'WEBVTT\n\n00:00:02.000 --> 00:00:04.000\nLine 2\n',
      );
      await File(p.join(tempDir.path, 'video_sub_0.m3u8')).writeAsString('''
#EXTM3U
#EXT-X-TARGETDURATION:2
#EXTINF:2.0,
sub_0_seg_0.vtt
#EXTINF:2.0,
sub_0_seg_1.vtt
#EXT-X-ENDLIST
''');
      final masterPath = p.join(tempDir.path, 'video.m3u8');
      await File(masterPath).writeAsString('''
#EXTM3U
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="video_sub_0.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=1200000,SUBTITLES="subs"
video_video.m3u8
''');

      final subs = await SubtitleHelper.extractInternalSubtitles(
        masterPlaylistPath: masterPath,
        mergeSegmentsToVttFile: true,
      );

      expect(subs.length, 1);
      expect(subs.first.source, HlsSubtitleSource.internal);
      expect(subs.first.language, 'en');
      expect(subs.first.format, HlsSubtitleFormat.vtt);
      expect(subs.first.convertedToVtt, true);
      expect(subs.first.filePath, isNotNull);
      final merged = await File(subs.first.filePath!).readAsString();
      expect(merged, contains('Line 1'));
      expect(merged, contains('Line 2'));
    });

    test('filters external subtitles according to policy', () {
      const externals = [
        HlsExternalSubtitle(url: 'https://example.com/en.vtt', language: 'en'),
        HlsExternalSubtitle(url: 'https://example.com/fr.vtt', language: 'fr'),
      ];

      final alwaysBoth = SubtitleHelper.filterExternalSubtitles(
        externalSubtitles: externals,
        policy: HlsSubtitlePolicy.alwaysDownloadBoth,
        internalLanguages: const ['en-US'],
      );
      expect(alwaysBoth.length, 2);

      final fallbackOnly = SubtitleHelper.filterExternalSubtitles(
        externalSubtitles: externals,
        policy: HlsSubtitlePolicy.externalIfMissing,
        internalLanguages: const ['en-US'],
      );
      expect(fallbackOnly.map((s) => s.language).toList(), ['fr']);

      final internalOnly = SubtitleHelper.filterExternalSubtitles(
        externalSubtitles: externals,
        policy: HlsSubtitlePolicy.internalOnly,
        internalLanguages: const [],
      );
      expect(internalOnly, isEmpty);
    });
  });
}
