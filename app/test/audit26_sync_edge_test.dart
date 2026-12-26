import 'package:flutter/foundation.dart' show debugPrint;
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fundus/app/app_settings.dart';
import 'package:fundus/data/library_controller.dart';
import 'package:fundus/data/peer_connection.dart';
import 'package:fundus/data/sync_controller.dart';
import 'package:fundus_client/fundus_client.dart';
import 'package:fundus_core/fundus_core.dart';
import 'package:fundus_server/fundus_server.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart' as shelf;

/// The sync as the app drives it.
///
/// The protocol itself is covered in `packages/client`; what is tried here is
/// the part the app owns — which library on the other side answers for the
/// vault that is open, what gets remembered about a connection, and what the
/// person is told when it does not work. The real server handler answers, in
/// this process rather than over a socket, so the test cannot drift away from
/// the protocol it is meant to speak.
void main() {
  late Directory temporary;
  late LibraryController library;
  late AppSettings settings;
  late FundusLibrary theirs;
  late FundusLibraryRegistry registry;
  late FundusServerHandler server;
  late String workId;
  late String fileId;

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('fundus-app-sync-');

    final source = Directory('${temporary.path}/meine');
    final mine = await _library(source);
    workId = mine.listWorks().single.id;
    fileId = mine.playbackTracks(workId).single.fileId;
    mine.close();

    library = LibraryController();
    await library.open(source);

    final copy = Directory('${temporary.path}/ihre');
    await _copyDirectory(source, copy);
    theirs = await FundusLibrary.open(copy);

    registry = FundusLibraryRegistry()..register(theirs, name: 'Hörbücher');
    server = FundusServerHandler(
      token: 'geheim',
      serverId: 'server-test',
      serverName: 'Der andere Rechner',
      registry: registry,
    );
    settings = AppSettings.inMemory();
  });

  tearDown(() async {
    await library.library?.shutdown();
    await theirs.shutdown();
    library.dispose();
    registry.close();
    await temporary.delete(recursive: true);
  });

  SyncController controller({String token = 'geheim'}) => SyncController(
    settings: settings,
    library: library,
    connect: (peer) => FundusRemoteClient(
      baseUri: peer.baseUri,
      token: token,
      httpClient: InProcessClient(server.handler),
    ),
  );

  PeerConnection peer({String libraryId = ''}) => PeerConnection(
    serverId: 'server-test',
    name: 'Der andere Rechner',
    baseUrl: 'http://fundus.test',
    token: 'geheim',
    libraryId: libraryId,
  );

  test(
    'F. Closing during a manual sync must not lose the last automatic push',
    () async {
      final p = peer(libraryId: theirs.manifest.libraryId);
      await settings.savePeer(p);
      final local = library.library!;
      void store(int second) {
        local.saveProgress(
          workId: workId,
          fileId: fileId,
          position: Duration(seconds: second),
          deviceId: settings.deviceKey,
        );
      }

      store(10);
      await local.saveWorkNote(workId, 'Für den parallelen Anmerkungsabruf');
      bool interrupted = false;
      late SyncController sync;
      sync = SyncController(
        settings: settings,
        library: library,
        connect: (peer) => FundusRemoteClient(
          baseUri: peer.baseUri,
          token: peer.token,
          httpClient: InProcessClient((request) async {
            if (!interrupted &&
                request.url.path.endsWith('/annotations/$workId')) {
              interrupted = true;
              expect(sync.isBusy, isTrue);
              store(20);
              await sync.pushWork(workId);
            }
            return server.handler(request);
          }),
        ),
      );
      addTearDown(sync.dispose);
      final r = await sync.syncWith(p);
      expect(interrupted, isTrue);
      await sync.pullRecent();
      await sync.pullRecent();
      expect(local.loadProgress(workId)!.position.numericValue, 20);
      debugPrint(
        'F. local=20, remote=${theirs.loadProgress(workId)?.position.numericValue}, pending=${(await sync.transferStatus()).single.pending}, report=${r?.summary}',
      );
      expect(theirs.loadProgress(workId)?.position.numericValue, 20);
    },
  );
  test(
    'denied queue survives controller recreation until manual retry',
    () async {
      final p = peer(libraryId: theirs.manifest.libraryId);
      await settings.savePeer(p);
      library.library!.saveProgress(
        workId: workId,
        fileId: fileId,
        position: Duration(seconds: 9),
      );
      final denied = controller(token: 'denied');
      await denied.pushWork(workId);
      denied.dispose();
      final s = controller();
      final state = (await s.transferStatus()).single;
      expect(state.blocked, contains(workId));
      await s.pullRecent();
      expect(theirs.loadProgress(workId), isNull);
      await s.retryTransfer(state);
      expect(theirs.loadProgress(workId)!.position.numericValue, 9);
      expect((await s.transferStatus()).single.queued, isEmpty);
    },
  );
  test(
    'a lost confirmation and a new server session do not duplicate progress',
    () async {
      final p = peer(libraryId: theirs.manifest.libraryId);
      await settings.savePeer(p);
      library.library!.saveProgress(
        workId: workId,
        fileId: fileId,
        position: Duration(seconds: 9),
      );
      final s = SyncController(
        settings: settings,
        library: library,
        connect: (p) => FundusRemoteClient(
          baseUri: p.baseUri,
          token: p.token,
          httpClient: InProcessClient((request) async {
            final response = await server.handler(request);
            return request.method == 'PUT'
                ? shelf.Response(503, body: '{}')
                : response;
          }),
        ),
      );
      final report = await s.syncWith(p);
      expect(report!.failures, isNotEmpty);
      expect((await s.transferStatus()).single.current, isFalse);
      expect(theirs.loadProgress(workId)!.revision, 1);
      final recovered = controller();
      await recovered.pullRecent();
      await recovered.syncWith(p);
      expect(theirs.loadProgress(workId)!.revision, 1);
      expect((await recovered.transferStatus()).single.current, isTrue);
      final before = (await recovered.transferStatus()).single.cursor;
      expect(before, greaterThan(0));
      registry = FundusLibraryRegistry()..register(theirs, name: 'Neustart');
      server = FundusServerHandler(
        token: 'geheim',
        serverId: 'server-test',
        registry: registry,
      );
      await recovered.pullRecent();
      expect((await recovered.transferStatus()).single.cursor, before);
    },
  );
  for (final deleted in ['local', 'remote', 'neither']) {
    for (final keep in [true, if (deleted != 'neither') false]) {
      test(
        'explicit mark choice deleted=$deleted keep=$keep is replay safe',
        () async {
          final s = controller();
          final p = peer(libraryId: theirs.manifest.libraryId);
          await settings.savePeer(p);
          final mine = library.library!;
          final mark = FundusId.generate();
          for (final v in [mine, theirs]) {
            await v.addMediaBookmark(
              workId: workId,
              id: mark,
              fileId: fileId,
              position: MediaPosition(
                kind: MediaPositionKind.time,
                fileId: fileId,
                numericValue: 12,
              ),
              note: identical(v, mine) ? 'Hier' : 'Dort',
            );
          }
          if (deleted == 'local') await mine.deleteBookmark(workId, mark);
          if (deleted == 'remote') await theirs.deleteBookmark(workId, mark);
          final report = await s.syncWith(p);
          expect(report!.failures, isNotEmpty);
          final state = (await s.transferStatus()).single;
          expect(state.current, isFalse);
          final choice = (await s.firstMarkConflict(state, workId))!;
          expect(await s.decideMark(state, choice, keep: keep), isTrue);
          expect(await s.decideMark(state, choice, keep: keep), isFalse);
          expect((await s.syncWith(p))!.failures, isEmpty);
          expect((await s.syncWith(p))!.failures, isEmpty);
          for (final v in [mine, theirs]) {
            final marks = v.loadAnnotations(workId).bookmarks;
            expect(
              marks.map((b) => b.note),
              unorderedEquals([
                if (keep && deleted != 'local') 'Hier',
                if (keep && deleted != 'remote') 'Dort',
              ]),
            );
          }
          expect((await s.transferStatus()).single.current, isTrue);
          expect(await mine.syncSignatures(), await theirs.syncSignatures());
        },
      );
    }
  }
  test('A. same bookmark position with different text', () async {
    final s = controller();
    final p = peer(libraryId: theirs.manifest.libraryId);
    await settings.savePeer(p);
    for (final v in [library.library!, theirs]) {
      await v.addBookmark(
        workId: workId,
        fileId: fileId,
        position: Duration(seconds: 20),
        note: identical(v, theirs) ? 'On server' : 'On phone',
      );
    }
    final r = await s.syncWith(p);
    final state = (await s.transferStatus()).single;
    debugPrint(
      'A. mine=${library.library!.loadAnnotations(workId).bookmarks.map((e) => e.note)}; theirs=${theirs.loadAnnotations(workId).bookmarks.map((e) => e.note)}; report=${r?.summary}, ready=${state.current}',
    );
    expect(
      library.library!.loadAnnotations(workId).bookmarks.map((b) => b.note),
      unorderedEquals(['On phone', 'On server']),
    );
    expect(
      theirs.loadAnnotations(workId).bookmarks.map((b) => b.note),
      unorderedEquals(['On phone', 'On server']),
    );
    expect(state.current, isTrue);
    await s.syncWith(p);
    expect((await s.transferStatus()).single.current, isTrue);
  });
  test(
    'background picks up annotations, deletions and votes after restart',
    () async {
      final p = peer(libraryId: theirs.manifest.libraryId);
      await settings.savePeer(p);
      final b = (await theirs.addBookmark(
        workId: workId,
        fileId: fileId,
        position: Duration(seconds: 1),
      )).bookmarks.single;
      await theirs.setRating(workId: workId, value: 1);
      await theirs.saveWorkNote(workId, 'Eine Notiz');
      expect(await controller().pullRecent(), contains(workId));
      final v = library.library!;
      expect(v.loadAnnotations(workId).bookmarks.single.id, b.id);
      expect(v.loadAnnotations(workId).notes.single.markdown, 'Eine Notiz');
      expect(v.loadAnnotations(workId).ratings.single.value, 1);
      await theirs.deleteBookmark(workId, b.id);
      expect(await controller().pullRecent(), contains(workId));
      expect(v.loadAnnotations(workId).bookmarks, isEmpty);
      expect(await controller().pullRecent(), isEmpty);
    },
  );
  test(
    'local notes without player events survive restart and denied access',
    () async {
      final p = peer(libraryId: theirs.manifest.libraryId);
      await settings.savePeer(p);
      final v = library.library!;
      await v.saveWorkNote(workId, 'Vom Telefon');
      await controller().pullRecent();
      expect(
        theirs.loadAnnotations(workId).notes.single.markdown,
        'Vom Telefon',
      );
      await v.setRating(workId: workId, value: 1);
      await controller(token: 'denied').pullRecent();
      final s = controller();
      final status = (await s.transferStatus()).single;
      expect(status.needsRetry, isTrue);
      expect(status.denied, isTrue);
      await s.pullRecent();
      expect(theirs.loadAnnotations(workId).ratings, isEmpty);
      await s.retryTransfer(status);
      expect(theirs.loadAnnotations(workId).ratings.single.value, 1);
      expect((await s.transferStatus()).single.needsRetry, isFalse);
    },
  );
  test('comparison is read only and targeted sync closes the gap', () async {
    final p = peer(libraryId: theirs.manifest.libraryId);
    await settings.savePeer(p);
    final s = controller();
    await theirs.saveWorkNote(workId, 'Auf dem Server');
    final state = (await s.transferStatus()).single;
    final row = (await s.compare(state)).single;
    expect(row.id, workId);
    expect(row.personal, isTrue);
    expect(library.library!.loadAnnotations(workId).notes, isEmpty);
    await s.syncWith(p, onlyLibrary: state.id, onlyWorks: {row.id});
    expect(await s.compare((await s.transferStatus()).single), isEmpty);
  });
  test('B. deleted bookmark', () async {
    final s = controller();
    final p = peer(libraryId: theirs.manifest.libraryId);
    await settings.savePeer(p);
    final v = library.library!;
    final b = (await v.addBookmark(
      workId: workId,
      fileId: fileId,
      position: Duration(seconds: 20),
      note: 'Kept only until Friday',
    )).bookmarks.single;
    await s.syncWith(p);
    expect(theirs.loadAnnotations(workId).bookmarks, hasLength(1));
    await v.deleteBookmark(workId, b.id);
    final state = (await s.transferStatus()).single;
    final r = await s.syncWith(p);
    debugPrint(
      'B. after delete current=${state.current}; after sync mine=${v.loadAnnotations(workId).bookmarks.map((e) => e.note)}; report=${r?.summary}',
    );
    expect(v.loadAnnotations(workId).bookmarks, isEmpty);
    expect(theirs.loadAnnotations(workId).bookmarks, isEmpty);
    expect(state.current, isFalse);
  });
  test('C. concurrent progress write after GET', () async {
    final p = peer(libraryId: theirs.manifest.libraryId);
    await settings.savePeer(p);
    final v = library.library!;
    void save(FundusLibrary dest, int sec) => dest.saveMediaProgress(
      workId: workId,
      fileId: fileId,
      position: MediaPosition(
        kind: MediaPositionKind.time,
        numericValue: sec.toDouble(),
        fileId: fileId,
      ),
      deviceId: identical(dest, theirs) ? 'server' : 'phone',
      updatedAt: DateTime.utc(2025, 1, 1, 0, sec),
    );
    save(v, 1);
    await controller().syncWith(p);
    save(v, 10);
    final s = SyncController(
      settings: settings,
      library: library,
      connect: (p) => FundusRemoteClient(
        baseUri: p.baseUri,
        token: p.token,
        httpClient: InProcessClient((request) async {
          if (request.method == 'PUT' &&
              request.url.path.endsWith('/progress/$workId')) {
            save(theirs, 20);
          }
          return server.handler(request);
        }),
      ),
    );
    final r = await s.syncWith(p);
    debugPrint(
      'C. after concurrent write server=${theirs.loadProgress(workId)?.position.numericValue}; report=${r?.summary}, conflicts=${r?.conflicts.length}, ready=${(await s.transferStatus()).single.current}',
    );
    expect(theirs.loadProgress(workId)?.position.numericValue, 20);
    expect(v.loadProgress(workId)!.position.numericValue, 10);
    expect(v.progressChoice(workId)!.position.numericValue, 20);
    expect((await s.transferStatus()).single.current, isFalse);
  });
  test(
    'D. stale local catalogue blocks background and manual falsely current',
    () async {
      final p = peer(libraryId: theirs.manifest.libraryId);
      await settings.savePeer(p);
      final v = library.library!;
      final docs = Directory('${theirs.root.path}/Documents')..createSync();
      File('${docs.path}/new.pdf').writeAsBytesSync([5, 6, 7]);
      await theirs.index().drain<void>();
      final newWork = theirs.listWorks().where((w) => w.id != workId).single;
      final f = theirs.playbackTracks(newWork.id).single.fileId;
      theirs.saveMediaProgress(
        workId: newWork.id,
        fileId: f,
        position: MediaPosition(
          kind: MediaPositionKind.page,
          numericValue: 4,
          fileId: f,
        ),
      );
      final s = controller();
      final r = await s.syncWith(p);
      final state = (await s.transferStatus()).single;
      expect(state.current, isFalse);
      debugPrint(
        'D. missing work report=${r?.summary}, ready=${state.current}, pending=${state.pending}, failed=${state.failed.length}',
      );
      theirs.saveProgress(
        workId: workId,
        fileId: fileId,
        position: Duration(seconds: 35),
      );
      final hit1 = await s.pullRecent();
      final hit2 = await s.pullRecent();
      debugPrint(
        'D. pull1=${hit1.length}, pull2=${hit2.length}, known progress=${v.loadProgress(workId)?.position.numericValue}',
      );
      expect(v.loadProgress(workId)?.position.numericValue, 35);
    },
  );
  test('E. a new remote rating after GET is ignored on receipt', () async {
    final p = peer(libraryId: theirs.manifest.libraryId);
    await settings.savePeer(p);
    final v = library.library!;
    await v.setRating(workId: workId, value: 1, updatedAt: DateTime.utc(2025));
    final s = SyncController(
      settings: settings,
      library: library,
      connect: (p) => FundusRemoteClient(
        baseUri: p.baseUri,
        token: p.token,
        httpClient: InProcessClient((request) async {
          if (request.method == 'PUT' && request.url.path.endsWith('/rating')) {
            await theirs.setRating(
              workId: workId,
              value: -1,
              updatedAt: DateTime.utc(2025, 1, 3),
            );
          }
          return server.handler(request);
        }),
      ),
    );
    final r = await s.syncWith(p);
    final state = (await s.transferStatus()).single;
    debugPrint(
      'E. report=${r?.summary}, ready=${state.current}, local=${v.loadAnnotations(workId).ratings.map((e) => e.value)}, remote=${theirs.loadAnnotations(workId).ratings.map((e) => e.value)}',
    );
    expect(state.current, isFalse);
  });
}

class InProcessClient extends http.BaseClient {
  InProcessClient(this._handler);

  final shelf.Handler _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = request is http.Request ? request.bodyBytes : null;
    final response = await _handler(
      shelf.Request(
        request.method,
        request.url,
        headers: request.headers,
        body: body,
      ),
    );
    final bytes = await response.read().expand((chunk) => chunk).toList();
    return http.StreamedResponse(
      Stream.value(bytes),
      response.statusCode,
      headers: response.headers,
      request: request,
      contentLength: bytes.length,
    );
  }
}

Future<FundusLibrary> _library(Directory root) async {
  final work = Directory('${root.path}/Hörbücher/Karl May/Der Schacht');
  await work.create(recursive: true);
  await File('${work.path}/01 - Anfang.mp3').writeAsBytes(List.filled(64, 1));
  final library = await FundusLibrary.create(root);
  await for (final _ in library.index()) {}
  return library;
}

Future<void> _copyDirectory(Directory from, Directory to) async {
  await to.create(recursive: true);
  await for (final entity in from.list(recursive: true)) {
    final relative = entity.path.substring(from.path.length + 1);
    if (entity is Directory) {
      await Directory('${to.path}/$relative').create(recursive: true);
    } else if (entity is File) {
      final target = File('${to.path}/$relative');
      await target.parent.create(recursive: true);
      await entity.copy(target.path);
    }
  }
}
