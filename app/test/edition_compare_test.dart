import 'package:flutter_test/flutter_test.dart';
import 'package:fundus/features/work/edition_compare.dart';

void main() {
  test(
    'edition mapping prefers unique chapter titles, flags duplicates and bounds guesses',
    () {
      final m = ChapterMatcher(['Hafen', '02 Nebel', 'Hafen']);
      expect(m.match('Kapitel 7 · Nebel', 0), (index: 1, exact: true));
      expect(m.match('Hafen', 1), (index: 1, exact: false));
      expect(m.match('Regen', 5), (index: 2, exact: false));
      expect(ChapterMatcher([]).match('Hafen', 2).index, -1);
    },
  );
}
