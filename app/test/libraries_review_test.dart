import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fundus/app/app_settings.dart';
import 'package:fundus/data/library_controller.dart';
import 'package:fundus/data/peer_connection.dart';
import 'package:fundus/data/peer_library.dart';
import 'package:fundus/data/sync_controller.dart';
import 'package:archive/archive.dart';
import 'package:fundus_core/fundus_core.dart';
import 'package:fundus_server/fundus_server.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;

/// A phone opening the library of a Mac it is paired with.
///
/// This is the case the sync could not answer: the library is over there and
/// is never coming over here. What is tried is the whole chain — the
/// catalogue arriving as ordinary works, a file being fetched for a reader,
/// and the reading state going back the other way.
void main() {
  late Directory temporary;
  late FundusLibrary theirs;
  late FundusLibraryRegistry registry;
  late HttpServer socket;
  late LibraryController library;
  late AppSettings settings;
  late PeerLibraries peers;

  /// Was der Server gefragt wurde — „wie oft" ist hier die eigentliche
  /// Prüfung.
  late List<String> requests;

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('fundus-peer-');

    final source = Directory('${temporary.path}/mac');
    final work = Directory('${source.path}/Hörbücher/Karl May/Der Schacht');
    await work.create(recursive: true);
    await File(
      '${work.path}/01 - Anfang.mp3',
    ).writeAsBytes(List.filled(2048, 7));

    // Ein Album: mehrere Stücke in einem Werk.
    final album = Directory('${source.path}/Musik/Kraftwerk/Autobahn');
    await album.create(recursive: true);
    for (final track in ['01', '02']) {
      await File('${album.path}/$track.mp3').writeAsBytes(List.filled(512, 3));
    }

    // Und ein Manga, denn genau der ließ sich vom Handy aus nicht öffnen.
    final manga = Directory('${source.path}/Manga/Klingenwind');
    await manga.create(recursive: true);
    final archive = Archive()
      ..add(ArchiveFile.bytes('001.jpg', List.filled(8, 1)))
      ..add(ArchiveFile.bytes('002.jpg', List.filled(8, 1)));
    await File(
      '${manga.path}/Band 1.cbz',
    ).writeAsBytes(ZipEncoder().encodeBytes(archive));

    theirs = await FundusLibrary.create(source);
    await for (final _ in theirs.index()) {}

    registry = FundusLibraryRegistry()..register(theirs, name: 'Hörbücher');
    requests = [];
    socket = await shelf_io.serve(
      FundusServerHandler(
        token: 'geheim',
        serverId: 'server-test',
        serverName: 'Mac',
        registry: registry,
        requestObserver: (event) =>
            requests.add('${event.method} ${event.resource}'),
      ).handler,
      'localhost',
      0,
    );

    library = LibraryController();
    settings = AppSettings.inMemory();
    peers = PeerLibraries(
      settings: settings,
      library: library,
      storageRoot: () async => Directory('${temporary.path}/handy-speicher'),
    );
  });

  tearDown(() async {
    peers.dispose();
    library.dispose();
    await socket.close(force: true);
    registry.close();
    await temporary.delete(recursive: true);
  });

  PeerConnection peer() => PeerConnection(
    serverId: 'server-test',
    name: 'Mac',
    baseUrl: 'http://localhost:${socket.port}',
    token: 'geheim',
  );

  test('manual sync covers both libraries on one server', () async {
    final hhhRoot = Directory('${temporary.path}/hhh');
    await Directory('${hhhRoot.path}/Hörbücher/HHH').create(recursive: true);
    await File(
      '${hhhRoot.path}/Hörbücher/HHH/Beispiel.mp3',
    ).writeAsBytes(List.filled(128, 4));
    final hhh = await FundusLibrary.create(hhhRoot);
    await for (final _ in hhh.index()) {}
    registry.register(hhh, name: 'HHH');
    addTearDown(() {
      hhh.close();
    });

    expect(await peers.connect(peer()), isTrue, reason: peers.failure ?? '');
    expect(peers.connected, hasLength(2));
    expect(
      library.sources.map((source) => source.displayName),
      contains('Mac · HHH'),
    );
    expect(
      library.works.map((work) => work.title),
      containsAll(['Der Schacht', 'HHH']),
    );

    final sync = SyncController(settings: settings, library: library);
    addTearDown(sync.dispose);
    final v = library.library!;
    final remote = [theirs, hhh].firstWhere(
      (r) => r.manifest.libraryId != settings.peers.single.libraryId,
    );
    final w = remote.listWorks().first;
    final f = remote.playbackTracks(w.id).first;
    expect(v.workSummary(w.id), isNotNull);
    v.saveProgress(
      workId: w.id,
      fileId: f.fileId,
      position: const Duration(seconds: 55),
      deviceId: settings.deviceKey,
    );
    final before = await sync.transferStatus();
    expect(before, hasLength(2));
    expect(
      before.where((row) => row.pending == 1).single.id,
      remote.manifest.libraryId,
    );
    final r = await sync.syncAll();
    expect((await sync.transferStatus()).every((row) => row.current), isTrue);
    expect(r?.pushedProgress, 1);
    final received = remote.loadProgress(w.id);
    await sync.pushWork(w.id);
    expect(received?.position.numericValue, 55);
    await v.setRating(workId: w.id, value: 1);
    expect(
      (await sync.transferStatus()).where((row) => !row.current).single.id,
      remote.manifest.libraryId,
    );
    final profile = await v.saveProfile('Zweitprofil');
    await library.switchProfile(profile);
    expect(library.library!.loadProgress(w.id), isNull);
    expect(await sync.syncAll(), isNull);
    expect(sync.failure, contains('Standardprofil'));
  });
}
