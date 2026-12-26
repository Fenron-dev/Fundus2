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

  for (final size in [0, 1, 12000]) {
    test(
      'Unchanged index of $size personal records uses one request',
      () async {
        final dir = await Directory.systemTemp.createTemp('fundus-requests-');
        addTearDown(() => dir.delete(recursive: true));
        final root = Directory('${dir.path}/vault');
        final created = await FundusLibrary.create(root);
        await created.shutdown();
        final db = FundusDatabase.openFile(
          File('${root.path}/.library/index.db'),
        );
        if (size > 0) {
          db.rawExecute(
            '''WITH RECURSIVE seq(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM seq WHERE i<?)
          INSERT INTO works(id,source_id,source_path,kind,title,added_at)
          SELECT 'work-'||i,'local','item-'||i,'movie','Film '||i,0 FROM seq''',
            [size],
          );
          db.rawExecute(
            '''INSERT INTO progress(work_id,user_id,position_kind,numeric_value,updated_at,device_id,operation_id)
          SELECT id,'default','time',10,1,'test','op-'||id FROM works''',
          );
        }
        db.close();
        final copy = Directory('${dir.path}/copy');
        await _copyDirectory(root, copy);
        final v = await FundusLibrary.open(root);
        final other = await FundusLibrary.open(copy);
        addTearDown(v.shutdown);
        addTearDown(other.shutdown);
        final reg = FundusLibraryRegistry()..register(other, name: 'Test');
        final handler = FundusServerHandler(
          token: 'mock',
          serverId: 'test',
          registry: reg,
        ).handler;
        final client = FundusRemoteClient(
          baseUri: Uri.parse('http://fundus.test'),
          token: 'mock',
          httpClient: InProcessClient(handler),
        );
        addTearDown(client.close);
        calls.clear();
        sent = 0;
        received = 0;
        latency = 0;
        final local = await v.syncSignatures();
        final worth = await client.worksWorthSyncing(
          other.manifest.libraryId,
          known: local,
        );
        expect(received, lessThan(256));
        expect(worth, hasLength(size));
        final result = await FundusSync(
          library: v,
          client: client,
          libraryId: other.manifest.libraryId,
          deviceId: 'phone',
          deviceName: 'Test',
        ).run(workIds: worth, localSignatures: local);
        expect(result.failures, isEmpty);
        expect(calls.values.fold<int>(0, (n, c) => n + c), 1);
        debugPrint('Index $size works: one request, $received response bytes');
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }
  test(
    'Count client requests and payload bytes for 100 works',
    () async {
      temporary = await Directory.systemTemp.createTemp('fundus-metrics-');
      addTearDown(() => temporary.delete(recursive: true));
      final from = Directory('${temporary.path}/from');
      final to = Directory('${temporary.path}/to');
      for (var i = 0; i < 100; i++) {
        final file = File(
          '${from.path}/Hörbücher/Autor/Band $i/01 - Kapitel.mp3',
        );
        await file.create(recursive: true);
        await file.writeAsBytes(List.filled(100, i));
      }
      final original = await FundusLibrary.create(from);
      await original.index().drain<void>();
      final all = original.listWorks();
      expect(all, hasLength(100));
      await original.shutdown();
      await _copyDirectory(from, to);
      library = LibraryController();
      await library.open(from);
      final mine = library.library!;
      theirs = await FundusLibrary.open(to);
      registry = FundusLibraryRegistry()..register(theirs, name: 'Test');
      server = FundusServerHandler(
        token: 'mock',
        serverId: 'test',
        serverName: 'Test',
        registry: registry,
      );
      settings = AppSettings.inMemory();
      final p = PeerConnection(
        serverId: 'test',
        name: 'Test',
        baseUrl: 'http://fundus.test',
        token: 'mock',
        libraryId: theirs.manifest.libraryId,
      );
      await settings.savePeer(p);
      SyncController controller() => SyncController(
        settings: settings,
        library: library,
        connect: (peer) => FundusRemoteClient(
          baseUri: peer.baseUri,
          token: peer.token,
          httpClient: InProcessClient(server.handler),
        ),
      );
      final sync = controller();
      addTearDown(() async {
        sync.dispose();
        await mine.shutdown();
        await theirs.shutdown();
        library.dispose();
        registry.close();
      });
      Future<void> run(
        String label,
        Future<dynamic> Function() op, {
        int lag = 0,
      }) async {
        calls.clear();
        received = 0;
        sent = 0;
        latency = lag;
        final sw = Stopwatch()..start();
        final result = await op();
        sw.stop();
        if (result is SyncReport) {
          expect(result.failures, isEmpty);
          expect(result.skipped, 0);
        } else {
          expect(result, isA<Set<String>>());
        }
        final count = calls.values.fold<int>(0, (a, b) => a + b);
        if (label == 'Initial send') {
          expect(count, lessThanOrEqualTo(10));
          expect(
            theirs.listWorks().where(
              (w) => theirs.loadProgress(w.id)?.position.numericValue == 10,
            ),
            hasLength(100),
          );
        } else if (label == 'Single local change') {
          expect(count, lessThanOrEqualTo(3));
        } else {
          expect(count, 1, reason: label);
        }
        debugPrint(
          '$label | requests=${calls.values.fold<int>(0, (a, b) => a + b)} | $calls | received=$received sent=$sent | ${sw.elapsedMilliseconds} ms | ${result is SyncReport ? result.summary : result.length}',
        );
      }

      void save(FundusLibrary vault, String id, int seconds) {
        vault.saveProgress(
          workId: id,
          fileId: vault.playbackTracks(id).first.fileId,
          position: Duration(seconds: seconds),
          deviceId: identical(vault, mine) ? settings.deviceKey : 'server',
        );
      }

      await run('No personal data', () => sync.syncWith(p));
      for (final work in all) {
        save(mine, work.id, 10);
      }
      await run('Initial send', () => sync.syncWith(p));
      await run('No changes', () => sync.syncWith(p));
      await run(
        'No changes, 8 ms added per call',
        () => sync.syncWith(p),
        lag: 8,
      );
      save(mine, all.first.id, 20);
      await run('Single local change', () => sync.syncWith(p));
      expect(theirs.loadProgress(all.first.id)?.position.numericValue, 20);
      for (var n = 1; n <= 4; n++) {
        await run('Initial background page $n', sync.pullRecent);
      }
      await run('Idle background', sync.pullRecent);
      save(theirs, all[1].id, 25);
      await run('One server change background', sync.pullRecent);
      final choice = mine.progressChoice(all[1].id);
      debugPrint(
        'Server change: local=${mine.loadProgress(all[1].id)?.position.numericValue} proposed=${choice?.position.numericValue}',
      );
      expect(choice?.position.numericValue, 25);
      await run('Idle background after one change', sync.pullRecent);
      final restarted = controller();
      await run('After recreating controller', restarted.pullRecent);
      restarted.dispose();
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

int sent = 0, received = 0, latency = 0;
final calls = <String, int>{};

class InProcessClient extends http.BaseClient {
  InProcessClient(this._handler);

  final shelf.Handler _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = request is http.Request ? request.bodyBytes : null;
    final seg = request.url.pathSegments;
    final path = seg.length > 3
        ? seg[3] + (seg.length > 4 ? '/item' : '')
        : seg.last;
    final key = '${request.method} $path';
    calls.update(key, (n) => n + 1, ifAbsent: () => 1);
    sent += body?.length ?? 0;
    if (latency > 0) {
      await Future<void>.delayed(Duration(milliseconds: latency));
    }
    final response = await _handler(
      shelf.Request(
        request.method,
        request.url,
        headers: request.headers,
        body: body,
      ),
    );
    final bytes = await response.read().expand((chunk) => chunk).toList();
    received += bytes.length;
    return http.StreamedResponse(
      Stream.value(bytes),
      response.statusCode,
      headers: response.headers,
      request: request,
      contentLength: bytes.length,
    );
  }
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
