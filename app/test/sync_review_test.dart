import 'dart:io';
import 'dart:convert';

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

  test('review: revert after a local conflict winner', () async {
    final s = controller();
    final p = peer(libraryId: theirs.manifest.libraryId);
    void save(FundusLibrary v, int min) => v.saveMediaProgress(
      workId: workId,
      fileId: fileId,
      position: MediaPosition(
        kind: MediaPositionKind.time,
        numericValue: min * 60.0,
        fileId: fileId,
      ),
      deviceId: identical(v, theirs) ? 'there' : 'here',
      updatedAt: DateTime.utc(2025, 1, 1, 0, min),
    );
    save(library.library!, 1);
    expect((await s.syncWith(p))!.pushedProgress, 1);
    save(theirs, 10);
    save(library.library!, 20);
    final conflict = (await s.syncWith(p))!.conflicts.single;
    expect(conflict.note, contains('von hier'));
    final saved = (await s.loadJournal(p)).first;
    expect(saved.canRevert, isTrue);
    final result = await s.revert(p, saved);
    expect(result, isTrue);
    expect(theirs.loadProgress(workId)?.position.numericValue, 600);
    expect(await s.revert(p, saved), isFalse);
    expect(library.library!.loadProgress(workId)?.position.numericValue, 600);
  });
  test('review: rating alone participates in manual sync', () async {
    await library.library!.setRating(workId: workId, fileId: fileId, value: 1);
    final report = await controller().syncWith(peer());
    expect(report?.pushedMarks, 1);
    expect(theirs.loadAnnotations(workId).ratings, hasLength(1));
  });
  test('review: removal of a synced rating survives sync', () async {
    final s = controller();
    final v = library.library!;
    v.saveProgress(
      workId: workId,
      fileId: fileId,
      position: const Duration(minutes: 1),
    );
    await v.setRating(workId: workId, fileId: fileId, value: 1);
    await s.syncWith(peer());
    expect(theirs.loadAnnotations(workId).ratings, hasLength(1));
    await v.deleteRating(workId: workId, fileId: fileId);
    expect(v.loadAnnotations(workId).ratings, isEmpty);
    await s.syncWith(peer());
    expect(v.loadAnnotations(workId).ratings, isEmpty);
  });
  test('review: retries progress after a temporary interruption', () async {
    await settings.savePeer(peer(libraryId: theirs.manifest.libraryId));
    theirs.saveProgress(
      workId: workId,
      fileId: fileId,
      position: const Duration(minutes: 1),
    );
    var failures = 0;
    final s = SyncController(
      settings: settings,
      library: library,
      connect: (p) => FundusRemoteClient(
        baseUri: p.baseUri,
        token: p.token,
        httpClient: InProcessClient((request) async {
          if (request.url.path.endsWith('/progress') && failures++ < 3) {
            return shelf.Response(503, body: '{}');
          }
          return server.handler(request);
        }),
      ),
    );
    await s.pullRecent();
    expect(library.library!.loadProgress(workId), isNull);
    await s.pullRecent();
    expect(library.library!.loadProgress(workId), isNotNull);
  });

  test(
    'device transfer retries just failed work and confirms its receipt',
    () async {
      final p = peer(libraryId: theirs.manifest.libraryId);
      await settings.savePeer(p);
      final mine = library.library!;
      await mine.setRating(workId: workId, value: 1);
      var available = false;
      var indexReads = 0;
      final sync = SyncController(
        settings: settings,
        library: library,
        connect: (p) => FundusRemoteClient(
          baseUri: p.baseUri,
          token: p.token,
          httpClient: InProcessClient((request) async {
            if (request.url.path.endsWith('/sync-index')) indexReads++;
            if (!available &&
                request.url.path.endsWith('/annotations/$workId')) {
              return shelf.Response(503, body: '{}');
            }
            return server.handler(request);
          }),
        ),
      );
      addTearDown(sync.dispose);
      await sync.syncWith(p);
      final target = (await sync.transferStatus()).single;
      expect(target.failed, {workId});
      expect(target.current, isFalse);
      available = true;
      await sync.retryTransfer(target);
      expect(indexReads, 1);
      expect((await sync.transferStatus()).single.current, isTrue);
      expect(theirs.loadAnnotations(workId).ratings.single.value, 1);
    },
  );

  test('review: unavailable sync index must be reported', () async {
    theirs.saveProgress(
      workId: workId,
      fileId: fileId,
      position: const Duration(minutes: 1),
    );
    final p = peer(libraryId: theirs.manifest.libraryId);
    await settings.savePeer(p);
    var calls = 0;
    final s = SyncController(
      settings: settings,
      library: library,
      connect: (p) => FundusRemoteClient(
        baseUri: p.baseUri,
        token: p.token,
        httpClient: InProcessClient((request) async {
          if (request.url.path.endsWith('/sync-index')) {
            calls++;
            return shelf.Response(503, body: '{}');
          }
          return server.handler(request);
        }),
      ),
    );
    final r = await s.syncWith(p);
    expect(calls, 3);
    expect(settings.peers.single.lastSyncAt, isNull);
    expect(settings.peers.single.lastAttemptAt, isNotNull);
    expect(s.failure != null || (r?.failures.isNotEmpty ?? false), isTrue);
  });
  test(
    'independent work notes keep identity, content and date on both devices',
    () async {
      final s = controller();
      final mine = library.library!;
      final here = (await mine.saveWorkNote(workId, 'Eine Notiz')).notes.single;
      final there = (await theirs.saveWorkNote(
        workId,
        'Noch eine Notiz',
      )).notes.single;
      final first = await s.syncWith(peer());
      expect(first?.pushedMarks, 1);
      expect(first?.pulledMarks, 1);
      for (final vault in [mine, theirs]) {
        final notes = vault.loadAnnotations(workId).notes;
        expect(notes.map((n) => n.id), unorderedEquals([here.id, there.id]));
        expect(
          notes.singleWhere((n) => n.id == here.id).createdAt,
          here.createdAt,
        );
      }
      expect((await s.syncWith(peer()))?.changedAnything, isFalse);
    },
  );
  test('review: 26 identical timestamps across two batches', () async {
    final docs = Directory('${theirs.root.path}/Documents')..createSync();
    for (var i = 0; i < 26; i++) {
      File('${docs.path}/doc$i.pdf').writeAsBytesSync([1, 2, 3]);
    }
    await theirs.index().drain<void>();
    final items = theirs.listWorks().where((w) => w.id != workId).toList();
    expect(items, hasLength(26));
    for (final item in items) {
      final f = theirs.playbackTracks(item.id).single.fileId;
      theirs.saveMediaProgress(
        workId: item.id,
        fileId: f,
        position: MediaPosition(
          kind: MediaPositionKind.page,
          numericValue: 4,
          fileId: f,
        ),
        updatedAt: DateTime.utc(2025),
      );
    }
    await settings.savePeer(peer(libraryId: theirs.manifest.libraryId));
    final seen = <String>{};
    final s = SyncController(
      settings: settings,
      library: library,
      connect: (p) => FundusRemoteClient(
        baseUri: p.baseUri,
        token: p.token,
        httpClient: InProcessClient((request) async {
          if (request.url.path.endsWith('/progress')) {
            final reply = await server.handler(request);
            final body = await reply.readAsString();
            for (final item in jsonDecode(body)['changed']) {
              expect(item['progress']['work_id'], item['work_id']);
              seen.add(item['work_id'] as String);
            }
            return shelf.Response.ok(body, headers: reply.headers);
          }
          return server.handler(request);
        }),
      ),
    );
    await s.pullRecent();
    await s.pullRecent();
    expect(seen, hasLength(26));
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
