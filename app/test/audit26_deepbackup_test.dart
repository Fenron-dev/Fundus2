import 'package:flutter/foundation.dart' show debugPrint;
import 'dart:io';
import 'package:archive/archive_io.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fundus/app/app_settings.dart';
import 'package:fundus/app/vault_access.dart';
import 'package:fundus/data/library_controller.dart';
import 'package:fundus/data/vault_backups.dart';
import 'package:fundus_core/fundus_core.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('Daten', () {
    late Directory temp;
    late Directory folder;
    late Directory root;
    late FundusLibrary v;
    late String workId;
    late File f;
    late LibraryController library;
    late AppSettings settings;
    late VaultBackups backups;
    setUp(() async {
      temp = await Directory.systemTemp.createTemp('fundus-check-');
      folder = Directory('${temp.path}/backups')..createSync();
      root = Directory('${temp.path}/vault')..createSync();
      f = File('${root.path}/Documents/Buch.pdf')
        ..createSync(recursive: true)
        ..writeAsBytesSync([4, 3, 2, 1]);
      final original = await FundusLibrary.create(root);
      await original.index().drain<void>();
      await original.shutdown();
      library = LibraryController();
      await library.open(root);
      v = library.library!;
      workId = v.listWorks().single.id;
      settings = AppSettings.inMemory();
      backups = VaultBackups(settings, library, const OpenVaultAccess());
      await v.saveWorkNote(workId, 'Version 1');
      await v.flushSidecarWrites();
    });
    tearDown(() async {
      backups.dispose();
      await library.library?.shutdown();
      library.dispose();
      await temp.delete(recursive: true);
    });
    test(
      'Android streams a verified backup and removes staging on cancellation and success',
      () async {
        const channel = MethodChannel('dev.fundus/android_storage_access');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        for (final accept in [false, true]) {
          late File exported;
          messenger.setMockMethodCallHandler(channel, (call) async {
            expect(call.method, 'exportBackup');
            exported = File(call.arguments['path'] as String);
            expect(await exported.length(), greaterThan(0));
            final sample = await FundusLibrary.probeBackup(
              exported,
              compareWith: root,
            );
            expect(sample.missingMedia, 0);
            expect(sample.compared, 1);
            expect(sample.different, 0);
            expect(sample.works, 1);
            expect(sample.notes, 1);
            expect(sample.sidecars, greaterThan(0));
            return accept;
          });
          expect(await backups.exportAndroid(v, temp), accept);
          expect(await exported.exists(), isFalse);
        }
      },
    );
    test('Rebackup einer Wiederherstellung vor Medienrückkopie', () async {
      final one = File('${folder.path}/v1.zip');
      final two = File('${folder.path}/v2.zip');
      await v.backupTo(one);
      final opened = await FundusLibrary.open(
        await FundusLibrary.restoreBackup(one, temp),
      );
      await opened.backupTo(two);
      await opened.shutdown();
      final recovered = await FundusLibrary.restoreBackup(two, temp);
      final listed = await recovered
          .list(recursive: true)
          .map((e) => e.path.split('/').last)
          .toList();
      debugPrint('Rebackup restore: $listed');
      expect(listed, contains('notes.md'));
    });
    test('Quellmedium vorübergehend nicht verfügbar', () async {
      final file = File('${folder.path}/missing.zip');
      await f.rename('${temp.path}/temporarily-away.pdf');
      final src = await root
          .list(recursive: true)
          .where((e) => e.path.endsWith('/notes.md'))
          .toList();
      expect(src, hasLength(1));
      await v.backupTo(file);
      final recovered = await FundusLibrary.restoreBackup(file, temp);
      final listed = await recovered
          .list(recursive: true)
          .map((e) => e.path.split('/').last)
          .toList();
      debugPrint('Offline backup restore: $listed');
      expect(listed, contains('notes.md'));
    });
    test(
      'Restored clone starts old plan and retires newer original data',
      () async {
        final old = File('${temp.path}/old.zip');
        await v.backupTo(old);
        await v.saveWorkNote(workId, 'Newer data');
        await backups.configure(v, folder: folder, days: 1, keep: 3);
        await backups.check(now: DateTime.utc(2026, 1, 1));
        final before = folder.listSync().whereType<File>().single;
        final original = await FundusLibrary.open(
          await FundusLibrary.restoreBackup(before, temp),
        );
        expect(original.loadAnnotations(workId).notes.length, 2);
        await original.shutdown();
        final older = await FundusLibrary.restoreBackup(old, temp);
        await library.open(older);
        expect(library.library!.manifest.libraryId, v.manifest.libraryId);
        for (final day in [2, 3, 4]) {
          await backups.check(now: DateTime.utc(2026, 1, day));
        }
        final after = folder.listSync().whereType<File>().first;
        final afterVault = await FundusLibrary.open(
          await FundusLibrary.restoreBackup(after, temp),
        );
        debugPrint(
          'Newer original backup retained: ${before.existsSync()} ; new automatic backup notes: ${afterVault.loadAnnotations(workId).notes.length}',
        );
        await afterVault.shutdown();
        expect(before.existsSync(), isTrue);
      },
    );
    test(
      'Restore reports success with empty index and valid manifest',
      () async {
        final empty = File('${temp.path}/empty')..createSync();
        final archive = File('${folder.path}/db.zip');
        final z = ZipFileEncoder()..create(archive.path);
        await z.addFile(
          File('${v.root.path}/.library/version.json'),
          '.library/version.json',
        );
        await z.addFile(empty, '.library/index.db');
        z.close();
        final Directory restored;
        try {
          restored = await FundusLibrary.restoreBackup(archive, temp);
        } on FormatException {
          return;
        }
        final test = await FundusLibrary.open(restored);
        debugPrint(
          'Restored despite empty index. Work count: ${test.listWorks().length}',
        );
        await test.shutdown();
        fail('Empty index reported as valid');
      },
    );
  });
}
