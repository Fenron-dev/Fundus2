import 'package:flutter/foundation.dart' show debugPrint;
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:fundus/data/work_view.dart';
import 'package:fundus/media/playback_controller.dart';
import 'package:fundus/media/phonon_wave.dart';
import 'package:fundus/media/background_playback.dart';
import 'package:fundus/media/text_reader_controller.dart';
import 'package:fundus/media/text_speech_controller.dart';
import 'package:fundus/media/speech_engine.dart';
import 'package:fundus/data/library_controller.dart';
import 'package:fundus_core/fundus_core.dart';
import 'playback_controller_test.dart' show FakeEngine;
import 'text_reader_test.dart' show FakeTextSource, writeEpub;

final class Tts implements TextSpeechEngine {
  bool disposed = false;
  @override
  Future<void> dispose() async {
    disposed = true;
  }

  @override
  Future<List<SpeechLanguage>> availableLanguages() async => [
    SpeechLanguage.english,
  ];
  @override
  Future<List<String>> availableVoices(SpeechLanguage language) async {
    if (disposed) throw StateError('Worker ist nicht geöffnet');
    return ['default'];
  }

  @override
  Future<PhononAudio> synthesize(
    SpeechTextSegment segment, {
    required SpeechLanguage language,
    String? voice,
  }) async {
    if (disposed) throw StateError('Worker ist nicht geöffnet');
    final wave = PhononWaveBuilder()
      ..append(Float32List.fromList(List.filled(2400, .25)));
    return PhononAudio(wav: wave.finish(), duration: wave.duration);
  }
}

final class SlowBook implements TextSource {
  final Completer<void> started, release;
  @override
  final String name;
  SlowBook(this.name, this.started, this.release);
  @override
  Future<List<TextChapter>> chapters() async {
    started.complete();
    await release.future;
    return FakeTextSource(name, ['old A']).chapters();
  }
}

void main() {
  test(
    'a previously closed book cannot overwrite the next book after a late load',
    () async {
      final root = await Directory.systemTemp.createTemp('fundus-book-audit-');
      addTearDown(() => root.delete(recursive: true));
      for (final title in ['Alpha', 'Beta']) {
        final folder = Directory('${root.path}/Light Novels/$title')
          ..createSync(recursive: true);
        writeEpub(folder, '$title.epub', [title]);
      }
      final lib = await FundusLibrary.create(root);
      addTearDown(lib.shutdown);
      await lib.index().drain<void>();
      final works = lib.listWorks().map(WorkView.fromSummary).toList();
      expect(works, hasLength(2));
      final started = Completer<void>(), release = Completer<void>();
      var first = true;
      final reader = TextReaderController(
        openSource: (path, name) {
          if (first) {
            first = false;
            return SlowBook(name, started, release);
          }
          return FakeTextSource(name, ['current B']);
        },
      );
      addTearDown(reader.dispose);
      final openingA = reader.open(lib, works.first);
      await started.future;
      reader.close();
      await reader.open(lib, works.last);
      expect(reader.currentChapter?.title, 'current B');
      release.complete();
      await openingA;
      expect(reader.work?.id, works.last.id);
      reader.saveProgress();
      debugPrint(
        'After late read, B shows ${reader.currentChapter?.title} with saved chapter ${lib.loadProgress(works.last.id)?.position.chapterId}',
      );
      expect(reader.currentChapter?.title, 'current B');
    },
  );
  test('Stop during preview preparation cancels playback', () async {
    final root = await Directory.systemTemp.createTemp('fundus-preview-audit-');
    addTearDown(() => root.delete(recursive: true));
    final engine = FakeEngine(), player = PlaybackController(engine: engine);
    final reader = TextReaderController();
    final started = Completer<void>(), release = Completer<void>();
    final tts = TextSpeechController(
      reader: reader,
      player: player,
      engineFactory: (dir, lang) async => Tts(),
      tempDirectory: () async {
        started.complete();
        await release.future;
        return root;
      },
    );
    final events = engine.playingStream.listen((v) {
      if (v) engine.emitCompleted();
    });
    addTearDown(() async {
      await events.cancel();
      tts.dispose();
      await Future<void>.delayed(Duration.zero);
      reader.dispose();
      player.dispose();
    });
    final run = tts.preview(
      modelDirectory: root.path,
      language: SpeechLanguage.english,
    );
    await started.future;
    await tts.stop();
    release.complete();
    await run.timeout(const Duration(seconds: 3));
    debugPrint(
      'Preview opened files after confirmed stop = ${engine.opened.length} and state = ${tts.state}',
    );
    expect(engine.opened, isEmpty);
  });
  test('retry original engine after choosing an unavailable model', () async {
    var loads = 0;
    final reader = TextReaderController(),
        player = PlaybackController(engine: FakeEngine());
    final speech = TextSpeechController(
      reader: reader,
      player: player,
      engineFactory: (directory, language) async {
        if (directory == 'B') throw StateError('Model B missing');
        loads++;
        return Tts();
      },
    );
    addTearDown(() async {
      speech.dispose();
      await Future<void>.delayed(Duration.zero);
      reader.dispose();
      player.dispose();
    });
    Future<List<String>> voices(String path) => speech.availableVoices(
      modelDirectory: path,
      language: SpeechLanguage.english,
    );
    expect(await voices('A'), ['default']);
    await expectLater(voices('B'), throwsStateError);
    try {
      expect(await voices('A'), ['default']);
    } finally {
      debugPrint('Original engine creation count after A-B-A = $loads');
    }
  });
  for (final linear in [false, true]) {
    test('queue transition saves correct file id (linear=$linear)', () async {
      final root = await Directory.systemTemp.createTemp('fundus-queue-audit-');
      addTearDown(() => root.delete(recursive: true));
      for (final title in ['A', 'B']) {
        final dir = Directory('${root.path}/Filme/$title')
          ..createSync(recursive: true);
        await File('test/fixtures/decode.mp4').copy('${dir.path}/$title.mp4');
      }
      final lib = await FundusLibrary.create(root);
      addTearDown(lib.shutdown);
      await lib.index().drain<void>();
      final works = lib.listWorks().map(WorkView.fromSummary).toList();
      expect(works, hasLength(2));
      final tracks = await lib.channelTracks(works.map((w) => w.id).toSet());
      final queue = [
        for (final w in works) QueueEntry(work: w, track: tracks[w.id]!.single),
      ];
      final engine = FakeEngine(), player = PlaybackController(engine: engine);
      addTearDown(player.dispose);
      await player.openQueue(lib, queue, name: 'Kino', linear: linear);
      engine.emitPosition(
        linear
            ? queue.first.track.duration!
            : const Duration(milliseconds: 600),
      );
      await Future<void>.delayed(Duration.zero);
      if (linear) {
        engine.emitCompleted();
        for (var i = 0; i < 50 && engine.opened.length < 2; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      } else {
        await player.next();
      }
      expect(player.work?.id, works.last.id);
      final stand = lib.loadProgress(works.first.id);
      debugPrint(
        'linear=$linear file A=${queue.first.track.fileId} file B=${queue.last.track.fileId} saved=${stand?.fileId} time=${stand?.position.numericValue}',
      );
      expect(stand?.fileId, queue.first.track.fileId);
    });
  }
  test('media session seek cannot confirm unplayed audio', () async {
    final root = await Directory.systemTemp.createTemp('fundus-seek-audit-');
    final folder = Directory('${root.path}/Light Novels/Test')
      ..createSync(recursive: true);
    writeEpub(folder, 'Book.epub', ['Chapter']);
    final library = LibraryController();
    final reader = TextReaderController(
      openSource: (path, name) => FakeTextSource(name, ['Chapter']),
    );
    final engine = FakeEngine(), player = PlaybackController(engine: engine);
    final tts = TextSpeechController(
      reader: reader,
      player: player,
      engineFactory: (directory, language) async => Tts(),
    );
    final handler = FundusAudioHandler(player);
    addTearDown(() async {
      await tts.stop();
      tts.dispose();
      await Future<void>.delayed(Duration.zero);
      reader.dispose();
      player.dispose();
      await library.library?.flushSidecarWrites();
      library.dispose();
      await root.delete(recursive: true);
    });
    await library.open(root, createIfMissing: true);
    await library.scan();
    await reader.open(library.library!, library.works.first);
    final run = tts.start(modelDirectory: root.path, workOverride: 'en');
    for (var i = 0; i < 100 && !player.isPlaying; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(player.isPlaying, true);
    final start = reader.paragraphIndex;
    debugPrint(
      'Before seek paragraph=$start segments=${tts.bufferedSegments} offset=${reader.innerOffset}',
    );
    await handler.seek(const Duration(seconds: 120));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    debugPrint(
      'After seek paragraph=${reader.paragraphIndex} segments=${tts.bufferedSegments} offset=${reader.innerOffset} saved=${library.library!.loadProgress(library.works.first.id)?.position.numericValue}',
    );
    await tts.stop();
    await run;
    expect(reader.paragraphIndex, start);
  });
}
