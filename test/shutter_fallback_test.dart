import 'package:flutter_test/flutter_test.dart';
import 'package:kosmos3d/services/gopro_service.dart';

void main() {
  const s = GoProSettings.shutter;
  test('1/480 falls back to 1/400 on a 25/50 fps camera', () {
    final offered = [
      s['Auto']!,
      s['1/50']!,
      s['1/100']!,
      s['1/200']!,
      s['1/400']!,
      s['1/800']!,
    ];
    expect(GoProService.nearestShutter('1/480', offered), (
      '1/400',
      s['1/400']!,
    ));
  });
  test(
    '1/480 falls back to 1/384 on a 24 fps camera when 1/400 is missing',
    () {
      final offered = [s['1/48']!, s['1/96']!, s['1/192']!, s['1/384']!];
      expect(GoProService.nearestShutter('1/480', offered)?.$1, '1/384');
    },
  );
  test('Auto only: no fallback', () {
    expect(GoProService.nearestShutter('1/480', [s['Auto']!]), isNull);
    expect(GoProService.nearestShutter('Auto', [s['1/400']!]), isNull);
  });

  test('photo mode uses its own shutter steps', () {
    const steps = GoProSettings.photoShutter;
    final offered = steps.values.toList();
    expect(GoProService.nearestShutter('1/480', offered, steps)?.$1, '1/500');
    expect(GoProService.nearestShutter('1/60', offered, steps)?.$1, '1/125');
  });
}
