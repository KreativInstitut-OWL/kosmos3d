/// Expand documented GoPro photo groups. The group `s` is a member count,
/// whereas a standalone entry's `s` is a byte length.
List<Map<String, dynamic>> expandMediaEntries(List<dynamic> entries) {
  final result = <String, Map<String, dynamic>>{};
  for (final raw in entries) {
    final entry = Map<String, dynamic>.from(raw as Map);
    final filename = entry['n']?.toString() ?? '';
    if (!RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(filename) ||
        filename == '.' ||
        filename == '..') {
      throw const FormatException('Invalid camera media filename');
    }
    final members = <Map<String, dynamic>>[];
    if (entry.containsKey('g')) {
      final first = int.tryParse('${entry['b']}'),
          last = int.tryParse('${entry['l']}');
      final match = RegExp(
        r'^(.*?)(\d{4})(\.[A-Za-z0-9]+)$',
      ).firstMatch(filename);
      if (match == null ||
          first == null ||
          last == null ||
          first < 0 ||
          last < first ||
          last > 9999 ||
          int.parse(match[2]!) != first ||
          !['b', 'c', 'n', 't'].contains(entry['t'])) {
        throw FormatException(
          'Unsupported grouped media: $filename. Import this group with an SD-card reader.',
        );
      }
      final missing = (entry['m'] as List? ?? [])
          .map((v) => int.tryParse('$v'))
          .toSet();
      for (var i = first; i <= last; i++) {
        if (!missing.contains(i)) {
          members.add({
            ...entry,
            'n': '${match[1]}${i.toString().padLeft(4, '0')}${match[3]}',
            's': 0,
          });
        }
      }
      // `s` should equal the member count, but HERO13 firmware reports other
      // values for some groups. Every member is fetched and verified on its
      // own, so a mismatch is flagged instead of blocking the whole camera.
      final count = int.tryParse('${entry['s']}');
      if (count != null && count != members.length) {
        for (final member in members) {
          member['inventoryMismatch'] = true;
        }
      }
    } else {
      members.add(entry);
    }
    for (final member in members) {
      result[member['n'] as String] = member;
      if ('${member['raw']}' == '1' &&
          (member['n'] as String).toLowerCase().endsWith('.jpg')) {
        final rawName = (member['n'] as String).replaceFirst(
          RegExp(r'\.[^.]+$'),
          '.GPR',
        );
        result[rawName] = {...member, 'n': rawName, 's': 0};
      }
    }
  }
  return result.values.toList();
}

/// JPEG files in a `/gopro/media/list` answer, as "100GOPRO/GOPR0001.JPG".
List<({String path, int created})> jpegsOf(Map<String, dynamic>? listing) => [
  for (final dir in (listing?['media'] as List? ?? const []))
    for (final f in expandMediaEntries((dir as Map)['fs'] as List? ?? const []))
      if ('${f['n']}'.toUpperCase().endsWith('.JPG'))
        (
          path: '${dir['d']}/${f['n']}',
          created: int.tryParse('${f['cre']}') ?? 0,
        ),
];

/// The newest JPEG that was not there [before], or null.
({String path, int created})? newestNewJpeg(
  Map<String, dynamic>? listing,
  Set<String> before,
) {
  ({String path, int created})? newest;
  for (final f in jpegsOf(listing)) {
    if (before.contains(f.path)) continue;
    if (newest == null || f.created >= newest.created) newest = f;
  }
  return newest;
}
