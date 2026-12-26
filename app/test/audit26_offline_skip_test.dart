import 'package:flutter/foundation.dart' show debugPrint;
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:fundus/data/work_view.dart';
import 'package:fundus/media/playback_controller.dart';
import 'package:fundus_core/fundus_core.dart';
import 'playback_controller_test.dart' show FakeEngine;

void main() {
  test(
    'skipping the final track must not certify consumption for offline cleanup',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'fundus-audit-last-item-',
      );
      addTearDown(() => root.delete(recursive: true));
      final dir = Directory('${root.path}/Filme/Test')
        ..createSync(recursive: true);
      await File('test/fixtures/decode.mp4').copy('${dir.path}/Test.mp4');
      final lib = await FundusLibrary.create(root);
      addTearDown(lib.shutdown);
      await lib.index().drain<void>();
      final work = WorkView.fromSummary(lib.listWorks().single);
      final tracks = lib.playbackTracks(work.id);
      final engine = FakeEngine(), player = PlaybackController(engine: engine);
      addTearDown(player.dispose);
      await player.open(lib, work);
      engine.emitDuration(const Duration(minutes: 90));
      engine.emitPosition(const Duration(seconds: 10));
      await Future<void>.delayed(Duration.zero);
      await player.next();
      await player.close();
      final saved = lib.loadProgress(work.id)!;
      final candidates = OfflineCleanup.candidates(
        checkpointConfirmed: true,
        tracks: tracks,
        finishedFileIds: lib.finishedFiles(work.id),
        offlineFileIds: {tracks.single.fileId},
        currentFileId: saved.fileId,
        currentFileFinished: saved.finished,
        nextFiles: 3,
      );
      debugPrint(
        'Last item at ${saved.position.numericValue}/${saved.position.total}: finished=${saved.finished}, offline candidates with matching receipt=${candidates.length}',
      );
      expect((saved.finished, candidates.isEmpty), (false, true));
    },
  );
}
