import 'dart:math' as math;
import 'dart:typed_data';

/// ISO and exposure time the camera chose for a photo, read from its EXIF.
typedef AutoExposure = ({int iso, double seconds});

/// Reads ISO (0x8827) and ExposureTime (0x829A) from the EXIF block at the
/// start of a JPEG. The first 256 KB of a GoPro photo always contain it.
/// Returns null when the bytes hold no usable EXIF.
AutoExposure? readExifExposure(Uint8List b) {
  if (b.length < 4 || b[0] != 0xFF || b[1] != 0xD8) return null;
  var p = 2;
  while (p + 4 <= b.length) {
    if (b[p] != 0xFF) return null;
    final marker = b[p + 1];
    final len = (b[p + 2] << 8) | b[p + 3];
    if (marker == 0xDA || len < 2) return null; // image data: no EXIF
    final start = p + 4;
    if (marker == 0xE1 &&
        start + 6 <= b.length &&
        String.fromCharCodes(b.sublist(start, start + 4)) == 'Exif') {
      return _tiff(b, start + 6, math.min(b.length, p + 2 + len));
    }
    p += 2 + len;
  }
  return null;
}

AutoExposure? _tiff(Uint8List b, int t, int end) {
  if (t + 8 > end) return null;
  final little = b[t] == 0x49; // "II"
  int u16(int o) => little ? b[o] | (b[o + 1] << 8) : (b[o] << 8) | b[o + 1];
  int u32(int o) => little
      ? b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24)
      : (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];

  int? iso;
  double? seconds;
  int? exifIfd;
  void readIfd(int offset) {
    final o = t + offset;
    if (o + 2 > end) return;
    final count = u16(o);
    for (var i = 0; i < count; i++) {
      final e = o + 2 + i * 12;
      if (e + 12 > end) return;
      final tag = u16(e), type = u16(e + 2);
      switch (tag) {
        case 0x8769:
          exifIfd = u32(e + 8);
        case 0x8827:
          iso = type == 3 ? u16(e + 8) : u32(e + 8);
        case 0x829A:
          final v = t + u32(e + 8);
          if (v + 8 <= end) {
            final den = u32(v + 4);
            if (den != 0) seconds = u32(v) / den;
          }
      }
    }
  }

  readIfd(u32(t + 4));
  if (exifIfd != null) readIfd(exifIfd!);
  if (iso == null || seconds == null || iso! <= 0 || seconds! <= 0) {
    return null;
  }
  return (iso: iso!, seconds: seconds!);
}

/// Fixed exposure for the scan that matches the brightness the camera found
/// in auto mode: same ISO x time, at the scan's shutter.
class LockedExposure {
  const LockedExposure({
    required this.iso,
    required this.shutter,
    required this.auto,
    required this.clipped,
  });

  /// ISO for min and max (fixed ISO).
  final String iso;

  /// Shutter label for video ('1/240'), null in photo mode (BLE cannot set
  /// the photo shutter; the camera keeps choosing it at the fixed ISO).
  final String? shutter;
  final AutoExposure auto;

  /// True when the needed ISO was outside 100-6400: the scan will be darker
  /// (too little light) or brighter than the auto shot.
  final bool clipped;

  static const isoSteps = [100, 200, 400, 800, 1600, 3200, 6400];

  /// [shutter] is the wanted fixed shutter for video ('1/240'), or null to
  /// choose one: the auto time, at most 1/(2 x fps) to limit motion blur.
  static LockedExposure fromAuto(
    AutoExposure auto, {
    required bool video,
    String? shutter,
    int fps = 30,
    List<String> shutterSteps = const [],
  }) {
    double? secondsOf(String? label) {
      final m = RegExp(r'^1/(\d+)$').firstMatch(label ?? '');
      return m == null ? null : 1 / int.parse(m.group(1)!);
    }

    String? label;
    var target = auto.seconds;
    if (video) {
      label = secondsOf(shutter) != null ? shutter : null;
      if (label == null) {
        final want = math.min(auto.seconds, 1 / (2 * fps));
        label = _nearest(shutterSteps, (l) => secondsOf(l), want);
      }
      target = secondsOf(label) ?? auto.seconds;
    }
    final needed = auto.iso * auto.seconds / target;
    final iso = _nearestInt(isoSteps, needed);
    final clipped =
        needed < isoSteps.first / 1.41 || needed > isoSteps.last * 1.41;
    return LockedExposure(
      iso: '$iso',
      shutter: video ? label : null,
      auto: auto,
      clipped: clipped,
    );
  }

  static String? _nearest(
    List<String> labels,
    double? Function(String) seconds,
    double want,
  ) {
    String? best;
    var bestD = double.infinity;
    for (final l in labels) {
      final s = seconds(l);
      if (s == null) continue;
      final d = (math.log(s) - math.log(want)).abs();
      if (d < bestD) {
        bestD = d;
        best = l;
      }
    }
    return best;
  }

  static int _nearestInt(List<int> steps, double want) => steps.reduce(
    (a, b) =>
        (math.log(a) - math.log(want)).abs() <=
            (math.log(b) - math.log(want)).abs()
        ? a
        : b,
  );

  String get autoText =>
      'ISO ${auto.iso}, ${auto.seconds >= 1 ? '${auto.seconds.toStringAsFixed(1)} s' : '1/${(1 / auto.seconds).round()} s'}';
}
