import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Snapshot of estimated or measured HLS transfer telemetry.
class HlsProgressTelemetry {
  const HlsProgressTelemetry({
    this.totalExpectedFileSize,
    this.downloadedBytes,
    this.networkSpeed,
    this.timeRemaining,
  });

  /// Estimated or measured total size in bytes.
  final int? totalExpectedFileSize;

  /// Estimated or measured bytes downloaded so far.
  final int? downloadedBytes;

  /// Smoothed aggregate network speed in MB/s (`bytes / 1e6` per second),
  /// matching `background_downloader`'s `TaskProgressUpdate.networkSpeed`.
  final double? networkSpeed;

  /// Estimated remaining download duration.
  final Duration? timeRemaining;
}

/// Computes reliable `totalExpectedFileSize`, `downloadedBytes`,
/// `networkSpeed` (MB/s), and `timeRemaining` during `HlsDownloadTask`
/// execution across Android, iOS, macOS, Windows, and Linux.
///
/// `background_downloader` 9.8+ `LogicalTask` updates omit these fields on
/// desktop and report single sub-task values on mobile. This estimator combines:
/// 1. Manifest bitrate × total duration as an immediate initial estimate.
/// 2. Real bytes accumulated in the `LogicalTask` working directory when
///    accessible on disk.
/// 3. Exponential moving average (EMA) speed calculated across progress ticks.
/// 4. Fallback to `TaskProgressUpdate` telemetry when no better sample exists.
class HlsProgressEstimator {
  HlsProgressEstimator({
    required this.totalSegments,
    this.totalDurationSeconds = 0.0,
    int? estimatedBitrateBps,
    this.assetProgressStart = 0.0,
    this.assetProgressSpan = 1.0,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now {
    if (estimatedBitrateBps != null &&
        estimatedBitrateBps > 0 &&
        totalDurationSeconds > 0) {
      final bytes = ((estimatedBitrateBps * totalDurationSeconds) / 8.0).round();
      if (bytes > 0) {
        _estimatedTotalBytes = bytes;
      }
    }
  }

  final int totalSegments;
  final double totalDurationSeconds;

  /// Progress offset where actual media segment downloads begin (e.g., `0.06`
  /// for master playlists or `0.03` for direct media playlists in
  /// `HlsLogicalTaskHandler`).
  final double assetProgressStart;

  /// Progress span covered by media segment downloads (e.g., `0.90` in
  /// `HlsLogicalTaskHandler`).
  final double assetProgressSpan;

  final DateTime Function() _now;

  int? _estimatedTotalBytes;
  bool _hasMeasuredProjection = false;
  int? _downloadedBytes;
  double? _smoothedSpeedMBps;
  Duration? _timeRemaining;

  DateTime? _lastSampleTime;
  int? _lastSampleBytes;

  /// Latest estimated/measured total bytes.
  int? get totalExpectedFileSize => _estimatedTotalBytes;

  /// Latest estimated/measured downloaded bytes.
  int? get downloadedBytes => _downloadedBytes;

  /// Latest smoothed aggregate speed in MB/s.
  double? get networkSpeed => _smoothedSpeedMBps;

  /// Latest estimated remaining time.
  Duration? get timeRemaining => _timeRemaining;

  /// Initial telemetry snapshot before the first transfer tick arrives.
  HlsProgressTelemetry get current => HlsProgressTelemetry(
    totalExpectedFileSize: _estimatedTotalBytes,
    downloadedBytes: _downloadedBytes,
    networkSpeed: _smoothedSpeedMBps,
    timeRemaining: _timeRemaining,
  );

  /// Updates the estimator with a new progress observation and returns the
  /// resulting telemetry snapshot.
  HlsProgressTelemetry sample({
    required double progress,
    int? diskBytes,
    int? updateExpectedFileSize,
    double? updateNetworkSpeed,
    Duration? updateTimeRemaining,
  }) {
    final clampedProgress = progress.clamp(0.0, 1.0);
    final effectiveFraction = assetProgressSpan > 0
        ? ((clampedProgress - assetProgressStart) / assetProgressSpan).clamp(
            0.0,
            1.0,
          )
        : clampedProgress;
    final currentTime = _now();

    final hasDiskBytes = diskBytes != null && diskBytes > 0;
    if (hasDiskBytes) {
      // Wait until at least 10% of segment progress has completed before
      // projecting total size from disk bytes so early variance/init files
      // don't swing the estimate wildly. Once we have a real measurement,
      // replace any seeded estimate immediately instead of slowly decaying it.
      if (effectiveFraction >= 0.10 - 1e-6) {
        final projectedTotal = (diskBytes / effectiveFraction).round();
        if (projectedTotal > 0) {
          if (!_hasMeasuredProjection || _estimatedTotalBytes == null) {
            _estimatedTotalBytes = projectedTotal;
            _hasMeasuredProjection = true;
          } else {
            _estimatedTotalBytes =
                (_estimatedTotalBytes! * 0.6 + projectedTotal * 0.4).round();
          }
        }
      }
      if (_estimatedTotalBytes != null && _estimatedTotalBytes! < diskBytes) {
        _estimatedTotalBytes = diskBytes;
      }
      _downloadedBytes = diskBytes;
    } else {
      if (_estimatedTotalBytes == null &&
          updateExpectedFileSize != null &&
          updateExpectedFileSize > 0) {
        // On mobile, LogicalTaskManager emits a single sub-task's
        // expectedFileSize rather than the full stream total.
        final scaled = totalSegments > 1
            ? updateExpectedFileSize * totalSegments
            : updateExpectedFileSize;
        if (scaled > 0) {
          _estimatedTotalBytes = scaled;
        }
      }
      if (_estimatedTotalBytes != null && _estimatedTotalBytes! > 0) {
        final estDownloaded = (_estimatedTotalBytes! * effectiveFraction)
            .round();
        _downloadedBytes = estDownloaded.clamp(0, _estimatedTotalBytes!);
      }
    }

    // Update EMA network speed in MB/s (bytes / microseconds), matching
    // background_downloader's desktop isolate speed calculation.
    if (_downloadedBytes != null && _downloadedBytes! > 0) {
      if (_lastSampleTime == null || _lastSampleBytes == null) {
        _lastSampleTime = currentTime;
        _lastSampleBytes = _downloadedBytes;
      } else {
        final elapsedMicros = currentTime
            .difference(_lastSampleTime!)
            .inMicroseconds;
        final deltaBytes = _downloadedBytes! - _lastSampleBytes!;
        if (elapsedMicros >= 250000 && deltaBytes > 0) {
          final instantSpeed = deltaBytes / elapsedMicros;
          if (instantSpeed.isFinite && instantSpeed > 0) {
            _smoothedSpeedMBps = _smoothedSpeedMBps == null
                ? instantSpeed
                : (_smoothedSpeedMBps! * 3.0 + instantSpeed) / 4.0;
          }
          _lastSampleTime = currentTime;
          _lastSampleBytes = _downloadedBytes;
        } else if (deltaBytes == 0 && elapsedMicros >= 4000000) {
          // Decay speed when stalled for >= 4s with no newly flushed bytes so
          // the UI does not stay frozen on an old peak speed.
          if (_smoothedSpeedMBps != null) {
            final decayed = _smoothedSpeedMBps! * 0.5;
            _smoothedSpeedMBps = decayed >= 0.001 ? decayed : null;
          }
          _lastSampleTime = currentTime;
        } else if (deltaBytes < 0 || elapsedMicros < 0) {
          _lastSampleTime = currentTime;
          _lastSampleBytes = _downloadedBytes;
        }
      }
    }

    // Warm-start with native update speed before EMA has its first sample.
    if (_smoothedSpeedMBps == null &&
        updateNetworkSpeed != null &&
        updateNetworkSpeed > 0 &&
        updateNetworkSpeed.isFinite) {
      _smoothedSpeedMBps = updateNetworkSpeed;
    }

    // Compute remaining time from aggregate total/downloaded/speed.
    final speed = _smoothedSpeedMBps;
    final total = _estimatedTotalBytes;
    final downloaded = _downloadedBytes;
    if (speed != null &&
        speed > 0 &&
        total != null &&
        downloaded != null &&
        total >= downloaded) {
      final remainingBytes = total - downloaded;
      final remainingMicros = (remainingBytes / speed).round();
      if (remainingMicros >= 0 && remainingMicros < 86400 * 30 * 1000000) {
        _timeRemaining = Duration(microseconds: remainingMicros);
      }
    } else if (updateTimeRemaining != null &&
        !updateTimeRemaining.isNegative) {
      _timeRemaining = updateTimeRemaining;
    } else {
      _timeRemaining = null;
    }

    return current;
  }

  /// Resolves the `LogicalTask` working directory used by
  /// `background_downloader` 9.8+ for [taskId].
  ///
  /// Matches each platform's native sanitization scheme:
  /// - Android: `<prefix>_<sha256[0..12] hex>`
  /// - iOS: regex-sanitized `taskId` (no hash suffix)
  /// - Desktop (Linux/macOS/Windows): `<prefix>_<fnv1a64 hex>`
  static String logicalTaskWorkDirectoryPath({
    required String appSupportPath,
    required String taskId,
    bool? isAndroid,
    bool? isIOS,
  }) {
    final targetAndroid = isAndroid ?? Platform.isAndroid;
    final targetIOS = isIOS ?? Platform.isIOS;
    final safeId = targetIOS
        ? _sanitizeLogicalTaskIdIOS(taskId)
        : targetAndroid
        ? _sanitizeLogicalTaskIdAndroid(taskId)
        : _sanitizeLogicalTaskIdDesktop(taskId);
    return p.join(
      appSupportPath,
      'background_downloader',
      'logical_tasks',
      safeId,
      'work',
    );
  }

  /// Sums the size of files currently written inside [directoryPath].
  /// Returns `null` if the directory does not exist or cannot be read.
  static Future<int?> measureDirectoryBytes(String directoryPath) async {
    try {
      final dir = Directory(directoryPath);
      if (!await dir.exists()) {
        return null;
      }
      var total = 0;
      await for (final entity in dir.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is File) {
          try {
            total += await entity.length();
          } catch (_) {
            // File may be in-flight / renamed mid-scan.
          }
        }
      }
      return total > 0 ? total : null;
    } catch (_) {
      return null;
    }
  }

  static String _sanitizeLogicalTaskIdDesktop(String taskId) {
    final prefix = taskId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    final trimmed = prefix.length > 32 ? prefix.substring(0, 32) : prefix;
    // Matches background_downloader's 64-bit FNV-1a hex suffix.
    var hash = 0xcbf29ce484222325;
    for (final byte in utf8.encode(taskId)) {
      hash ^= byte;
      hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
    }
    final hexHash = hash.toUnsigned(64).toRadixString(16).padLeft(16, '0');
    return '${trimmed.isEmpty ? 'task' : trimmed}_$hexHash';
  }

  static String _sanitizeLogicalTaskIdAndroid(String taskId) {
    final prefix = taskId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    final trimmed = prefix.length > 32 ? prefix.substring(0, 32) : prefix;
    final digest = _sha256(utf8.encode(taskId));
    final hex = digest
        .take(12)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    return '${trimmed.isEmpty ? 'task' : trimmed}_$hex';
  }

  static String _sanitizeLogicalTaskIdIOS(String taskId) {
    final sanitized = taskId.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    if (sanitized.isEmpty || sanitized == '.' || sanitized == '..') {
      return '_';
    }
    return sanitized;
  }

  /// Minimal pure-Dart SHA-256 (FIPS 180-4) used to match Android's
  /// `LogicalTaskManager.sanitizeTaskId` without adding a dependency.
  static List<int> _sha256(List<int> input) {
    const k = <int>[
      0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
      0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
      0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
      0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
      0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
      0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
      0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
      0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
      0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
      0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
      0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ];

    int rotr(int x, int n) => ((x >>> n) | (x << (32 - n))) & 0xffffffff;

    var h0 = 0x6a09e667;
    var h1 = 0xbb67ae85;
    var h2 = 0x3c6ef372;
    var h3 = 0xa54ff53a;
    var h4 = 0x510e527f;
    var h5 = 0x9b05688c;
    var h6 = 0x1f83d9ab;
    var h7 = 0x5be0cd19;

    final bitLen = input.length * 8;
    final padded = List<int>.from(input)..add(0x80);
    while ((padded.length % 64) != 56) {
      padded.add(0);
    }
    for (var i = 7; i >= 0; i--) {
      padded.add((bitLen >>> (i * 8)) & 0xff);
    }

    final w = List<int>.filled(64, 0);
    for (var offset = 0; offset < padded.length; offset += 64) {
      for (var i = 0; i < 16; i++) {
        final j = offset + i * 4;
        w[i] =
            ((padded[j] << 24) |
                (padded[j + 1] << 16) |
                (padded[j + 2] << 8) |
                padded[j + 3]) &
            0xffffffff;
      }
      for (var i = 16; i < 64; i++) {
        final s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
        final s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
        w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
      }

      var a = h0;
      var b = h1;
      var c = h2;
      var d = h3;
      var e = h4;
      var f = h5;
      var g = h6;
      var h = h7;

      for (var i = 0; i < 64; i++) {
        final s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
        final ch = (e & f) ^ ((~e & 0xffffffff) & g);
        final temp1 = (h + s1 + ch + k[i] + w[i]) & 0xffffffff;
        final s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
        final maj = (a & b) ^ (a & c) ^ (b & c);
        final temp2 = (s0 + maj) & 0xffffffff;

        h = g;
        g = f;
        f = e;
        e = (d + temp1) & 0xffffffff;
        d = c;
        c = b;
        b = a;
        a = (temp1 + temp2) & 0xffffffff;
      }

      h0 = (h0 + a) & 0xffffffff;
      h1 = (h1 + b) & 0xffffffff;
      h2 = (h2 + c) & 0xffffffff;
      h3 = (h3 + d) & 0xffffffff;
      h4 = (h4 + e) & 0xffffffff;
      h5 = (h5 + f) & 0xffffffff;
      h6 = (h6 + g) & 0xffffffff;
      h7 = (h7 + h) & 0xffffffff;
    }

    final out = <int>[];
    for (final v in [h0, h1, h2, h3, h4, h5, h6, h7]) {
      out
        ..add((v >>> 24) & 0xff)
        ..add((v >>> 16) & 0xff)
        ..add((v >>> 8) & 0xff)
        ..add(v & 0xff);
    }
    return out;
  }
}
