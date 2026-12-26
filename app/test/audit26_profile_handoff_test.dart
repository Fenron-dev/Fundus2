import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:fundus/app/fundus_scope.dart';
import 'package:fundus/app/app_settings.dart';
import 'package:fundus/data/library_controller.dart';
import 'package:fundus/data/protection.dart';
import 'package:fundus_core/fundus_core.dart';

void main() {
  late Directory root;
  late LibraryController library;
  late AppSettings settings;
  late ProtectionController protection;
  late String user;
  late String id;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('fundus-check-family-');
    final f = File('${root.path}/Documents/Buch.pdf')
      ..createSync(recursive: true);
    await f.writeAsBytes([1, 2, 3]);
    final v = await FundusLibrary.create(root);
    await v.index().drain<void>();
    final w = v.listWorks().single;
    id = w.id;
    user = await v.saveProfile('Zweites Profil');
    await v.updateWorkMetadata(
      workId: id,
      title: w.title,
      authors: ['Name'],
      contentSensitivity: 'adult_explicit',
    );
    await v.shutdown();
    settings = AppSettings.inMemory();
    protection = ProtectionController(settings: settings);
    await protection.setMode(ProtectionMode.hide);
    await protection.unlockAuthenticatedSession();
    library = LibraryController()..hides = protection.hides;
    await library.open(root);
  });
  tearDown(() async {
    protection.dispose();
    await library.library?.shutdown();
    library.dispose();
    await root.delete(recursive: true);
  });
  testWidgets('Privacy state on profile handoff', (tester) async {
    final key = GlobalKey<FundusScopeState>();
    await tester.pumpWidget(
      MaterialApp(
        home: FundusScope(
          key: key,
          settings: settings,
          library: library,
          protection: protection,
          child: const SizedBox.expand(),
        ),
      ),
    );
    expect(protection.isUnlocked, isTrue);
    expect(library.works.single.summary.isHhh, isTrue);
    await tester.runAsync(() async {
      await key.currentState!.switchProfile(user);
    });
    final unlocked = protection.isUnlocked;
    final visible = library.works.length;
    expect(library.library!.profileId, user);
    debugPrint('Second profile: unlocked=$unlocked visible=$visible');
    await tester.pumpWidget(const SizedBox.shrink());
    expect(unlocked, isFalse);
    expect(visible, 0);
  });
  test('Dashboard work visibility in second profile', () async {
    final primary = library.library!.profileKey;
    await settings.setDashboardWorkVisible(primary, id, false);
    expect(settings.dashboardHiddenWorkIds(primary), contains(id));
    await library.switchProfile(user);
    expect(library.library!.profileId, user);
    expect(
      settings.dashboardHiddenWorkIds(library.library!.profileKey),
      isNot(contains(id)),
    );
    expect(settings.dashboardHiddenWorkIds(primary), contains(id));
  });
  test(
    'No folder named after a missing single medium when writing annotations',
    () async {
      final target = File(
        '${root.parent.path}/${root.uri.pathSegments.where((x) => x.isNotEmpty).last}-check.zip',
      );
      addTearDown(() => target.delete());
      await library.library!.backupTo(target);
      final copy = await FundusLibrary.restoreBackup(target, root);
      final v = await FundusLibrary.open(copy);
      await v.saveWorkNote(id, 'Some notes');
      await v.shutdown();
      expect(
        Directory('${copy.path}/Documents/Buch.pdf').existsSync(),
        isFalse,
      );
    },
  );
}
