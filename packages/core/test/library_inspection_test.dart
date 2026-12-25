import 'dart:io';
import 'package:fundus_core/fundus_core.dart';
import 'package:test/test.dart';

void main() {
  test(
    'only requested works contribute content, anchors and file findings',
    () async {
      final root = await Directory.systemTemp.createTemp('fundus-inspect-');
      addTearDown(() => root.delete(recursive: true));
      final media = Directory('${root.path}/Webnovels/Roman')
        ..createSync(recursive: true);
      for (final name in ['Teil 1', 'Teil 2']) {
        File(
          '${media.path}/$name.txt',
        ).writeAsStringSync('Anfang\n\nDer Leuchtturm am Hafen.');
      }
      File('${root.path}/Manga/Teil 1.cbz')
        ..createSync(recursive: true)
        ..writeAsStringSync('kaputt');
      final vault = await FundusLibrary.create(root);
      addTearDown(vault.shutdown);
      await vault.index().drain<void>();
      final works = vault.listWorks();
      final id = works.firstWhere((w) => w.sourcePath.contains('Roman')).id;
      final track = vault.playbackTracks(id).first;
      await vault.saveWorkNote(id, 'Ein Leuchtturm');
      await vault.addBookmark(
        workId: id,
        fileId: track.fileId,
        position: const Duration(seconds: 17),
        label: 'Leuchtturm',
      );
      final result = await vault.searchContent('leuchtturm', {id});
      expect(result.hits.where((h) => h.kind == 'Buchtext'), hasLength(2));
      expect(
        result.hits.firstWhere((h) => h.kind == 'Buchtext').position!.elementId,
        isNotNull,
      );
      expect(
        result.hits
            .firstWhere((h) => h.kind == 'Lesezeichen')
            .position!
            .numericValue,
        17,
      );
      expect(result.hits.where((h) => h.kind == 'Notiz'), hasLength(1));
      expect((await vault.searchContent('leuchtturm', {})).hits, isEmpty);
      final all = await vault.checkLibrary(works.map((w) => w.id).toSet());
      expect(
        all.map((e) => e.category),
        containsAll(['Identischer Inhalt', 'Dateischaden']),
      );
      expect(
        (await vault.checkLibrary({id})).map((e) => e.category),
        isNot(contains('Dateischaden')),
      );
      expect(await vault.checkLibrary({}), isEmpty);
    },
  );
}
