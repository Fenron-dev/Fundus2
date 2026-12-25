import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:fundus/app/fundus_scope.dart';
import 'package:fundus/app/app_settings.dart';
import 'package:fundus/data/library_controller.dart';
import 'package:fundus/data/protection.dart';
import 'package:fundus_core/fundus_core.dart';

/// The protected shelf.
///
/// Hiding is a setting; unlocking happens once and lapses. What is tried here
/// is that hiding really hides — through the one funnel every list and count
/// comes through — and that the PIN is nowhere to be read.
void main() {
  late Directory root;
  late LibraryController library;
  late AppSettings settings;
  late ProtectionController protection;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('fundus-protection-');
    final open = Directory('${root.path}/Hörbücher/Karl May/Der Schacht');
    await open.create(recursive: true);
    await File('${open.path}/01.mp3').writeAsBytes(List.filled(64, 1));
    final vault = await FundusLibrary.create(root);
    await for (final _ in vault.index()) {}
    // Ein Werk auf dem geschützten Regal.
    final work = vault.listWorks().single;
    await vault.updateWorkMetadata(
      workId: work.id,
      title: work.title,
      authors: [work.author],
      contentSensitivity: 'adult_explicit',
    );
    vault.close();

    library = LibraryController();
    settings = AppSettings.inMemory();
    protection = ProtectionController(settings: settings);
    await library.open(root);
    library.hides = protection.hides;
    library.refresh();
  });

  tearDown(() async {
    protection.dispose();
    library.dispose();
    await root.delete(recursive: true);
  });

  testWidgets('automatic lock hides private work on timeout or background', (
    tester,
  ) async {
    await protection.setMode(ProtectionMode.hide);
    await protection.unlockAuthenticatedSession();
    await settings.setLockAfterMinutes(1);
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
    await tester.pump(const Duration(seconds: 61));
    expect(protection.isUnlocked, isFalse);
    expect(library.works, isEmpty);
    await protection.unlockAuthenticatedSession();
    await key.currentState!.setPrivacyTimeout(0);
    key.currentState!.didChangeAppLifecycleState(AppLifecycleState.hidden);
    expect(protection.isUnlocked, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('ohne Schutz ist alles zu sehen', () {
    expect(protection.mode, ProtectionMode.off);
    expect(library.works, hasLength(1));
    expect(protection.hides(library.works.single), isFalse);
  });

  test('die alte Unscharf-Einstellung wird sicher ausgeblendet', () async {
    await protection.setMode(ProtectionMode.blur);
    library.refresh();

    expect(protection.mode, ProtectionMode.hide);
    expect(library.works, isEmpty);
  });

  test('ausblenden nimmt das Werk aus jeder Liste', () async {
    await protection.setMode(ProtectionMode.hide);
    library.refresh();

    // Der Filter sitzt an der einen Stelle, durch die alles geht.
    expect(library.works, isEmpty);
  });

  test('die richtige PIN öffnet, die falsche nicht', () async {
    await protection.setMode(ProtectionMode.hide);
    await protection.setPin('2451');
    protection.lock();
    library.refresh();
    expect(library.works, isEmpty);

    expect(await protection.unlock('0000'), isFalse);
    expect(library.works, isEmpty);

    expect(await protection.unlock('2451'), isTrue);
    library.refresh();
    expect(library.works, hasLength(1));
  });

  test('die PIN steht nirgends im Klartext', () async {
    await protection.setPin('2451');

    expect(settings.protectionPin, isNot(contains('2451')));
    // Gesalzen: zweimal dieselbe PIN ergibt nicht denselben Eintrag.
    final first = settings.protectionPin;
    await protection.setPin('2451');
    expect(settings.protectionPin, isNot(first));
    expect(settings.protectionPin, startsWith('v2:'));
  });

  test('gesperrte Einstellungen brauchen die bisherige PIN', () async {
    await protection.setMode(ProtectionMode.hide);
    await protection.setPin('2451');
    protection.lock();

    await expectLater(protection.setMode(ProtectionMode.off), throwsStateError);
    await expectLater(protection.setPin('9999'), throwsStateError);
    await expectLater(protection.setPin(''), throwsStateError);
    expect(protection.mode, ProtectionMode.hide);
    expect(protection.hasPin, isTrue);

    expect(await protection.unlock('2451'), isTrue);
    await protection.setMode(ProtectionMode.off);
    expect(protection.mode, ProtectionMode.off);
  });

  test('fünf falsche PINs drosseln weitere Versuche', () async {
    await protection.setPin('2451');
    protection.lock();
    for (var attempt = 0; attempt < 5; attempt++) {
      expect(await protection.unlock('0000'), isFalse);
    }
    expect(await protection.unlock('2451'), isFalse);
  });

  test('die Drosselung überlebt einen Neustart der App', () async {
    // Eine Versuchsbegrenzung, die ein Neustart aufhebt, ist bei einer
    // vierstelligen PIN keine Begrenzung.
    await protection.setMode(ProtectionMode.hide);
    await protection.setPin('2451');
    protection.lock();
    for (var attempt = 0; attempt < 5; attempt++) {
      expect(await protection.unlock('0000'), isFalse);
    }
    expect(protection.isLockedOut, isTrue);

    final afterRestart = ProtectionController(settings: settings);
    addTearDown(afterRestart.dispose);
    expect(afterRestart.isLockedOut, isTrue);
    expect(
      await afterRestart.unlock('2451'),
      isFalse,
      reason: 'auch die richtige PIN wartet, solange gesperrt ist',
    );
  });

  test(
    'der Zähler wird nicht durch das Auslösen der Sperre zurückgesetzt',
    () async {
      // Früher setzte `_failed()` den Zähler beim Auslösen auf 0 und
      // verschenkte damit nach Ablauf der Wartezeit sofort fünf neue Versuche.
      await protection.setPin('2451');
      protection.lock();
      for (var attempt = 0; attempt < 5; attempt++) {
        await protection.unlock('0000');
      }
      expect(settings.protectionFailedAttempts, 5);

      // Solange gesperrt ist, wird gar nicht geprüft — der Zähler bleibt
      // stehen, statt sich zurückzusetzen.
      await protection.unlock('0000');
      expect(settings.protectionFailedAttempts, 5);

      // Erst ein gelungenes Entsperren räumt ihn ab.
      await settings.setProtectionLockout(failedAttempts: 5);
      expect(await protection.unlock('2451'), isTrue);
      expect(settings.protectionFailedAttempts, 0);
    },
  );

  test('gesperrt wird beim Start, nicht beim Beenden', () async {
    await protection.setMode(ProtectionMode.hide);
    await protection.setPin('2451');
    expect(protection.isUnlocked, isTrue);

    // Ein neuer Controller auf denselben Einstellungen ist wieder zu.
    final afterRestart = ProtectionController(settings: settings);
    addTearDown(afterRestart.dispose);
    expect(afterRestart.isUnlocked, isFalse);
    expect(afterRestart.hasPin, isTrue);
  });

  test('Geräteauthentifizierung öffnet nur die laufende Sitzung', () async {
    await protection.setMode(ProtectionMode.hide);
    protection.lock();

    await protection.unlockAuthenticatedSession();
    expect(protection.isUnlocked, isTrue);

    final afterRestart = ProtectionController(settings: settings);
    addTearDown(afterRestart.dispose);
    expect(afterRestart.isUnlocked, isFalse);
  });
}
