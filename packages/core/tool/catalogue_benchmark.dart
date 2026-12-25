import 'dart:async';
import 'dart:io';
import 'package:fundus_core/fundus_core.dart';

Future<void> main() async {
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
    var ticks = 0;
    final heartbeat = Timer.periodic(
      const Duration(milliseconds: 10),
      (_) => ticks++,
    );
    final watch = Stopwatch()..start();
    final data = await vault.catalogueSnapshot();
    watch.stop();
    heartbeat.cancel();
    if (data.works.length != 12000) throw StateError('Unvollständiger Katalog');
    stdout.writeln(
      '12000 works: ${watch.elapsedMilliseconds} ms worker, $ticks x 10 ms foreground ticks',
    );
    watch
      ..reset()
      ..start();
    for (var i = 0; i < 50; i++) {
      if (vault.workSummary('work-$i')?.title != 'Film $i') {
        throw StateError('Falscher Titel');
      }
    }
    stdout.writeln('50 title lookups: ${watch.elapsedMilliseconds} ms');
    final ids = data.works.map((w) => w.id).toList();
    watch
      ..reset()
      ..start();
    final titles = vault.workTitles(ids);
    watch.stop();
    if (titles.length != ids.length ||
        data.works.any((w) => titles[w.id] != w.title)) {
      throw StateError('Unvollständige Titelliste');
    }
    stdout.writeln('12000 journal titles: ${watch.elapsedMilliseconds} ms');
  } finally {
    await vault.shutdown();
    await dir.delete(recursive: true);
  }
}
