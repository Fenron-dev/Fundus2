import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:fundus/data/discovery.dart';
import 'package:fundus/data/work_view.dart';
import 'package:fundus/media/playback_controller.dart';
import 'package:fundus_core/fundus_core.dart';
import 'playback_controller_test.dart' show FakeEngine;

WorkView work(
  String id, {
  int year = 2000,
  bool favourite = false,
  String author = 'Test',
  String kind = 'movie',
}) => WorkView.fromSummary(
  LibraryWorkSummary(
    id: id,
    title: id,
    author: author,
    kind: kind,
    fileCount: 1,
    addedAt: DateTime.utc(2020),
    publishedYear: year,
    favourite: favourite,
  ),
);
LibraryPlaybackTrack track(String id, int seconds) => LibraryPlaybackTrack(
  fileId: id,
  relativePath: id,
  absolutePath: id,
  title: id,
  index: 0,
  duration: Duration(seconds: seconds),
);

void main() {
  test(
    'weekly starts interrupt rotation, use local time and replace missing media',
    () {
      final channel = Programme(GroupKind.channel)
        ..weekly = {1: 'b', 2: 'c'}
        ..startHour = 20
        ..startMinute = 15
        ..fallbackShelf = 'extra'
        ..spreadRepeats = true;
      final copy = Programme.fromJson(channel.toJson());
      final clock = DateTime(2026, 12, 28, 20, 15);
      expect(clock.weekday, DateTime.monday);
      final schedule = ChannelGuide(
        copy,
        {
          'a': [track('1', 3500)],
          'b': [track('2', 3200)],
          'c': [],
        },
        fallback: {
          'd': [track('3', 1700)],
        },
      );
      expect(copy.nextStart(clock.subtract(Duration(minutes: 1))), clock);
      expect(schedule.guide(clock).first.workId, 'b');
      expect(
        schedule.guide(clock.add(Duration(seconds: 20))).first.offset,
        Duration(seconds: 20),
      );
      expect(schedule.guide(clock.add(Duration(days: 1))).first.workId, 'd');
      final deleted = ChannelGuide(
        copy,
        {
          'a': [track('1', 3500)],
        },
        fallback: {
          'd': [track('3', 1700)],
        },
      );
      expect(deleted.guide(clock).first.workId, 'd');
      expect(
        schedule
            .guide(clock.subtract(Duration(seconds: 1)), count: 2)
            .last
            .start,
        clock,
      );
      expect(copy.fallbackShelf, 'extra');
      expect(copy.spreadRepeats, isTrue);
    },
  );
  test(
    'shelves combine saved queries and favourites, worlds restore three orders',
    () {
      final works = [
        work('b', year: 1999),
        work('a', favourite: true),
        work('c', kind: 'audiobook'),
      ];
      final view = LibrarySavedView(
        id: 'v',
        name: 'Filme',
        query: const LibraryWorkQuery(kinds: {'movie'}),
        updatedAt: DateTime.now(),
      );
      final shelf = Programme(GroupKind.shelf)
        ..favourite = true
        ..saved = ['v'];
      expect(shelf.resolve(works, [view]).single.id, 'a');
      shelf.any = true;
      expect(shelf.resolve(works, [view]), hasLength(2));
      final world = Programme(GroupKind.world)
        ..members = ['c', 'a', 'b']
        ..chronology = {'a': 1, 'b': 5, 'c': 3};
      expect(world.resolve(works, []).first.id, 'c');
      world.order = 'year';
      expect(world.resolve(works, []).first.id, 'b');
      world.order = 'story';
      expect(
        Programme.fromJson(world.toJson()).resolve(works, []).first.id,
        'a',
      );
      expect(world.resolve(works.take(2).toList(), []), hasLength(2));
    },
  );
  test(
    'profile votes inform recommendations and downvoted works disappear',
    () {
      final ranked = recommendations(
        [work('a'), work('b'), work('c', author: 'Other')],
        {'a': 1, 'b': -1},
      );
      expect(ranked.any((r) => r.work.id == 'b'), isFalse);
      final related = recommendations(
        [work('a'), work('b'), work('c', author: 'Other')],
        {'a': 1},
      );
      expect(related.first.reason, contains('Test'));
    },
  );
  test(
    'channel schedule is reproducible and alternates shows across cycle boundary',
    () {
      final channel = Programme(GroupKind.channel);
      final guide = ChannelGuide(channel, {
        'a': [track('1', 30), track('2', 10)],
        'b': [track('3', 60)],
      });
      final anchor = DateTime(2020);
      final rows = guide.guide(
        anchor.add(const Duration(seconds: 135)),
        count: 4,
      );
      expect(rows.first.offset, const Duration(seconds: 5));
      expect(rows.map((r) => r.track.fileId), ['3', '2', '1', '3']);
      expect(
        guide.guide(anchor.add(const Duration(seconds: 35))).first.track.fileId,
        '3',
      );
    },
  );
  test(
    'reads real MP4 duration and starts live then advances without autoplay delay',
    () async {
      final root = await Directory.systemTemp.createTemp('fundus-channel-');
      addTearDown(() => root.delete(recursive: true));
      for (final name in ['Film A', 'Film B']) {
        final dir = Directory('${root.path}/Filme/$name')
          ..createSync(recursive: true);
        await File('test/fixtures/decode.mp4').copy('${dir.path}/$name.mp4');
      }
      final library = await FundusLibrary.create(root);
      addTearDown(library.shutdown);
      await library.index().drain<void>();
      final works = library.listWorks().map(WorkView.fromSummary).toList();
      expect(works, hasLength(2));
      final tracks = await library.channelTracks(
        works.map((w) => w.id).toSet(),
      );
      final queue = [
        for (final w in works) QueueEntry(work: w, track: tracks[w.id]!.single),
      ];
      expect(queue.first.track.duration!.inMilliseconds, greaterThan(200));
      final engine = FakeEngine();
      final player = PlaybackController(engine: engine);
      addTearDown(player.dispose);
      await player.openQueue(
        library,
        queue,
        name: 'Kino',
        linear: true,
        startOffset: const Duration(milliseconds: 200),
      );
      expect(engine.starts.first.inMilliseconds, 200);
      engine.emitPosition(queue.first.track.duration!);
      engine.emitCompleted();
      for (var i = 0; i < 50 && engine.opened.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(engine.starts.last, Duration.zero);
      expect(player.work?.id, works.last.id);
      await player.close();
      expect(player.isLinear, isFalse);
    },
  );
}
