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

void main() {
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

  test('photo: ISO fixed at the auto value, too dark flagged', () {
    final photo = LockedExposure.fromAuto((
      iso: 320,
      seconds: 1 / 50,
    ), video: false);
    expect((photo.iso, photo.shutter), ('400', null));
    final dark = LockedExposure.fromAuto(
      (iso: 6400, seconds: 1 / 15),
      video: true,
      shutter: '1/480',
      shutterSteps: CaptureOptions.shutter,
    );
    expect((dark.iso, dark.clipped), ('6400', true));
  });
}
