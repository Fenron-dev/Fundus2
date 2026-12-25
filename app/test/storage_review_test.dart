import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:fundus_core/fundus_core.dart';

void main() {
  late Directory temp;
  late Directory folder;
  late FundusLibrary v;
  late String workId;
  late String fileId;
  Future<void> prepare(String title) async {
    temp = await Directory.systemTemp.createTemp('fundus-review-restore-');
    addTearDown(() => temp.delete(recursive: true));
    final root = await temp.createTemp('vault-');
    folder = Directory('${root.path}/Hörbücher/Autor/$title')
      ..createSync(recursive: true);
    File('${folder.path}/01 - Anfang.mp3').writeAsBytesSync(List.filled(64, 1));
    v = await FundusLibrary.create(root);
    addTearDown(v.shutdown);
    await v.index().drain<void>();
    workId = v.listWorks().single.id;
    fileId = v.playbackTracks(workId).single.fileId;
  }

  for (final title in ['Band 1', 'Band #1', 'Band %25']) {
    test('backup preserves all portable metadata for $title', () async {
      await prepare(title);
      v.saveProgress(
        workId: workId,
        fileId: fileId,
        position: const Duration(seconds: 17),
        checkpoint: true,
      );
      await v.setRating(workId: workId, fileId: fileId, value: 1);
      await v.flushSidecarWrites();
      final backup = File('${temp.path}/review.zip');
      await v.backupTo(backup);
      final restored = await FundusLibrary.restoreBackup(backup, temp);
      final copy = await FundusLibrary.open(restored);
      addTearDown(copy.shutdown);
      expect(copy.loadProgress(workId)?.position.numericValue, 17);
      for (final name in [
        'progress.json',
        'bookmarks.yaml',
        'notes.md',
        'meta.yaml',
      ]) {
        final source = File('${folder.path}/_fundus/$name');
        final target = File(
          '${restored.path}/Hörbücher/Autor/$title/_fundus/$name',
        );
        expect(await source.exists(), isTrue);
        expect(
          await target.exists(),
          isTrue,
          reason: 'Missing $name in $title',
        );
        expect(await target.readAsBytes(), await source.readAsBytes());
      }
    });
  }
  test(
    'encrypted backups hide names and require the matching password',
    () async {
      await prepare('PrivateBand');
      await v.saveWorkNote(workId, 'Testnotiz');
      final backup = File('${temp.path}/review.zip');
      const password = 'Test für Fundus 2026';
      await v.backupTo(backup, password: password);
      expect(
        String.fromCharCodes(await backup.readAsBytes()),
        isNot(contains('PrivateBand')),
      );
      for (final wrong in [null, 'anderes Passwort']) {
        await expectLater(
          FundusLibrary.restoreBackup(backup, temp, password: wrong),
          throwsA(anything),
        );
        expect(
          temp.listSync().where((e) => e.path.contains('fundus-restored-')),
          isEmpty,
        );
      }
      final restored = await FundusLibrary.restoreBackup(
        backup,
        temp,
        password: password,
      );
      final copy = await FundusLibrary.open(restored);
      addTearDown(copy.shutdown);
      expect(copy.loadAnnotations(workId).note, 'Testnotiz');
    },
  );
  test(
    'backup refuses an external sidecar folder and preserves prior output',
    () async {
      await prepare('Band 1');
      await v.flushSidecarWrites();
      final sidecar = Directory('${folder.path}/_fundus');
      final external = Directory('${temp.path}/separate')..createSync();
      if (await sidecar.exists()) await sidecar.rename('${temp.path}/original');
      await Link(sidecar.path).create(external.path);
      final target = File('${temp.path}/backup.zip')
        ..writeAsStringSync('previous');
      await expectLater(v.backupTo(target), throwsFormatException);
      expect(target.readAsStringSync(), 'previous');
    },
    skip: Platform.isWindows,
  );

  test('changing a work rating replaces the previous vote', () async {
    await prepare('Band 1');
    await v.setRating(workId: workId, value: 1);
    await v.setRating(workId: workId, value: -1);
    expect(v.loadAnnotations(workId).ratings.map((r) => r.value), [-1]);
  });
}
