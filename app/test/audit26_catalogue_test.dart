import 'package:flutter/foundation.dart' show debugPrint;
import 'dart:io';
import 'package:fundus_core/fundus_core.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:fundus/data/library_controller.dart';
import 'package:fundus/data/discovery.dart';
import 'package:fundus/app/fundus_log.dart';

void main() {
  test('Clearing the log also clears its persisted entries', () async {
    final temp = await Directory.systemTemp.createTemp('fundus-logs-');
    addTearDown(() => temp.delete(recursive: true));
    final log = FundusLog.instance;
    await log.attach(temp);
    log.info('audit.example', {'work': 'Do not log title'});
    await log.flushPending();
    expect(log.render(), isNot(contains('Do not log title')));
    log.clear();
    await log.flushPending();
    expect(log.entries, isEmpty);
    expect(await log.file!.readAsString(), isNot(contains('audit.example')));
  });

  test(
    'Catalogue stress: refreshing a work while loading a catalogue must keep the latest edit',
    () async {
      final dir = await Directory.systemTemp.createTemp('fundus-measure-');
      final vault = await FundusLibrary.create(dir);
      try {
        vault.registerPeerSource(
          sourceId: 'bench',
          displayName: 'Test',
          libraryId: 'test',
          baseUrl: 'https://test.invalid',
        );
        vault.mirrorRemoteCatalogue(
          sourceId: 'bench',
          works: [
            for (var i = 0; i < 12000; i++)
              RemoteWorkRecord(
                id: 'work-$i',
                kind: 'movie',
                title: 'Film $i',
                author: 'Person ${i % 27}',
                files: [
                  RemoteFileRecord(
                    id: 'file-$i',
                    filename: 'Film $i.mp4',
                    extension: 'mp4',
                    position: 0,
                    sizeBytes: 123456,
                    durationMs: 60000,
                  ),
                ],
              ),
          ],
        );

        final controller = LibraryController();
        await controller.open(dir);
        final v = controller.library!;
        try {
          expect(controller.works, hasLength(12000));
          final ids = controller.works.map((w) => w.id).toSet();
          final timer = Stopwatch()..start();
          for (var i = 0; i < 3; i++) {
            timer.reset();
            final result = await v.catalogueSnapshot();
            debugPrint(
              'Worker ${result.works.length}: ${timer.elapsedMilliseconds} ms',
            );
            timer.reset();
            final names = v.workTitles(ids.toList());
            debugPrint(
              'Title batch ${names.length}: ${timer.elapsedMilliseconds} ms',
            );
            timer.reset();
            controller.refresh();
            debugPrint('Synchronous refresh: ${timer.elapsedMilliseconds} ms');
            timer.reset();
            controller.applyVisibility();
            debugPrint('Visibility: ${timer.elapsedMilliseconds} ms');
            timer.reset();
            final picks = recommendations(controller.works, const {});
            debugPrint(
              'Recommendations ${picks.length}: ${timer.elapsedMilliseconds} ms',
            );
            final groups = [
              for (var n = 0; n < 10; n++)
                Programme(GroupKind.shelf)..tag = 'Tag $n',
            ];
            timer.reset();
            final matches = groups.fold<int>(
              0,
              (n, g) => n + g.resolve(controller.works, const []).length,
            );
            debugPrint(
              '10 shelves ($matches): ${timer.elapsedMilliseconds} ms',
            );
          }
          timer.reset();
          final hits = await v.searchContent('Needle', ids);
          debugPrint(
            'Content search no match ${hits.hits.length}: ${timer.elapsedMilliseconds} ms',
          );
          var stale = 0;
          for (final ms in [15, 30, 50, 70, 100]) {
            final work = 'work-$ms';
            final reading = controller.refreshAsync();
            await Future<void>.delayed(Duration(milliseconds: ms));
            v.setFavourite(workId: work, favourite: true);
            controller.refreshWork(work);
            expect(controller.workById(work)!.summary.favourite, isTrue);
            await reading;
            expect(v.workSummary(work)!.favourite, isTrue);
            if (!controller.workById(work)!.summary.favourite) {
              debugPrint('Stale snapshot at $ms ms');
              stale++;
            }
          }
          expect(stale, 0);
        } finally {
          await v.shutdown();
          controller.dispose();
        }
      } finally {
        await vault.shutdown();
        await dir.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
