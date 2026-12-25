import 'dart:io';
import 'package:fundus_core/fundus_core.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  test('schema 28 keeps the latest work vote and preserves progress', () async {
    final root = await Directory.systemTemp.createTemp('fundus-28-');
    addTearDown(() => root.delete(recursive: true));
    final dir = Directory('${root.path}/Documents')..createSync();
    File('${dir.path}/Test.pdf').writeAsBytesSync([1, 2, 3]);
    final v = await FundusLibrary.create(root);
    await v.index().drain<void>();
    final id = v.listWorks().single.id;
    final file = v.playbackTracks(id).single.fileId;
    v.saveProgress(
      workId: id,
      fileId: file,
      position: const Duration(seconds: 17),
    );
    await v.shutdown();
    final old = sqlite3.open('${root.path}/.library/index.db');
    old.execute('DROP INDEX work_vote');
    old.execute('DROP TRIGGER remove_file_votes');
    old.execute('DROP TABLE rating_deletions');
    old.execute(
      "INSERT INTO ratings VALUES ('a',?,NULL,'default',1,5),('b',?,NULL,'default',-1,15),('c',?,?,'default',1,30)",
      [id, id, id, file],
    );
    old.userVersion = 28;
    old.close();
    final db = FundusDatabase.openFile(File('${root.path}/.library/index.db'));
    addTearDown(db.close);
    expect(db.userVersion, FundusDatabase.schemaVersion);
    expect(db.loadProgress(id)?.position.numericValue, 17);
    expect(
      db.loadAnnotations(id).ratings.map((r) => r.id),
      unorderedEquals(['b', 'c']),
    );
    db.deleteRating(workId: id);
    expect(db.loadAnnotations(id).deletedRatings, contains(''));
    db.setRating(workId: id, value: 1, updatedAt: DateTime.utc(2000));
    expect(db.loadAnnotations(id).ratings.single.fileId, file);
  });
  test('revision pages include 501 tied positions and late arrivals', () {
    final db = FundusDatabase.inMemory();
    addTearDown(db.close);
    db.rawExecute('PRAGMA foreign_keys=OFF');
    void save(int i, DateTime at) {
      db.saveMediaProgress(
        workId: 'work$i',
        fileId: 'file$i',
        position: MediaPosition(
          kind: MediaPositionKind.page,
          numericValue: 3,
          fileId: 'file$i',
        ),
        deviceId: 'phone',
        operationId: FundusId.generate(),
        updatedAt: at,
        finished: false,
      );
    }

    for (var i = 0; i < 501; i++) {
      save(i, DateTime.utc(2025));
    }
    var cursor = 0;
    final seen = <String>{};
    while (true) {
      final page = db.progressPage(cursor);
      if (page.isEmpty) break;
      expect(page.length, lessThanOrEqualTo(25));
      for (final row in page) {
        expect(row.cursor, greaterThan(cursor));
        cursor = row.cursor;
        seen.add(row.workId);
      }
    }
    expect(seen, hasLength(501));
    save(2, DateTime.utc(2024));
    expect(db.progressPage(cursor).single.workId, 'work2');
  });
}
