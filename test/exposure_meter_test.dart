import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:kosmos3d/services/capture_options.dart';
import 'package:kosmos3d/services/exposure_meter.dart';

/// Minimal JPEG: SOI, APP1 Exif with IFD0 -> Exif IFD (ISO, ExposureTime).
Uint8List jpeg({
  required int iso,
  required int num,
  required int den,
  bool little = true,
}) {
  final t = <int>[];
  void u16(int v) => t.addAll(little ? [v & 255, v >> 8] : [v >> 8, v & 255]);
  void u32(int v) => t.addAll(
    little
        ? [v & 255, (v >> 8) & 255, (v >> 16) & 255, v >> 24]
        : [v >> 24, (v >> 16) & 255, (v >> 8) & 255, v & 255],
  );
  t.addAll(little ? [0x49, 0x49] : [0x4D, 0x4D]);
  u16(42);
  u32(8); // IFD0 at 8
  // IFD0: one entry, ExifIFD pointer -> 26
  u16(1);
  u16(0x8769);
  u16(4);
  u32(1);
  u32(26);
  u32(0);
  // Exif IFD at 26: ISO (SHORT), ExposureTime (RATIONAL at 56)
  u16(2);
  u16(0x8827);
  u16(3);
  u32(1);
  u16(iso);
  u16(0);
  u16(0x829A);
  u16(5);
  u32(1);
  u32(56);
  u32(0);
  u32(num);
  u32(den);
  final app1 = [...'Exif'.codeUnits, 0, 0, ...t];
  final len = app1.length + 2;
  return Uint8List.fromList([
    0xFF, 0xD8, 0xFF, 0xE1, len >> 8, len & 255, ...app1, //
    0xFF, 0xDA, 0, 2,
  ]);
}

/// Big-endian EXIF like a GoPro's: empty IFD0 linking to an IFD1 thumbnail.
Uint8List withThumbnail(List<int> thumb, {int? length}) {
  List<int> u16(int v) => [v >> 8, v & 255];
  List<int> u32(int v) => [...u16(v >> 16), ...u16(v & 65535)];
  final t = [
    0x4D, 0x4D, ...u16(42), ...u32(8), //
    ...u16(0), ...u32(14), // IFD0: no entries, next IFD at 14
    ...u16(2),
    ...u16(0x201), ...u16(4), ...u32(1), ...u32(44),
    ...u16(0x202), ...u16(4), ...u32(1), ...u32(length ?? thumb.length),
    ...u32(0),
    ...thumb,
  ];
  final app1 = [...'Exif'.codeUnits, 0, 0, ...t];
  return Uint8List.fromList([
    0xFF, 0xD8, 0xFF, 0xE1, ...u16(app1.length + 2), ...app1, //
    0xFF, 0xDA, 0, 2,
  ]);
}

void main() {
  test('finds the picture embedded in the photo', () {
    const thumb = [0xFF, 0xD8, 1, 2, 3, 0xFF, 0xD9];
    expect(readExifThumbnail(withThumbnail(thumb)), thumb);
    // Cut off, not a JPEG, or no second directory: no picture, no crash.
    expect(readExifThumbnail(withThumbnail(thumb, length: 900)), isNull);
    expect(readExifThumbnail(withThumbnail([1, 2, 3, 4, 5])), isNull);
    expect(readExifThumbnail(jpeg(iso: 400, num: 1, den: 120)), isNull);
  });

  test('reads ISO and exposure time, both byte orders', () {
    expect(readExifExposure(jpeg(iso: 400, num: 1, den: 120)), (
      iso: 400,
      seconds: 1 / 120,
    ));
    final big = readExifExposure(
      jpeg(iso: 1600, num: 1, den: 30, little: false),
    );
    expect(big?.iso, 1600);
    expect(big?.seconds, closeTo(1 / 30, 1e-9));
  });

  test('no EXIF: null', () {
    expect(
      readExifExposure(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xDA])),
      isNull,
    );
    expect(readExifExposure(Uint8List.fromList([1, 2, 3])), isNull);
  });

  test('video: keeps brightness at the scan shutter', () {
    // Auto: ISO 200 at 1/60. At 1/240 that needs 4x the ISO: 800.
    final lock = LockedExposure.fromAuto(
      (iso: 200, seconds: 1 / 60),
      video: true,
      shutter: '1/240',
      shutterSteps: CaptureOptions.shutter,
    );
    expect((lock.iso, lock.shutter, lock.clipped), ('800', '1/240', false));
  });

  test('video without fixed shutter: at most 1/(2 x fps)', () {
    final lock = LockedExposure.fromAuto(
      (iso: 100, seconds: 1 / 30),
      video: true,
      shutter: 'Auto',
      fps: 30,
      shutterSteps: CaptureOptions.shutter,
    );
    expect((lock.iso, lock.shutter), ('200', '1/60'));
  });

  test('photo: ISO and shutter fixed, too dark flagged', () {
    // ISO 320 at 1/60 is ISO 1333 at 1/250, the slowest without blur.
    final photo = LockedExposure.fromAuto(
      (iso: 320, seconds: 1 / 60),
      video: false,
      shutter: 'Auto',
      shutterSteps: CaptureOptions.photoShutter,
    );
    expect((photo.iso, photo.shutter), ('1600', '1/250'));
    final dark = LockedExposure.fromAuto(
      (iso: 6400, seconds: 1 / 15),
      video: true,
      shutter: '1/480',
      shutterSteps: CaptureOptions.shutter,
    );
    expect((dark.iso, dark.clipped), ('6400', true));
    expect((dark.shutter, dark.slowed), ('1/60', true));
    // ISO 1600 at 1/30 needs 25600 at 1/480; ISO 6400 is enough at 1/120.
    final dim = LockedExposure.fromAuto(
      (iso: 1600, seconds: 1 / 30),
      video: true,
      shutter: '1/480',
      shutterSteps: CaptureOptions.shutter,
    );
    expect((dim.iso, dim.shutter, dim.clipped), ('6400', '1/120', false));
  });

  test('a dark room with lamps is exposed brighter', () {
    Uint8List pixels(int room, int lamps) => Uint8List.fromList([
      for (var i = 0; i < 100; i++)
        for (var c = 0; c < 4; c++) c == 3 ? 255 : (i < lamps ? 255 : room),
    ]);
    expect(stopsFromPixels(pixels(30, 5)), closeTo(3.7, 0.4));
    expect(stopsFromPixels(pixels(100, 5)), 0);
    final lock = LockedExposure.fromAuto(
      (iso: 400, seconds: 1 / 960),
      video: true,
      shutter: '1/480',
      stops: 3,
    );
    expect(lock.iso, '1600');
    expect(lock.gain, closeTo(8, 0.1));
  });
}
