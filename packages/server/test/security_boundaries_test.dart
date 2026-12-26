import 'dart:convert';
import 'dart:io';
import 'package:fundus_core/fundus_core.dart';
import 'package:fundus_server/fundus_server.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';
import '../../core/test/epub_package_test.dart' show epubFixture;

void main() {
  late Directory root;
  late FundusLibrary library;
  late LibraryWorkSummary visible;
  late LibraryWorkSummary hidden;
  late FundusLibraryRegistry registry;
  late Handler handler;
  late ServerActivity activity;
  late FundusPairingAuthority authority;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('fundus-boundaries-');
    final docs = Directory('${root.path}/Documents')..createSync();
    File('${docs.path}/Public.pdf').writeAsBytesSync([1, 2, 3]);
    File('${docs.path}/Secret.pdf').writeAsBytesSync([1, 2, 3]);
    library = await FundusLibrary.create(root);
    await library.index().drain<void>();
    visible = library.listWorks().firstWhere((w) => w.title == 'Public');
    hidden = library.listWorks().firstWhere((w) => w.title == 'Secret');
    await library.updateWorkMetadata(
      workId: hidden.id,
      title: hidden.title,
      authors: hidden.authors,
      contentSensitivity: 'adult_explicit',
    );
    registry = FundusLibraryRegistry()..register(library, name: 'Test');
    authority = FundusPairingAuthority(
      devices: [
        FundusPairedDevice(
          id: 'restricted',
          name: 'Phone',
          pairedAt: DateTime.now(),
          tokenHash: FundusPairingAuthority.tokenDigest('limited'),
        ),
      ],
    );
    handler = FundusServerHandler(
      token: 'host',
      activity: activity = ServerActivity(),
      serverId: 'test',
      registry: registry,
      pairingAuthority: authority,
    ).handler;
  });
  tearDown(() async {
    await library.flushSidecarWrites();
    registry.close();
    await root.delete(recursive: true);
  });
  Future<Response> request(
    String method,
    String path, [
    Object? body,
  ]) async => handler(
    Request(
      method,
      Uri.parse(
        'https://localhost/v1/libraries/${library.manifest.libraryId}/$path',
      ),
      headers: {
        'authorization': 'Bearer limited',
        'content-type': 'application/json',
      },
      body: body == null ? null : jsonEncode(body),
    ),
  );

  test(
    'authenticated dashboard reports do not contain titles or paths',
    () async {
      Future<Response> send(String token, String status) async => handler(
        Request(
          'GET',
          Uri.parse('https://localhost/v1/capabilities?hint=1'),
          headers: {
            'authorization': 'Bearer $token',
            'x-fundus-status': status,
          },
        ),
      );
      expect((await send('invalid', '1,1024')).statusCode, 401);
      expect(activity.statusFor('restricted'), isNull);
      final response = await send('limited', '1,1024');
      expect(response.statusCode, 200);
      expect(activity.statusFor('restricted')?.bytes, 1024);
      expect(activity.statusFor('restricted')?.playing, true);
      expect(await response.readAsString(), isNot(contains('1,1024')));
      await send('limited', 'clear');
      expect(activity.statusFor('restricted'), isNull);
    },
  );

  test(
    'live hints stay silent for protected records and stop after revocation',
    () async {
      final chunks = <String>[];
      final response = await handler(
        Request(
          'GET',
          Uri.parse('https://localhost/v1/changes'),
          headers: {'authorization': 'Bearer limited'},
        ),
      );
      expect(response.statusCode, 200);
      final events = response.read().transform(utf8.decoder).listen(chunks.add);
      addTearDown(events.cancel);
      final closed = events.asFuture<void>();
      await Future<void>.delayed(Duration.zero);
      expect(chunks, hasLength(1));
      expect(chunks.single.trim(), matches(RegExp(r'^data: [0-9a-f]{64}$')));
      await library.saveWorkNote(hidden.id, 'Private');
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(chunks, hasLength(1));
      await library.saveWorkNote(visible.id, 'Visible');
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(chunks, hasLength(2));
      expect(chunks.last, isNot(chunks.first));
      await authority.revoke('restricted');
      await library.saveWorkNote(visible.id, 'Later');
      await closed.timeout(const Duration(seconds: 3));
      expect(chunks, hasLength(2));
    },
  );

  test('restricted pages do not advance for protected activity', () async {
    library.saveProgress(
      workId: hidden.id,
      fileId: library.playbackTracks(hidden.id).single.fileId,
      position: const Duration(seconds: 9),
    );
    await library.saveWorkNote(hidden.id, 'Private');
    final response = await request(
      'GET',
      'progress?after_revision=0&after_marks=0&inline=1',
    );
    final page = jsonDecode(await response.readAsString());
    expect(page['changed'], isEmpty);
    expect(page['changed_marks'], isEmpty);
    expect(page['next_revision'], 0);
    expect(page['next_marks'], 0);
    expect(page['more'], isFalse);
    expect(
      library.progressPage(0, includeProtected: true).single.workId,
      hidden.id,
    );
    expect(
      library.annotationPage(0, includeProtected: true).single.workId,
      hidden.id,
    );
  });

  test(
    'guest can read only selected media, no personal data, no changes or control',
    () async {
      final id = library.manifest.libraryId;
      final invite = authority.begin(
        guest: GuestGrant(id, {visible.id, hidden.id}, null),
      );
      final result = await authority.claim(
        nonce: invite.nonce,
        pin: invite.pin,
        deviceId: 'restricted',
        deviceName: 'Gast',
      );
      final file = library.playbackTracks(visible.id).single.fileId;
      final other = library.playbackTracks(hidden.id).single.fileId;
      library.saveProgress(
        workId: visible.id,
        fileId: file,
        position: Duration(seconds: 1),
      );
      expect(authority.devices.single.id, 'restricted');
      expect(authority.authorize('limited'), isTrue);
      Future<Response> guest(String path, {String method = 'GET'}) async =>
          handler(
            Request(
              method,
              Uri.parse('https://localhost/v1/$path'),
              headers: {'authorization': 'Bearer ${result.token}'},
            ),
          );
      final path = 'libraries/$id';
      final rows =
          jsonDecode(
                await (await guest('$path/catalogue')).readAsString(),
              )['works']
              as List;
      expect(rows.single['id'], visible.id);
      expect(rows.single.containsKey('progress'), false);
      expect(
        await (await guest('libraries')).readAsString(),
        contains('"work_count":1'),
      );
      expect((await guest('$path/files/$file/content')).statusCode, 200);
      expect((await guest('$path/files/$other/content')).statusCode, 404);
      for (final endpoint in [
        'changes',
        'diagnostics',
        'diagnostics?sample=1',
      ]) {
        expect((await guest(endpoint)).statusCode, 403);
      }
      for (final uri in [
        'progress',
        'annotations/${visible.id}',
        'sync-index',
        'playlists',
        'playback-session',
      ]) {
        expect((await guest('$path/$uri')).statusCode, 403);
      }
      expect(
        (await guest('$path/progress/${visible.id}', method: 'PUT')).statusCode,
        403,
      );
      expect((await guest('remote/state')).statusCode, 403);
      expect((await guest('tts/model')).statusCode, 403);
      final open = await guest('$path/files/$file/content');
      await authority.revoke(result.device.id);
      expect(await open.read().toList(), isEmpty);
      expect((await guest('libraries')).statusCode, 401);
      final expired = authority.begin(
        guest: GuestGrant(id, {visible.id}, DateTime.utc(2000)),
      );
      await expectLater(
        authority.claim(
          nonce: expired.nonce,
          pin: expired.pin,
          deviceId: 'phone',
          deviceName: 'Gast',
        ),
        throwsA(isA<FundusPairingException>()),
      );
    },
  );

  test('a change hint stays unchanged for hidden annotations', () async {
    Future<String> hint() async {
      final r = await handler(
        Request(
          'GET',
          Uri.parse('https://localhost/v1/capabilities?hint=1'),
          headers: {'authorization': 'Bearer limited'},
        ),
      );
      return jsonDecode(await r.readAsString())['change_hint'] as String;
    }

    final before = await hint();
    await library.saveWorkNote(hidden.id, 'Private');
    expect(await hint(), before);
    await library.saveWorkNote(visible.id, 'Neu');
    expect(await hint(), isNot(before));
  });
  test(
    'a visible URL cannot delete another works bookmark or highlight',
    () async {
      final fileId = library.playbackTracks(hidden.id).single.fileId;
      final marks = await library.addBookmark(
        workId: hidden.id,
        fileId: fileId,
        position: const Duration(seconds: 3),
      );
      final markId = marks.bookmarks.single.id;
      final response = await request(
        'DELETE',
        'annotations/${visible.id}/bookmarks/$markId',
      );
      expect(response.statusCode, 200);
      expect(library.loadAnnotations(hidden.id).bookmarks.single.id, markId);
      await request('DELETE', 'annotations/${visible.id}/highlights/$markId');
      expect(library.loadAnnotations(hidden.id).bookmarks.single.id, markId);
    },
  );
  test('POST never replaces an existing inaccessible playlist', () async {
    final list = library.savePlaylist(
      name: 'Secret list',
      workIds: [hidden.id],
    );
    final response = await request('POST', 'playlists', {
      'id': list.id,
      'name': 'Overwrite',
      'work_ids': [visible.id],
    });
    expect(response.statusCode, 409);
    expect(library.loadPlaylist(list.id)?.name, 'Secret list');
  });
  test('playlist file must belong to its work', () async {
    final response = await request('POST', 'playlists', {
      'name': 'Invalid',
      'items': [
        {
          'work_id': visible.id,
          'file_id': library.playbackTracks(hidden.id).single.fileId,
        },
      ],
    });
    expect(response.statusCode, 400);
  });
  test('host never publishes another servers mirrored catalogue', () async {
    library.registerPeerSource(
      sourceId: 'peer-other',
      displayName: 'Other',
      libraryId: 'other',
      baseUrl: 'https://localhost',
    );
    final id = FundusId.generate();
    library.mirrorRemoteCatalogue(
      sourceId: 'peer-other',
      works: [RemoteWorkRecord(id: id, kind: 'document', title: 'Foreign')],
    );
    for (final path in ['works', 'catalogue', 'catalogue/index']) {
      final response = await request('GET', path);
      expect(response.statusCode, 200);
      expect(await response.readAsString(), isNot(contains(id)));
    }
  });
  test('unrelated nonces do not consume the pairing invitation', () async {
    authority = FundusPairingAuthority();
    final session = authority.begin();
    for (var i = 0; i < 8; i++) {
      await expectLater(
        authority.claim(
          nonce: 'unrelated',
          pin: '000000',
          deviceId: 'x',
          deviceName: 'X',
        ),
        throwsA(isA<FundusPairingException>()),
      );
    }
    final paired = await authority.claim(
      nonce: session.nonce,
      pin: session.pin,
      deviceId: 'real',
      deviceName: 'Real',
    );
    expect(paired.device.id, 'real');
  });
  test('restricted catalogue never exports protected custom fields', () async {
    final definition = await library.savePropertyDefinition(
      mediaKind: '',
      name: 'Private field',
      valueType: PropertyValueType.text,
      protected: true,
    );
    await library.setWorkProperty(
      workId: visible.id,
      definitionId: definition.id,
      value: 'Private value',
    );
    final reply = await request('GET', 'catalogue');
    final text = await reply.readAsString();
    expect(text, isNot(contains('Private field')));
    expect(text, isNot(contains('Private value')));
  });
  test(
    'protected tags are neither disclosed nor erased by limited tag writes',
    () async {
      await library.replaceWorkTags(visible.id, ['Public tag', 'Private tag']);
      await library.setTagProtected('Private tag', protected: true);
      for (final path in [
        'works',
        'catalogue',
        'works/${visible.id}',
        'annotations/${visible.id}',
      ]) {
        final response = await request('GET', path);
        expect(await response.readAsString(), isNot(contains('Private tag')));
      }
      final response = await request('PUT', 'annotations/${visible.id}/tags', {
        'tags': ['New public tag'],
      });
      expect(response.statusCode, 200);
      expect(await response.readAsString(), isNot(contains('Private tag')));
      expect(library.loadAnnotations(visible.id).tags, contains('Private tag'));
    },
  );
  test(
    'malformed progress cursor is a client error, not a server failure',
    () async {
      final response = await request(
        'GET',
        'progress?since=999999999999999999',
      );
      expect(response.statusCode, 400);
    },
  );

  test(
    'chapter metadata uses the same protection and library gates as file content',
    () async {
      final book = File('${root.path}/Webnovels/Secret/Novel.epub');
      await book.parent.create(recursive: true);
      await book.writeAsBytes(epubFixture());
      await library.index().drain<void>();
      final novel = library.listWorks().firstWhere(
        (work) => work.kind == 'webnovel',
      );
      await library.updateWorkMetadata(
        workId: novel.id,
        title: novel.title,
        authors: novel.authors,
        contentSensitivity: 'adult_explicit',
      );
      final fileId = library.playbackTracks(novel.id).single.fileId;
      final denied = await request('GET', 'files/$fileId/publication-manifest');
      expect(denied.statusCode, 404);
      expect(await denied.readAsString(), isNot(contains('Kapitel Eins')));
      final allowed = await handler(
        Request(
          'GET',
          Uri.parse(
            'https://localhost/v1/libraries/${library.manifest.libraryId}/files/$fileId/publication-manifest',
          ),
          headers: {'authorization': 'Bearer host'},
        ),
      );
      expect(allowed.statusCode, 200);
      final body = await allowed.readAsString();
      expect(body, contains('Kapitel Eins'));
      expect(body, isNot(contains('Erster Absatz.')));
    },
  );
}
