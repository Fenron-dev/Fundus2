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
      final session = ContentSearchSession(vault);
      addTearDown(session.close);
      final first = await session.search('leuchtturm', {id}).toList();
      expect(first.last.hits.where((h) => h.kind == 'Buchtext'), hasLength(2));
      expect(first.length, greaterThan(1));
      expect(session.indexedFiles, 2);
      final again = await session.search('Hafen', {id}).toList();
      expect(again.last.hits, hasLength(2));
      expect(session.indexedFiles, 2);
      File(track.absolutePath).writeAsStringSync('Ein ganz neuer Text.');
      final changed = await session.search('Hafen', {id}).toList();
      expect(changed.last.hits, hasLength(1));
      expect(session.indexedFiles, 3);
      final hidden = await session.search('Hafen', {}).toList();
      expect(hidden.last.hits, isEmpty);
      File(
        track.absolutePath,
      ).writeAsStringSync('Anfang\n\nDer Leuchtturm am Hafen.');
      await vault.flushSidecarWrites();
      File('${media.path}/_fundus/meta.yaml')
        ..createSync(recursive: true)
        ..writeAsStringSync('title: [');
      final all = await vault.checkLibrary(works.map((w) => w.id).toSet());
      expect(
        all.map((e) => e.category),
        containsAll(['Identischer Inhalt', 'Dateischaden', 'Begleitdatei']),
      );
      expect(
        (await vault.checkLibrary({id})).map((e) => e.category),
        isNot(contains('Dateischaden')),
      );
      expect(await vault.checkLibrary({}), isEmpty);
    },
  );
}
