import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:fundus/app/app_settings.dart';
import 'package:fundus/app/vault_access.dart';
import 'package:fundus/data/library_controller.dart';
import 'package:fundus/data/vault_backups.dart';
import 'package:fundus_core/fundus_core.dart';

void main() {
  late Directory temp;
  late Directory folder;
  late FundusLibrary vault;
  late LibraryController library;
  late AppSettings settings;
  late VaultBackups backups;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('fundus-backup-tests-');
    folder = Directory('${temp.path}/backups')..createSync();
    final root = Directory('${temp.path}/vault');
    final media = Directory('${root.path}/Documents')
      ..createSync(recursive: true);
    File('${media.path}/Public.pdf').writeAsBytesSync([1, 2, 3]);
    File('${media.path}/Private.pdf').writeAsBytesSync([4, 5, 6]);
    final v = await FundusLibrary.create(root);
    await v.index().drain<void>();
    await v.shutdown();
    library = LibraryController();
    await library.open(root);
    vault = library.library!;
    settings = AppSettings.inMemory();
    backups = VaultBackups(settings, library, const OpenVaultAccess());
  });
  tearDown(() async {
    backups.dispose();
    await vault.shutdown();
    library.dispose();
    await temp.delete(recursive: true);
  });
  test(
    'automatic retention only removes verified outputs of this plan',
    () async {
      final manual = File(
        '${folder.path}/fundus-auto-${FundusId.generate()}.zip',
      )..writeAsStringSync('external');
      await backups.configure(
        vault,
        folder: folder,
        days: 1,
        keep: 2,
        password: 'Testpasswort privat',
      );
      final now = DateTime.utc(2025, 2);
      await backups.check(now: now);
      expect(settings.backupState(vault.manifest.libraryId)['error'], isNull);
      expect(folder.listSync(), hasLength(2));
      await backups.check(now: now.add(const Duration(hours: 2)));
      expect(folder.listSync(), hasLength(2));
      for (final n in [1, 2]) {
        await backups.check(now: now.add(Duration(days: n)));
      }
      expect(folder.listSync(), hasLength(3));
      expect(manual.readAsStringSync(), 'external');
      final files = folder.listSync().map((e) => e.path).toSet();
      await settings.saveBackupPassword(vault.manifest.libraryId, null);
      await backups.check(force: true);
      expect(
        settings.backupState(vault.manifest.libraryId)['error'],
        isNotNull,
      );
      expect(folder.listSync().map((e) => e.path).toSet(), files);
      await backups.disable(vault);
      expect(
        settings.backupState(vault.manifest.libraryId)['enabled'],
        isFalse,
      );
    },
  );
  test('an active backup owns its plan until verification finishes', () async {
    await backups.configure(vault, folder: folder, days: 7, keep: 3);
    final running = backups.check(force: true);
    await expectLater(backups.disable(vault), throwsStateError);
    await running;
    expect(settings.backupState(vault.manifest.libraryId)['enabled'], isTrue);
    await backups.disable(vault);
  });
  test('clean copy omits private state and refuses protected works', () async {
    final work = vault.listWorks().firstWhere((w) => w.title == 'Public');
    final private = vault.listWorks().firstWhere((w) => w.title == 'Private');
    await vault.updateWorkMetadata(
      workId: private.id,
      title: private.title,
      authors: ['Test'],
      contentSensitivity: 'adult_explicit',
    );
    await vault.saveWorkNote(work.id, 'Not for sharing');
    await vault.setRating(workId: work.id, value: 1);
    await expectLater(
      vault.shareCopy(folder, {work.id, private.id}),
      throwsFormatException,
    );
    expect(folder.listSync(), isEmpty);
    final copy = await FundusLibrary.open(
      await vault.shareCopy(folder, {work.id}),
    );
    try {
      final shared = copy.listWorks().single;
      expect(shared.title, 'Public');
      expect(copy.manifest.libraryId, isNot(vault.manifest.libraryId));
      expect(copy.loadAnnotations(shared.id).notes, isEmpty);
      expect(copy.loadAnnotations(shared.id).ratings, isEmpty);
    } finally {
      await copy.shutdown();
    }
  });
}
