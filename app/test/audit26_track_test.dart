import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fundus/app/app_settings.dart';
import 'package:fundus/data/library_controller.dart';
import 'package:fundus/data/tracking_controller.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// What was watched goes to the services somebody connected — from then on,
/// once, and never for a protected work.
void main() {
  group('reconcile', () {
    late Directory root;
    late LibraryController library;
    late AppSettings settings;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('fundus-tracking-');
      for (final title in ['Offen', 'Geheim']) {
        final show = Directory('${root.path}/Anime/$title')
          ..createSync(recursive: true);
        File('${show.path}/$title - 01.mkv').writeAsBytesSync([1]);
        File('${show.path}/$title - 02.mkv').writeAsBytesSync([2]);
      }
      library = LibraryController();
      await library.open(root, createIfMissing: true);
      await library.scan();
      for (final work in library.library!.listWorks()) {
        await library.library!.updateWorkMetadata(
          workId: work.id,
          title: work.title,
          authors: work.authors,
          subtitle: work.subtitle,
          series: work.series,
          seriesSequence: work.seriesSequence,
          narrators: work.narrators,
          language: work.language,
          description: work.description,
          publisher: work.publisher,
          publishedYear: work.publishedYear,
          externalIds: const {'anilist': '21'},
          contentSensitivity: work.title == 'Geheim' ? 'adult_explicit' : null,
        );
      }
      settings = AppSettings.inMemory();
    });

    tearDown(() async {
      await library.library?.flushSidecarWrites();
      library.dispose();
      await root.delete(recursive: true);
    });

    Future<void> watchFirstEpisode(String title) async {
      final vault = library.library!;
      final work = vault.listWorks().firstWhere((work) => work.title == title);
      final first = vault.playbackTracks(work.id).first;
      vault.setFileFinished(
        workId: work.id,
        fileId: first.fileId,
        finished: true,
      );
      vault.saveProgress(
        workId: work.id,
        fileId: first.fileId,
        position: const Duration(minutes: 20),
        deviceId: 'phone',
      );
      library.refresh();
    }

    final sent = <String>[];
    bool online = false;
    late TrackingController tracker;
    setUp(() async {
      online = false;
      sent.clear();
      tracker = TrackingController(
        settings: settings,
        library: library,
        client: () => MockClient((request) async {
          if (!online) throw http.ClientException('offline');
          sent.add(request.body);
          return http.Response('{"data":{"SaveMediaListEntry":{"id":1}}}', 200);
        }),
      );
      addTearDown(tracker.dispose);
      await tracker.connect('anilist', {'token': 'test-only'});
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });

    test(
      'queued private work is not reported after reclassification',
      () async {
        await watchFirstEpisode('Offen');
        await tracker.reconcile();
        expect(tracker.pending, 1);
        final v = library.library!;
        final w = v.listWorks().firstWhere((w) => w.title == 'Offen');
        await v.updateWorkMetadata(
          workId: w.id,
          title: w.title,
          authors: w.authors,
          externalIds: const {'anilist': '21'},
          contentSensitivity: 'adult_explicit',
        );
        library.refreshWork(w.id);
        expect(v.workSummary(w.id)!.isHhh, isTrue);
        online = true;
        await tracker.reconcile();
        expect(sent, isEmpty);
      },
    );

    test(
      'secondary profile does not use account connected in main profile',
      () async {
        final id = await library.library!.saveProfile('Gast');
        await library.switchProfile(id);
        expect(library.library!.isPrimaryProfile, isFalse);
        await watchFirstEpisode('Offen');
        online = true;
        await tracker.reconcile();
        expect(sent, isEmpty);
      },
    );

    test(
      'an unreported item is retained when offline for eight checks',
      () async {
        await watchFirstEpisode('Offen');
        for (int i = 0; i < 8; i++) {
          await tracker.reconcile();
        }
        expect(tracker.pending, 1);
        online = true;
        await tracker.reconcile();
        expect(sent, hasLength(1));
      },
    );

    test(
      'a second work finished before checking the first should still be submitted after switching back',
      () async {
        await watchFirstEpisode('Offen');
        final id = await library.library!.saveProfile('Gast');
        final primary = library.library!.profileId;
        await library.switchProfile(id);
        online = true;
        await tracker.reconcile();
        expect(sent, isEmpty);
        await library.switchProfile(primary);
        expect(
          library.works.any((w) => w.summary.lastListenedAt != null),
          isTrue,
        );
        await tracker.reconcile();
        expect(sent, hasLength(1));
      },
    );

    test('control: normal submission succeeds', () async {
      await watchFirstEpisode('Offen');
      online = true;
      await tracker.reconcile();
      expect(sent, hasLength(1));
    });
  });
}
