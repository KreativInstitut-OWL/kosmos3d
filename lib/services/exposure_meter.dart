import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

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

/// The small JPEG a camera embeds in its photo's EXIF block (IFD1), from the
/// same first bytes [readExifExposure] uses. Null when there is none.
Uint8List? readExifThumbnail(Uint8List b) {
  if (b.length < 4 || b[0] != 0xFF || b[1] != 0xD8) return null;
  for (var p = 2; p + 4 <= b.length && b[p] == 0xFF;) {
    final len = (b[p + 2] << 8) | b[p + 3];
    if (b[p + 1] == 0xDA || len < 2) return null;
    final t = p + 10;
    if (b[p + 1] == 0xE1 &&
        t + 8 <= b.length &&
        String.fromCharCodes(b.sublist(p + 4, p + 8)) == 'Exif') {
      final end = math.min(b.length, p + 2 + len);
      final data = ByteData.sublistView(b);
      final order = b[t] == 0x49 ? Endian.little : Endian.big;
      // Entry count of the directory at [offset], or -1 outside the block.
      int count(int offset) =>
          t + offset + 2 <= end ? data.getUint16(t + offset, order) : -1;
      final ifd0 = data.getUint32(t + 4, order);
      final n0 = count(ifd0);
      final link = t + ifd0 + 2 + 12 * n0;
      if (n0 < 0 || link + 4 > end) return null;
      final ifd1 = data.getUint32(link, order);
      final n1 = ifd1 == 0 ? -1 : count(ifd1);
      int? offset, length;
      for (var i = 0; i < n1; i++) {
        final e = t + ifd1 + 2 + 12 * i;
        if (e + 12 > end) return null;
        final tag = data.getUint16(e, order);
        if (tag == 0x201) offset = data.getUint32(e + 8, order);
        if (tag == 0x202) length = data.getUint32(e + 8, order);
      }
      if (offset == null || length == null || length < 4) return null;
      final from = t + offset;
      if (from + length > end || b[from] != 0xFF || b[from + 1] != 0xD8) {
        return null;
      }
      return Uint8List.sublistView(b, from, from + length);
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

/// How many stops brighter (+) or darker (-) a JPEG must be so that its
/// midtones look normal. Lamps and windows are left out: they make every
/// auto exposure too dark indoors. 0 when it is fine or cannot be read.
Future<double> stopsToMidtone(Uint8List jpeg) async {
  try {
    final codec = await ui.instantiateImageCodec(jpeg, targetWidth: 96);
    final image = (await codec.getNextFrame()).image;
    final data = await image.toByteData();
    image.dispose();
    codec.dispose();
    return data == null ? 0 : stopsFromPixels(data.buffer.asUint8List());
  } catch (_) {
    return 0;
  }
}

/// [stopsToMidtone] for decoded RGBA pixels.
double stopsFromPixels(Uint8List rgba) {
  double linear(int v) => math.pow(v / 255, 2.2).toDouble();
  var sum = 0.0, n = 0;
  for (var i = 0; i + 3 < rgba.length; i += 4) {
    final y =
        0.2126 * linear(rgba[i]) +
        0.7152 * linear(rgba[i + 1]) +
        0.0722 * linear(rgba[i + 2]);
    if (y > 0.8) continue;
    sum += y;
    n++;
  }
  if (n == 0) return -1; // everything is blown out
  final stops = math.log(0.12 / math.max(sum / n, 0.001)) / math.ln2;
  return stops.abs() < 0.5 ? 0 : stops.clamp(-2.0, 4.0);
}

/// Shows a photo as if it had been exposed [gain] times as long.
ui.ColorFilter brightnessFilter(double gain) {
  final g = math.pow(gain, 1 / 2.2).toDouble();
  return ui.ColorFilter.matrix([
    g, 0, 0, 0, 0, //
    0, g, 0, 0, 0, //
    0, 0, g, 0, 0, //
    0, 0, 0, 1, 0, //
  ]);
}

/// Fixed exposure for the scan that matches the brightness the camera found
/// in auto mode: same ISO x time, at the scan's shutter.
class LockedExposure {
  const LockedExposure({
    required this.iso,
    required this.shutter,
    required this.auto,
    required this.clipped,
    this.gain = 1,
    this.slowed = false,
  });

  /// True when the wanted shutter was too short for this light.
  final bool slowed;

  /// Brightness of the scan compared with the auto photo.
  final double gain;

  /// ISO for min and max (fixed ISO).
  final String iso;

  /// Shutter label ('1/240'), null when no steps are known.
  final String? shutter;
  final AutoExposure auto;

  /// True when the needed ISO was outside 100-6400: the scan will be darker
  /// (too little light) or brighter than the auto shot.
  final bool clipped;

  static const isoSteps = [100, 200, 400, 800, 1600, 3200, 6400];
  static const photoIsoSteps = [100, 200, 400, 800, 1600, 3200];

  /// [shutter] is the wanted fixed shutter for video ('1/240'), or null to
  /// choose one: the auto time, at most 1/(2 x fps), for photos 1/250, to
  /// limit motion blur.
  static LockedExposure fromAuto(
    AutoExposure auto, {
    required bool video,
    String? shutter,
    int fps = 30,
    List<String> shutterSteps = const [],
    double stops = 0,
  }) {
    double? secondsOf(String? label) {
      final m = RegExp(r'^1/(\d+)$').firstMatch(label ?? '');
      return m == null ? null : 1 / int.parse(m.group(1)!);
    }

    String? label;
    var target = auto.seconds;
    final want =
        secondsOf(shutter) ??
        math.min(auto.seconds, video ? 1 / (2 * fps) : 1 / 250);
    label = video && secondsOf(shutter) != null
        ? shutter
        : _nearest(shutterSteps, secondsOf, want);
    target = secondsOf(label) ?? auto.seconds;
    final steps = video ? isoSteps : photoIsoSteps;
    final light = auto.iso * auto.seconds * math.pow(2, stops);
    // Too dark even at the highest ISO: expose longer, but never longer than
    // half a frame (photos: 1/125), because of motion blur.
    final slowest = video ? 1 / (2 * fps) : 1 / 125;
    var slowed = false;
    if (light / target > steps.last * 1.41 && target < slowest) {
      final longer = _nearest(
        [
          for (final l in shutterSteps)
            if ((secondsOf(l) ?? 1) <= slowest * 1.01) l,
        ],
        secondsOf,
        math.min(light / steps.last, slowest),
      );
      if (longer != null && secondsOf(longer)! > target) {
        label = longer;
        target = secondsOf(longer)!;
        slowed = true;
      }
    }
    final needed = light / target;
    final iso = _nearestInt(steps, needed);
    final clipped =
        needed < isoSteps.first / 1.41 || needed > steps.last * 1.41;
    return LockedExposure(
      iso: '$iso',
      shutter: label,
      auto: auto,
      clipped: clipped,
      slowed: slowed,
      gain: iso * target / (auto.iso * auto.seconds),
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
