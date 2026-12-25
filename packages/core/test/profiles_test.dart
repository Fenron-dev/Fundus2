import 'dart:io';
import 'package:fundus_core/fundus_core.dart';
import 'package:test/test.dart';

void main() {
  test(
    'different handles isolate personal state including sidecars and worker snapshots',
    () async {
      final root = await Directory.systemTemp.createTemp('fundus-family-');
      addTearDown(() => root.delete(recursive: true));
      final media = Directory('${root.path}/Manga')
        ..createSync(recursive: true);
      File('${media.path}/Chapter 1.cbz').writeAsBytesSync([80, 75]);
      final first = await FundusLibrary.create(root);
      addTearDown(first.shutdown);
      await first.index().drain<void>();
      final id = first.listWorks().single.id;
      final file = first.playbackTracks(id).single.fileId;
      final key = await first.saveProfile('Alex');
      final second = await FundusLibrary.open(root, profileId: key);
      addTearDown(second.shutdown);
      first.setFavourite(workId: id, favourite: true);
      first.saveProgress(
        workId: id,
        fileId: file,
        position: const Duration(seconds: 11),
        checkpoint: true,
      );
      await first.saveWorkNote(id, 'Standard');
      await first.setRating(workId: id, value: 1);
      expect(second.listWorks().single.favourite, isFalse);
      expect(second.loadProgress(id), isNull);
      expect(second.loadAnnotations(id).ratings, isEmpty);
      expect(second.loadAnnotations(id).notes, isEmpty);
      second.saveProgress(
        workId: id,
        fileId: file,
        position: const Duration(seconds: 23),
        checkpoint: true,
      );
      second.setFileFinished(workId: id, fileId: file, finished: true);
      await second.setRating(workId: id, value: -1);
      await second.saveWorkNote(id, 'Alex');
      await second.flushSidecarWrites();
      await first.flushSidecarWrites();
      expect(first.finishedFiles(id), isEmpty);
      expect(first.loadAnnotations(id).ratings.single.value, 1);
      expect(first.loadAnnotations(id).notes.single.markdown, 'Standard');
      expect(first.loadProgress(id)!.position.numericValue, 11);
      expect(second.loadProgress(id)!.position.numericValue, 23);
      expect(
        (await second.catalogueSnapshot()).works.single.favourite,
        isFalse,
      );
      expect((await first.catalogueSnapshot()).works.single.favourite, isTrue);
      expect(
        await root
            .list(recursive: true)
            .where((file) => file.path.endsWith('progress.json'))
            .length,
        2,
      );
      expect((await first.profiles())[key], 'Alex');
      await expectLater(first.saveProfile('Alex'), throwsFormatException);
    },
  );
}
