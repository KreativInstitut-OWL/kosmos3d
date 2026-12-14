import 'package:flutter_test/flutter_test.dart';
import 'package:kosmos3d/services/media_inventory.dart';

Map<String, dynamic> listing(Map<String, List<(String, int)>> dirs) => {
  'media': [
    for (final d in dirs.entries)
      {
        'd': d.key,
        'fs': [
          for (final f in d.value) {'n': f.$1, 'cre': '${f.$2}', 's': '10'},
        ],
      },
  ],
};

void main() {
  test('finds the new photo even when a video is listed last', () {
    final before = {
      for (final f in jpegsOf(
        listing({
          '100GOPRO': [('GOPR0001.JPG', 10), ('GX010002.MP4', 20)],
          '101GOPRO': [('GX010004.MP4', 40)],
        }),
      ))
        f.path,
    };
    expect(before, {'100GOPRO/GOPR0001.JPG'});
    final after = listing({
      '100GOPRO': [
        ('GOPR0001.JPG', 10),
        ('GOPR0005.JPG', 50),
        ('GX010002.MP4', 20),
      ],
      '101GOPRO': [('GX010004.MP4', 40)],
    });
    expect(newestNewJpeg(after, before)?.path, '100GOPRO/GOPR0005.JPG');
  });

  test('never returns an old photo, a video or fails on an empty card', () {
    final same = listing({
      '100GOPRO': [('GOPR0001.JPG', 10), ('GX010009.MP4', 90)],
    });
    expect(newestNewJpeg(same, {'100GOPRO/GOPR0001.JPG'}), isNull);
    expect(newestNewJpeg({'media': []}, {}), isNull);
    expect(newestNewJpeg(null, {}), isNull);
  });
}
