import 'package:flutter/foundation.dart' show debugPrint;
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:fundus/data/library_controller.dart';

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

  late FundusLibrary theirs;
  late FundusLibraryRegistry registry;
  late FundusServerHandler server;
  late String workId;

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('fundus-app-sync-');

    final source = Directory('${temporary.path}/meine');
    final mine = await _library(source);
    workId = mine.listWorks().single.id;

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
  });

  tearDown(() async {
    await library.library?.shutdown();
    await theirs.shutdown();
    library.dispose();
    registry.close();
    await temporary.delete(recursive: true);
  });

  test(
    'First sync must not mark a later catalogue revision as installed',
    () async {
      final empty = await FundusLibrary.create(
        Directory('${temporary.path}/mobile'),
      );
      addTearDown(empty.shutdown);
      final url = Uri.parse('http://fundus.test');
      final id = theirs.manifest.libraryId;
      const source = 'peer-server-test';
      empty.registerPeerSource(
        sourceId: source,
        displayName: 'Test',
        libraryId: id,
        baseUrl: url.toString(),
      );
      bool changed = false;
      final client = FundusRemoteClient(
        baseUri: url,
        token: 'geheim',
        httpClient: InProcessClient((request) async {
          final response = await server.handler(request);
          if (request.url.path.endsWith('/catalogue') && !changed) {
            changed = true;
            await theirs.updateWorkMetadata(
              workId: workId,
              title: 'Nach der Änderung',
              authors: ['Autor'],
            );
            registry.lookup(id)!.invalidate();
          }
          return response;
        }),
      );
      addTearDown(client.close);
      final mirror = FundusCatalogueMirror(
        library: empty,
        client: client,
        libraryId: id,
        sourceId: source,
      );
      await mirror.run();
      expect(changed, isTrue);
      final live = await client.catalogue(id);
      expect(live.single.title, 'Nach der Änderung');
      for (int i = 1; i <= 3; i++) {
        final r = await mirror.run();
        debugPrint(
          'Delta $i: written=${r.written}, client=${empty.listWorks().single.title}, server=${live.single.title}',
        );
      }
      expect(empty.listWorks().single.title, live.single.title);
    },
  );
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
