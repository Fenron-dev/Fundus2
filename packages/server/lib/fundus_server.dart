import 'dart:async';
import 'dart:typed_data';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:fundus_core/fundus_core.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException;

export 'src/pairing.dart';
export 'src/remote_control.dart';

import 'src/pairing.dart';
import 'src/remote_control.dart';
import 'src/comic_archive.dart';
import 'src/speech_models.dart';

/// Eine Bibliothek, wie sie nach außen bedient wird.
///
/// Der Katalog wird gehalten, nicht eingefroren. Beides ist nötig: eine
/// Datei-Anfrage darf nicht zehntausend Werke neu lesen, und ein Gerät darf
/// nicht den Stand von gestern bekommen. Deshalb liegt hier ein Abzug mit
/// Verfallsdatum — und wer weiß, dass sich etwas geändert hat (ein Scan, eine
/// geänderte Angabe), sagt es mit [invalidate].
///
/// Vorher wurde der Abzug im Konstruktor genommen und nie wieder: wer die
/// Freigabe vor dem ersten Scan einschaltete, teilte für immer eine leere
/// Bibliothek.
final class SharedFundusLibrary {
  SharedFundusLibrary({
    required this.name,
    required this.library,
    this.freshness = const Duration(seconds: 30),
  });

  final String name;
  final FundusLibrary library;

  /// Wie lange ein Abzug ohne Nachfrage gilt.
  final Duration freshness;

  List<LibraryWorkSummary> _works = const [];
  Map<String, LibraryWorkSummary> _worksById = const {};
  final Map<String, List<LibraryPlaybackTrack>> _tracksByWork = {};
  final Map<String, ({LibraryWorkSummary work, LibraryPlaybackTrack track})>
  _tracksById = {};
  final Map<String, String> _catalogueHashes = {};
  DateTime? _readAt;
  int? _revision;
  String _snapshot = FundusId.generate();
  final String _session = FundusId.generate();
  Set<String> _publicTags = const {};
  bool _failed = false;
  bool _probeUsable = true;
  void markUnusable() {
    _failed = true;
  }

  /// Updated by the host's asynchronous, read-only probe. A request must not
  /// issue its own synchronous SQLite health query on the UI isolate.
  void recordProbe(bool usable) {
    _probeUsable = usable;
    if (!usable) _failed = true;
  }

  Set<String> get publicTags {
    _ensureFresh();
    return _publicTags;
  }

  String get id => library.manifest.libraryId;

  /// Ob die Bibliothek dahinter noch antwortet.
  bool get isUsable => !_failed && !library.isClosed && _probeUsable;

  List<LibraryWorkSummary> get works {
    _ensureFresh();
    return _works;
  }

  LibraryWorkSummary? findWork(String workId) {
    _ensureFresh();
    return _worksById[workId];
  }

  /// Sagt, dass der Katalog nicht mehr stimmt. Gelesen wird erst wieder,
  /// wenn ihn jemand braucht.
  void invalidate() => _readAt = null;

  void _ensureFresh() {
    final revision = library.catalogueRevision;
    if (_readAt != null && revision == _revision) return;
    _works = library
        .listWorks()
        .where((work) => work.sourceId == FundusDatabase.localSourceId)
        .toList(growable: false);
    _worksById = {for (final work in _works) work.id: work};
    _publicTags = library.listTags().toSet();
    _tracksByWork.clear();
    _tracksById.clear();
    _catalogueHashes.clear();
    _readAt = DateTime.now();
    _revision = revision;
    _snapshot = FundusId.generate();
  }

  List<LibraryPlaybackTrack> tracksFor(String workId) {
    _ensureFresh();
    return _tracksForCurrentSnapshot(workId);
  }

  /// A catalogue response already checked the revision once before taking
  /// its work snapshot. Do not hit SQLite again for every file of every work.
  List<LibraryPlaybackTrack> _tracksForCurrentSnapshot(String workId) {
    return _tracksByWork.putIfAbsent(workId, () {
      final tracks = library.playbackTracks(workId);
      final work = _worksById[workId];
      if (work != null) {
        for (final track in tracks) {
          _tracksById[track.fileId] = (work: work, track: track);
        }
      }
      return tracks;
    });
  }

  /// A subtitle file of a work this library shares, with that work.
  ({LibraryWorkSummary work, LibrarySubtitle subtitle})? findSubtitle(
    String fileId,
  ) {
    _ensureFresh();
    final workId = library.workIdForSubtitle(fileId);
    if (workId == null) return null;
    final work = _worksById[workId];
    if (work == null) return null;
    for (final track in tracksFor(workId)) {
      for (final subtitle in track.subtitles) {
        if (subtitle.fileId == fileId && !subtitle.isRemote) {
          return (work: work, subtitle: subtitle);
        }
      }
    }
    return null;
  }

  ({LibraryWorkSummary work, LibraryPlaybackTrack track})? findTrack(
    String fileId,
  ) {
    _ensureFresh();
    final cached = _tracksById[fileId];
    if (cached != null) return cached;
    final workId = library.workIdForFile(fileId);
    if (workId == null) return null;
    final work = _worksById[workId];
    if (work == null) return null;
    tracksFor(workId);
    return _tracksById[fileId];
  }
}

final class FundusLibraryRegistry {
  final Map<String, SharedFundusLibrary> _libraries = {};

  List<SharedFundusLibrary> get libraries =>
      List.unmodifiable(_libraries.values);

  void register(FundusLibrary library, {required String name}) {
    _libraries[library.manifest.libraryId] = SharedFundusLibrary(
      name: name.trim().isEmpty ? 'Fundus' : name.trim(),
      library: library,
    );
  }

  SharedFundusLibrary? lookup(String id) => _libraries[id];

  SharedFundusLibrary? unregister(String id) => _libraries.remove(id);

  void close() {
    for (final entry in _libraries.values) {
      entry.library.close();
    }
    _libraries.clear();
  }
}

/// Local counters for authenticated requests. Never retain URLs, tokens or titles.
final class ServerActivity {
  ServerActivity({this.deviceLimit});
  final int Function(String id)? deviceLimit;
  final _clock = Stopwatch()..start();
  final _slots = <String, int>{};
  final _bytes = <String, int>{};
  int bytesFor(String id) => _bytes[id] ?? 0;
  final _reports = <String, ({DateTime at, bool playing, int bytes})>{};
  final _playingStreams = <String, int>{};
  int streamsFor(String id) => _playingStreams[id] ?? 0;
  int downloadsFor(String id) => (_streaming[id] ?? 0) - streamsFor(id);
  DateTime? lastSeen(String id) => _seen[id];
  void contact(String id) => _seen[id] = DateTime.now();
  ({DateTime at, bool playing, int bytes})? statusFor(
    String id, {
    DateTime? now,
  }) {
    final status = _reports[id];
    if (status == null ||
        (now ?? DateTime.now()).difference(status.at) >=
            const Duration(seconds: 55)) {
      return null;
    }
    return status;
  }

  void report(String id, String? raw) {
    if (raw == null) return;
    if (raw == 'clear') {
      _reports.remove(id);
      return;
    }
    if (!RegExp(r'^[01],[0-9]{1,16}$').hasMatch(raw)) return;
    _reports[id] = (
      at: DateTime.now(),
      playing: raw.startsWith('1,'),
      bytes: int.parse(raw.substring(2)),
    );
  }

  int _players = 0;
  // Reserve byte time synchronously so concurrent requests share one budget.
  Future<void> _pace(String? device, int bytes, bool download) async {
    final cap = device == null ? 0 : deviceLimit?.call(device) ?? 0;
    final now = _clock.elapsedMicroseconds;
    int delay = 0;
    if (cap > 0 && device != null) {
      final end =
          (_slots[device] ?? 0).clamp(now, 1 << 62) +
          (bytes * 1000000 / (cap * 1048576)).ceil();
      _slots[device] = end;
      delay = end - now;
    }
    if (download && _players > 0) {
      final background = (bytes * 1000000 / 1048576).ceil();
      if (delay < background) delay = background;
    }
    if (delay > 0) await Future<void>.delayed(Duration(microseconds: delay));
  }

  int activeTransfers = 0, bytesServed = 0, errors = 0, requests = 0;
  DateTime? lastSyncRequest;
  final Map<String, DateTime> _seen = {};
  final Map<String, int> _streaming = {};
  bool active(String id) =>
      (_streaming[id] ?? 0) > 0 ||
      (_seen[id] != null &&
          DateTime.now().difference(_seen[id]!) < const Duration(minutes: 2));

  Handler observe(Handler inner) => (request) async {
    final device = request.context['fundus_device_id'] as String?;
    final now = DateTime.now();
    if (device != null) _seen[device] = now;
    final resource = FundusServerHandler._resourceType(
      request.url.pathSegments,
    );
    requests++;
    final response = await inner(request);
    if (response.statusCode >= 400) {
      errors++;
      return response;
    }
    if (resource == 'progress' || resource == 'annotations') {
      lastSyncRequest = now;
    }
    if (request.method != 'GET' ||
        !{'content', 'comic_pages'}.contains(resource)) {
      return response;
    }
    final download = request.headers['x-fundus-transfer'] == 'download';
    Stream<List<int>> count() async* {
      activeTransfers++;
      if (!download) _players++;
      if (device != null) {
        _streaming.update(device, (n) => n + 1, ifAbsent: () => 1);
        if (!download) {
          _playingStreams.update(device, (n) => n + 1, ifAbsent: () => 1);
        }
      }
      try {
        await for (final bytes in response.read()) {
          await _pace(device, bytes.length, download);
          if (device != null) {
            _bytes.update(
              device,
              (n) => n + bytes.length,
              ifAbsent: () => bytes.length,
            );
          }
          bytesServed += bytes.length;
          yield bytes;
        }
      } finally {
        activeTransfers--;
        if (!download) _players--;
        if (device != null) {
          _streaming.update(device, (n) => n - 1);
          if (!download) _playingStreams.update(device, (n) => n - 1);
          _seen[device] = DateTime.now();
        }
      }
    }

    return response.change(body: count());
  };
}

final class FundusServerRequestEvent {
  const FundusServerRequestEvent({
    required this.method,
    required this.resource,
    required this.statusCode,
    this.workId,
    this.libraryId,
    this.failure,
  });

  final String method;
  final String resource;
  final int statusCode;

  /// Welche Bibliothek gemeint war, wo die Adresse eine nennt.
  final String? libraryId;

  /// Woran es lag, wenn der Handler geflogen ist.
  ///
  /// Vorher wurde die Ausnahme vollständig verschluckt und durch ein blankes
  /// `internal_error` ersetzt. Im Protokoll stand der Status, aber nichts über
  /// die Ursache — ein 500 war damit nicht untersuchbar, sondern nur zu
  /// bemerken.
  final String? failure;

  /// Um welches Werk es ging, wo die Adresse eines nennt.
  ///
  /// Damit weiß die Seite, die den Server hält, was sich unter ihr geändert
  /// hat: ein Handy, das seinen Lesestand schickt, schreibt in dieselbe
  /// Bibliothek, die auf dem Bildschirm steht — und die zeigte den alten
  /// Stand, bis jemand von Hand aufgefrischt hat.
  final String? workId;
}

typedef FundusServerRequestObserver =
    void Function(FundusServerRequestEvent event);

final class FundusServerHandler {
  FundusServerHandler({
    required this.token,
    required this.serverId,
    this.serverName = 'Fundus',
    FundusLibraryRegistry? registry,
    this.pairingAuthority,
    this.requestObserver,
    this.activity,
    this.onLibraryUnusable,
    this.speechModelDirectory,
    this.remoteControl,
  }) : registry = registry ?? FundusLibraryRegistry();

  /// The player of this machine, for paired devices allowed to steer it.
  final FundusRemoteControl? remoteControl;

  final String token;
  final String serverId;
  final String serverName;
  final FundusLibraryRegistry registry;
  final FundusPairingAuthority? pairingAuthority;
  final FundusServerRequestObserver? requestObserver;
  final ServerActivity? activity;
  final String? Function()? speechModelDirectory;
  final SharedSpeechModel _speechModel = SharedSpeechModel();

  /// Wird gerufen, wenn eine registrierte Bibliothek nicht mehr antwortet.
  ///
  /// Der Server kann sie nicht selbst wieder öffnen — er kennt nur das
  /// geöffnete Handle, nicht den Ordner dahinter. Wer ihn hält, schon.
  final void Function(String libraryId)? onLibraryUnusable;
  final ComicArchiveService _comicArchives = const ComicArchiveService();
  final Map<String, ({int size, int modified, ComicArchiveManifest manifest})>
  _comicManifestCache = {};

  Handler get handler {
    final router = Router()
      ..get('/health', _health)
      ..get('/api/v1/info', _capabilities)
      ..get('/v1/health', _health)
      ..post('/v1/pairing/claim', _claimPairing)
      ..get('/v1/capabilities', _capabilities)
      ..get('/v1/changes', _changeStream)
      ..get('/v1/diagnostics', _diagnostics)
      ..get('/v1/tts/model', _speechModelManifest)
      ..get('/v1/tts/models/<modelId>/files/<index>', _speechModelFile)
      ..get('/v1/libraries', _libraries)
      ..get('/v1/libraries/<libraryId>/works', _works)
      ..get('/v1/libraries/<libraryId>/catalogue', _catalogue)
      ..get('/v1/libraries/<libraryId>/catalogue/index', _catalogueIndex)
      ..get('/v1/libraries/<libraryId>/works/<workId>', _work)
      ..get('/v1/libraries/<libraryId>/works/<workId>/cover', _cover)
      ..get('/v1/libraries/<libraryId>/files/<fileId>', _file)
      ..get('/v1/libraries/<libraryId>/files/<fileId>/comic/pages', _comicPages)
      ..get(
        '/v1/libraries/<libraryId>/files/<fileId>/comic/pages/<pageIndex>',
        _comicPage,
      )
      ..get('/v1/libraries/<libraryId>/files/<fileId>/content', _content)
      ..get('/v1/libraries/<libraryId>/playlists', _playlists)
      ..post('/v1/libraries/<libraryId>/playlists', _createPlaylist)
      ..get('/v1/libraries/<libraryId>/playlists/<playlistId>', _playlist)
      ..put('/v1/libraries/<libraryId>/playlists/<playlistId>', _savePlaylist)
      ..delete(
        '/v1/libraries/<libraryId>/playlists/<playlistId>',
        _deletePlaylist,
      )
      ..get('/v1/libraries/<libraryId>/playback-session', _playbackSession)
      ..put('/v1/libraries/<libraryId>/playback-session', _savePlaybackSession)
      ..get('/v1/libraries/<libraryId>/sync-index', _syncIndex)
      ..get('/v1/libraries/<libraryId>/progress', _progressChanges)
      ..post('/v1/libraries/<libraryId>/progress', _progressBatch)
      ..get('/v1/libraries/<libraryId>/progress/<workId>', _progress)
      ..put('/v1/libraries/<libraryId>/progress/<workId>', _saveProgress)
      ..get('/v1/libraries/<libraryId>/annotations/<workId>', _annotations)
      ..post('/v1/libraries/<libraryId>/annotations/<workId>/notes', _saveNote)
      ..post(
        '/v1/libraries/<libraryId>/annotations/<workId>/removed',
        _removeMark,
      )
      ..put('/v1/libraries/<libraryId>/annotations/<workId>/tags', _saveTags)
      ..put(
        '/v1/libraries/<libraryId>/annotations/<workId>/rating',
        _saveRating,
      )
      ..delete(
        '/v1/libraries/<libraryId>/annotations/<workId>/rating',
        _deleteRating,
      )
      ..post(
        '/v1/libraries/<libraryId>/annotations/<workId>/bookmarks',
        _saveBookmark,
      )
      ..delete(
        '/v1/libraries/<libraryId>/annotations/<workId>/bookmarks/<annotationId>',
        _deleteBookmark,
      )
      ..post(
        '/v1/libraries/<libraryId>/annotations/<workId>/highlights',
        _saveHighlight,
      )
      ..delete(
        '/v1/libraries/<libraryId>/annotations/<workId>/highlights/<annotationId>',
        _deleteHighlight,
      )
      ..get(
        '/v1/libraries/<libraryId>/reader-settings/<workId>/<deviceKey>/<readerKind>',
        _readerProfile,
      )
      ..put(
        '/v1/libraries/<libraryId>/reader-settings/<workId>/<deviceKey>/<readerKind>',
        _saveReaderProfile,
      )
      ..get(
        '/v1/libraries/<libraryId>/files/<fileId>/publication-manifest',
        _publicationManifest,
      )
      ..get(
        '/v1/libraries/<libraryId>/progress/<workId>/revisions',
        _progressRevisions,
      )
      ..post(
        '/v1/libraries/<libraryId>/progress/<workId>/revisions/<revision>/restore',
        _restoreProgressRevision,
      )
      ..get('/v1/remote/state', _remoteState)
      ..post('/v1/remote/commands', _remoteCommand);
    return Pipeline()
        .addMiddleware(_requestBodyLimit())
        .addMiddleware(_compression())
        .addMiddleware(_requestDiagnostics())
        .addMiddleware(_authentication())
        .addMiddleware((inner) => activity?.observe(inner) ?? inner)
        .addMiddleware(_jsonErrors())
        .addHandler(router.call);
  }

  /// Packs JSON on the way out, where the client says it can unpack it.
  ///
  /// A catalogue is the case this exists for: thousands of works described in
  /// text, most of it repeated words — titles, authors, kinds. It compresses
  /// to a fraction, and over a home network that fraction is the difference
  /// between a list that appears and a list that arrives.
  ///
  /// Only text, and only above a size where the packing costs less than it
  /// saves. Media is already compressed; packing a video again would burn
  /// processor time to make it very slightly larger.
  Middleware _compression() {
    return (inner) {
      return (request) async {
        final response = await inner(request);
        final accepts =
            request.headers['accept-encoding']?.toLowerCase().contains(
              'gzip',
            ) ??
            false;
        final type = response.headers['content-type'] ?? '';
        if (!accepts ||
            !type.startsWith('application/json') ||
            response.headers.containsKey('content-encoding')) {
          return response;
        }
        // Keep the response in UTF-8 bytes. Reading as String and encoding it
        // again created a second full-size buffer and counted UTF-16 code
        // units instead of the actual wire bytes.
        final body = await response.read().fold<List<int>>(
          <int>[],
          (all, chunk) => all..addAll(chunk),
        );
        if (body.length < _compressAbove) {
          return response.change(body: body);
        }
        final packed = gzip.encode(body);
        return response.change(
          headers: {
            'content-encoding': 'gzip',
            'content-length': '${packed.length}',
            // Anything in front of this has to know the answer varies.
            'vary': 'Accept-Encoding',
          },
          body: packed,
        );
      };
    };
  }

  /// Below this, packing is noise: a few hundred bytes of JSON travel in one
  /// packet either way.
  static const _compressAbove = 1024;

  /// JSON writes are small protocol messages, never media uploads. Bound them
  /// before authentication and while reading chunked requests so a LAN peer
  /// cannot exhaust the server by sending an unbounded body.
  static const _maxJsonRequestBytes = 256 * 1024;

  Middleware _requestBodyLimit() {
    return (inner) {
      return (request) {
        final length = int.tryParse(
          request.headers[HttpHeaders.contentLengthHeader] ?? '',
        );
        if (length != null && length > _maxJsonRequestBytes) {
          return _json({'error': 'request_too_large'}, statusCode: 413);
        }
        return inner(request);
      };
    };
  }

  Middleware _requestDiagnostics() {
    return (inner) {
      return (request) async {
        final response = await inner(request);
        requestObserver?.call(
          FundusServerRequestEvent(
            method: request.method,
            resource: _resourceType(request.url.pathSegments),
            statusCode: response.statusCode,
            workId: _workIdIn(request.url.pathSegments),
            libraryId: _libraryIdIn(request.url.pathSegments),
            failure: response.context['fundus_failure'] as String?,
          ),
        );
        return response;
      };
    };
  }

  /// Das Werk, um das es in einer Adresse geht.
  ///
  /// Die Adressen sind gleich gebaut: hinter „progress", „annotations" oder
  /// „works" steht, wen es angeht.
  static String? _workIdIn(List<String> segments) {
    for (final marker in const ['progress', 'annotations', 'works']) {
      final at = segments.indexOf(marker);
      if (at >= 0 && at + 1 < segments.length) return segments[at + 1];
    }
    return null;
  }

  static String _resourceType(List<String> segments) {
    if (segments.contains('comic')) return 'comic_pages';
    if (segments.contains('content')) return 'content';
    if (segments.contains('cover')) return 'cover';
    if (segments.contains('playlists')) return 'playlists';
    if (segments.contains('playback-session')) return 'playback_session';
    if (segments.contains('progress')) return 'progress';
    if (segments.contains('annotations')) return 'annotations';
    if (segments.contains('reader-settings')) return 'reader_settings';
    if (segments.contains('catalogue')) return 'catalogue';
    if (segments.contains('works')) return 'works';
    if (segments.contains('libraries')) return 'libraries';
    if (segments.contains('pairing')) return 'pairing';
    if (segments.contains('capabilities') || segments.contains('info')) {
      return 'capabilities';
    }
    if (segments.contains('health')) return 'health';
    return 'other';
  }

  /// Ob dieser Server gerade etwas ausliefern kann.
  ///
  /// „ok" hieß hier bisher nur, dass der Steckplatz besetzt ist — die
  /// Bibliotheken wurden nicht angefasst. Ein Server, dessen Katalog
  /// weggebrochen war, meldete sich damit weiter grün, während jede echte
  /// Anfrage scheiterte. Das ist die unangenehmste Sorte Fehler: das Gerät
  /// sagt, es sei verbunden, und nichts davon stimmt.
  /// Diese Auskunft geht ohne Anmeldung heraus — sie sagt deshalb nur, ob
  /// überhaupt etwas ausgeliefert werden kann, und nicht wie viel. Wie viele
  /// Bibliotheken ein Server hält, ist nichts, was ein ungekoppeltes Gerät im
  /// Netz erfahren muss; wer gekoppelt ist, bekommt sie ohnehin aufgezählt.
  Response _health(Request request) {
    final libraries = registry.libraries;
    final healthy = libraries.any((entry) => entry.isUsable);
    return _json({
      'status': healthy ? 'ok' : 'unavailable',
      'server_id': serverId,
      'api_version': 1,
    }, statusCode: healthy ? 200 : HttpStatus.serviceUnavailable);
  }

  Future<Response> _claimPairing(Request request) async {
    final authority = pairingAuthority;
    if (authority == null || authority.activeSession == null) {
      return _json({'error': 'pairing_unavailable'}, statusCode: 403);
    }
    final decoded = await _readJson(request);
    if (decoded == null) {
      return _badRequest('invalid_pairing_request');
    }
    try {
      final result = await authority.claim(
        nonce: decoded['nonce'] is String ? decoded['nonce'] as String : '',
        pin: decoded['pin'] is String ? decoded['pin'] as String : '',
        deviceId: decoded['device_id'] is String
            ? decoded['device_id'] as String
            : '',
        deviceName: decoded['device_name'] is String
            ? decoded['device_name'] as String
            : '',
      );
      return _json({
        'server_id': serverId,
        'server_name': serverName,
        'device_id': result.device.id,
        'token': result.token,
      });
    } on FundusPairingException catch (error) {
      final code = switch (error.failure) {
        FundusPairingFailure.unavailable => 'pairing_unavailable',
        FundusPairingFailure.invalid => 'invalid_pairing_code',
        FundusPairingFailure.expired => 'pairing_expired',
        FundusPairingFailure.locked => 'pairing_locked',
      };
      return _json({'error': code}, statusCode: 403);
    }
  }

  static final _sample = Uint8List(512 * 1024);
  Response _diagnostics(Request request) => Response.ok(
    request.url.queryParameters['sample'] == '1' ? _sample : const <int>[1],
    headers: const {
      'content-type': 'application/octet-stream',
      'cache-control': 'no-store, no-transform',
    },
  );

  final _listeners = <String, void Function()>{};

  /// Only the visibility-filtered digest crosses this channel. Reconciliation
  /// uses the ordinary authenticated, revision-checked routes.
  Response _changeStream(Request request) {
    final device = request.context['fundus_device_id'] as String?;
    final key = device == null ? 'host' : 'device/$device';
    final bearer = request.headers['authorization']!.substring(7);
    final watched = registry.libraries
        .where((e) => e.isUsable && _canAccessLibrary(request, e.id))
        .toList();
    final subscriptions = <StreamSubscription<void>>[];
    Timer? pending, pulse;
    String? last;
    late StreamController<List<int>> output;
    bool stopped = false;
    void stop() {
      if (stopped) return;
      stopped = true;
      _listeners.remove(key);
      pending?.cancel();
      pulse?.cancel();
      for (final sub in subscriptions) {
        unawaited(sub.cancel());
      }
      unawaited(output.close());
    }

    void send({bool heartbeat = false}) {
      if (stopped) return;
      if (output.isPaused) {
        if (heartbeat) stop();
        return;
      }
      try {
        if (device != null &&
            (pairingAuthority?.authorizeDevice(bearer) != device ||
                pairingAuthority?.adultExplicitAllowed(device) !=
                    _canViewAdult(request))) {
          stop();
          return;
        }
        final current = registry.libraries
            .where((e) => e.isUsable && _canAccessLibrary(request, e.id))
            .toSet();
        if (current.length != watched.length || !current.containsAll(watched)) {
          stop();
          return;
        }
        final hint = _changeHint(request);
        if (hint != last || heartbeat) {
          if (device != null) activity?.contact(device);
          output.add(utf8.encode('data: $hint\n\n'));
          last = hint;
        }
      } on Object {
        stop();
      }
    }

    output = StreamController<List<int>>(
      onListen: () {
        _listeners[key]?.call();
        _listeners[key] = stop;
        for (final entry in watched) {
          if (!entry.isUsable) {
            stop();
            return;
          }
          subscriptions.add(
            entry.library.personalChanges.listen(
              (_) {
                pending ??= Timer(const Duration(milliseconds: 350), () {
                  pending = null;
                  send();
                });
              },
              onDone: stop,
              onError: (Object _) => stop(),
            ),
          );
        }
        pulse = Timer.periodic(
          const Duration(seconds: 25),
          (_) => send(heartbeat: true),
        );
        send();
      },
      onCancel: stop,
    );
    return Response.ok(
      output.stream,
      headers: const {
        'content-type': 'text/event-stream',
        'cache-control': 'no-store, no-transform',
      },
      context: const {'shelf.io.buffer_output': false},
    );
  }

  String _changeHint(Request request) => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            for (final e in registry.libraries)
              if (e.isUsable && _canAccessLibrary(request, e.id))
                [
                  e._session,
                  _canViewAdult(request),
                  e.library.personalHead(protected: _canViewAdult(request)),
                ],
          ]),
        ),
      )
      .toString();

  Response _capabilities(Request request) {
    final device = request.context['fundus_device_id'] as String?;
    if (device != null) {
      activity?.report(device, request.headers['x-fundus-status']);
    }
    return _json({
      if (request.url.queryParameters['hint'] == '1')
        'change_hint': _changeHint(request),
      'server_id': serverId,
      'server_name': serverName,
      'api_version': 1,
      'library_format_version': LibraryManifest.currentFormatVersion,
      'min_reader_version': LibraryManifest.currentReaderVersion,
      'capabilities': [
        'live_changes',
        'network_diagnostics',
        'multiple_libraries',
        'work_browse',
        'cover',
        'chapters',
        'range_streaming',
        'comic_pages',
        'progress',
        'progress_history',
        'playlists',
        'playlist_revisions',
        'playback_session',
        'playback_session_revisions',
        'annotations',
        'portable_reader_profiles',
        'publication_manifests',
        'speech_model_transfer',
        if (remoteControl != null) 'remote_control',
      ],
    });
  }

  /// Only a paired device that was explicitly granted it may steer playback.
  bool _mayControl(Request request) {
    final device = request.context['fundus_device_id'] as String?;
    return remoteControl != null &&
        device != null &&
        (pairingAuthority?.remoteControlAllowed(device) ?? false);
  }

  Response _remoteState(Request request) {
    if (!_mayControl(request)) {
      return _json({'error': 'remote_control_not_allowed'}, statusCode: 403);
    }
    final state = remoteControl!.state();
    final entry = state.libraryId == null
        ? null
        : registry.lookup(state.libraryId!);
    final work = state.workId == null ? null : entry?.findWork(state.workId!);
    // Something is playing that this device may not see: it learns that
    // something plays, and nothing about what.
    final hidden =
        state.workId != null && (work == null || !_canViewWork(request, work));
    return _json({
      'idle': state.isIdle,
      'playing': state.playing,
      'position_seconds': state.position.inMilliseconds / 1000,
      if (state.duration case final duration?)
        'duration_seconds': duration.inMilliseconds / 1000,
      if (!hidden) ...{
        'library_id': state.libraryId,
        'work_id': state.workId,
        'title': state.title,
        'track_title': state.trackTitle,
      } else
        'private': true,
    }).change(headers: {'cache-control': 'no-store'});
  }

  Future<Response> _remoteCommand(Request request) async {
    if (!_mayControl(request)) {
      return _json({'error': 'remote_control_not_allowed'}, statusCode: 403);
    }
    final decoded = await _readJson(request);
    if (decoded == null) return _badRequest('invalid_remote_command');
    if (decoded['action'] == 'play_work') {
      final libraryId = decoded['library_id'];
      final workId = decoded['work_id'];
      if (libraryId is! String || workId is! String) {
        return _badRequest('invalid_remote_command');
      }
      final entry = registry.lookup(libraryId);
      final device = request.context['fundus_device_id'] as String?;
      final work = entry?.findWork(workId);
      if (entry == null ||
          work == null ||
          !_canViewWork(request, work) ||
          (device != null &&
              !(pairingAuthority?.libraryAllowed(device, libraryId) ?? true))) {
        return _notFound('work_not_found');
      }
      final started = await remoteControl!.playWork(libraryId, workId);
      return started
          ? _json({'ok': true})
          : _json({'error': 'remote_play_failed'}, statusCode: 409);
    }
    final action = FundusRemoteAction.parse(decoded['action']);
    if (action == null) return _badRequest('invalid_remote_command');
    final seconds = decoded['position_seconds'];
    if (action == FundusRemoteAction.seek &&
        (seconds is! num || !seconds.isFinite || seconds < 0)) {
      return _badRequest('invalid_remote_command');
    }
    await remoteControl!.command(
      action,
      position: seconds is num
          ? Duration(milliseconds: (seconds * 1000).round())
          : null,
    );
    return _json({'ok': true});
  }

  Future<Response> _speechModelManifest(Request request) async {
    final directory = speechModelDirectory?.call();
    if (directory == null || directory.isEmpty) {
      return _notFound('speech_model_unavailable');
    }
    try {
      final manifest = await _speechModel.manifest(directory);
      return _json(manifest.toJson());
    } on Object {
      return _json({
        'error': 'speech_model_invalid',
        'message':
            'Am Server ist kein vollständiges CPU-Sprachmodell mit Stimme hinterlegt.',
      }, statusCode: 409);
    }
  }

  Future<Response> _speechModelFile(
    Request request,
    String modelId,
    String index,
  ) async {
    final directory = speechModelDirectory?.call();
    if (directory == null || directory.isEmpty) {
      return _notFound('speech_model_unavailable');
    }
    try {
      final manifest = await _speechModel.manifest(directory);
      final at = int.tryParse(index);
      if (manifest.id != modelId ||
          at == null ||
          at < 0 ||
          at >= manifest.files.length) {
        return _notFound('speech_model_file_not_found');
      }
      return _serveFile(
        request,
        _speechModel.file(directory, manifest.files[at]),
        resourceId: 'speech-$modelId-$at',
      );
    } on Object {
      return _notFound('speech_model_file_not_found');
    }
  }

  Response _libraries(Request request) => _json({
    'libraries': [
      for (final entry in registry.libraries)
        if (_canAccessLibrary(request, entry.id))
          _libraryJson(entry, includeAdultExplicit: _canViewAdult(request)),
    ],
  });

  /// Everything a client needs to build its own index, in one answer.
  ///
  /// A device that mirrors this library would otherwise ask for each work
  /// separately just to learn its files — a thousand round trips for a
  /// thousand works, over a network that is the reason mirroring exists.
  ///
  /// With `?ids=` it answers only for those works, which is how a mirror that
  /// already has most of the catalogue asks for the rest.
  Future<Response> _catalogue(Request request, String libraryId) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    final wanted = _idsParameter(request);
    final includeProtected = _canViewAdult(request);
    for (var attempt = 0; attempt < 2; attempt++) {
      final visible = [
        for (final work in entry.works)
          if (_canViewWork(request, work))
            if (wanted == null || wanted.contains(work.id)) work,
      ];
      final revision = entry._revision;
      // Explicit id batches are already bounded by the mirror. Cursor pages
      // keep an initial catalogue response small without changing old clients.
      final pageSize = wanted == null ? 100 : visible.length;
      final cursor =
          int.tryParse(request.url.queryParameters['cursor'] ?? '') ?? 0;
      final start = cursor.clamp(0, visible.length).toInt();
      final page = visible.skip(start).take(pageSize);
      final rows = <Map<String, Object?>>[];
      final hashes = <String, String>{};
      for (final work in page) {
        final value = _catalogueEntry(entry, work, includeProtected);
        rows.add(value);
        hashes['${work.id}:$includeProtected'] = _hashOf(value);
        if (rows.length % 16 == 0) {
          await Future<void>.delayed(Duration.zero);
        }
      }
      if (entry.library.catalogueRevision == revision &&
          entry._revision == revision) {
        entry._catalogueHashes.addAll(hashes);
        final next = start + rows.length;
        return _json({
          'library_id': libraryId,
          'works': rows,
          'snapshot': '${entry._snapshot}:$includeProtected',
          if (next < visible.length) 'next_cursor': '$next',
        });
      }
      entry.invalidate();
    }
    return _json({
      'error': 'catalogue_changed',
    }, statusCode: HttpStatus.serviceUnavailable);
  }

  /// The catalogue as a list of „this work, in this state".
  ///
  /// Thirty-odd bytes per work instead of the record itself, which is what
  /// makes asking „what changed?" cheap enough to ask every time. The hash
  /// covers the whole record, so nothing can change without it changing —
  /// no timestamp to keep up to date, and nothing to get wrong when a field
  /// is added later.
  Future<Response> _catalogueIndex(Request request, String libraryId) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    final includeProtected = _canViewAdult(request);
    // A cold index used to hold the UI/server isolate through the entire
    // vault. Give player, pairing and health requests a turn between batches.
    // This does not interrupt a single slow SQLite/SMB operation; moving the
    // database itself to a worker is a separate architectural change.
    for (var attempt = 0; attempt < 2; attempt++) {
      final works = entry.works;
      final revision = entry._revision;
      final hashes = <String, String>{};
      final rows = <Map<String, String>>[];
      var processed = 0;
      for (final work in works) {
        if (!_canViewWork(request, work)) continue;
        final key = '${work.id}:$includeProtected';
        final hash =
            entry._catalogueHashes[key] ??
            _hashOf(_catalogueEntry(entry, work, includeProtected));
        hashes[key] = hash;
        rows.add({
          'id': work.id,
          'hash': hash,
          if (request.url.queryParameters['preview'] == '1' && !work.isHhh)
            'title': work.title,
        });
        if (++processed % 32 == 0) {
          await Future<void>.delayed(Duration.zero);
        }
      }
      // A scan or edit may have run during a yield. Never publish a mixed
      // revision or populate the cache with hashes from two catalogue states.
      if (entry.library.catalogueRevision == revision &&
          entry._revision == revision) {
        entry._catalogueHashes.addAll(hashes);
        return _json({'library_id': libraryId, 'works': rows});
      }
      entry.invalidate();
    }
    return _json({
      'error': 'catalogue_changed',
    }, statusCode: HttpStatus.serviceUnavailable);
  }

  Map<String, Object?> _catalogueEntry(
    SharedFundusLibrary entry,
    LibraryWorkSummary work,
    bool includeProtected,
  ) => {
    ..._workJson(
      work,
      visibleTags: includeProtected ? null : entry._publicTags,
    ),
    'properties': entry.library.exportWorkProperties(
      work.id,
      includeProtected: includeProtected,
    ),
    'files': [
      for (final track in entry._tracksForCurrentSnapshot(work.id))
        _trackJson(track),
    ],
  };

  /// Which works were asked for, or null for „all of them".
  static Set<String>? _idsParameter(Request request) {
    final raw = request.url.queryParameters['ids'];
    if (raw == null) return null;
    return raw
        .split(',')
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toSet();
  }

  /// Short on purpose: this is a change marker, not a signature. Sixteen hex
  /// characters is far past the point where two works collide by accident,
  /// and it is what the list is mostly made of.
  static String _hashOf(Map<String, Object?> value) => sha256
      .convert(utf8.encode(jsonEncode(value)))
      .toString()
      .substring(0, 16);

  Response _works(Request request, String libraryId) {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    return _json({
      'library_id': libraryId,
      'works': [
        for (final work in entry.works)
          if (_canViewWork(request, work))
            {
              ..._workJson(
                work,
                visibleTags: _canViewAdult(request) ? null : entry.publicTags,
              ),
              'cover_url': work.coverPath == null
                  ? null
                  : '/v1/libraries/$libraryId/works/${work.id}/cover',
            },
      ],
    });
  }

  Future<Response> _work(
    Request request,
    String libraryId,
    String workId,
  ) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    final work = entry.findWork(workId);
    if (work == null) return _notFound('work_not_found');
    if (!_canViewWork(request, work)) return _notFound('work_not_found');
    final chapters = work.kind == 'audiobook'
        ? await entry.library.playbackChapters(workId)
        : const <LibraryPlaybackChapter>[];
    return _json({
      ..._workJson(
        work,
        visibleTags: _canViewAdult(request) ? null : entry.publicTags,
      ),
      'files': [for (final track in entry.tracksFor(workId)) _trackJson(track)],
      'properties': entry.library.exportWorkProperties(
        workId,
        includeProtected: _canViewAdult(request),
      ),
      'chapters': [for (final chapter in chapters) _chapterJson(chapter)],
      'cover_url': work.coverPath == null
          ? null
          : '/v1/libraries/$libraryId/works/$workId/cover',
    });
  }

  Future<Response> _cover(
    Request request,
    String libraryId,
    String workId,
  ) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    final work = entry.findWork(workId);
    if (work == null) return _notFound('work_not_found');
    if (!_canViewWork(request, work)) return _notFound('cover_not_found');
    final path = work.coverPath;
    if (path == null) return _notFound('cover_not_found');
    return _serveFile(request, File(path), resourceId: 'cover-$workId');
  }

  Response _file(Request request, String libraryId, String fileId) {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    final located = entry.findTrack(fileId);
    if (located == null) return _notFound('file_not_found');
    if (!_canViewWork(request, located.work)) {
      return _notFound('file_not_found');
    }
    return _json({
      ..._trackJson(located.track),
      'work_id': located.work.id,
      'content_url': '/v1/libraries/$libraryId/files/$fileId/content',
    });
  }

  Future<Response> _content(
    Request request,
    String libraryId,
    String fileId,
  ) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    final located = entry.findTrack(fileId);
    if (located == null) {
      // A subtitle is served under the same rules as the video it belongs
      // to: whoever may not see the work does not learn the file exists.
      final subtitle = entry.findSubtitle(fileId);
      if (subtitle == null || !_canViewWork(request, subtitle.work)) {
        return _notFound('file_not_found');
      }
      return _serveFile(
        request,
        File(subtitle.subtitle.absolutePath),
        resourceId: fileId,
      );
    }
    if (!_canViewWork(request, located.work)) {
      return _notFound('file_not_found');
    }
    return _serveFile(
      request,
      File(located.track.absolutePath),
      resourceId: fileId,
    );
  }

  Future<Response> _publicationManifest(
    Request request,
    String libraryId,
    String fileId,
  ) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    final located = entry.findTrack(fileId);
    if (located == null || !_canViewWork(request, located.work)) {
      return _notFound('file_not_found');
    }
    try {
      final manifest = await entry.library.ensurePublicationManifest(fileId);
      if (manifest == null) return _notFound('publication_not_supported');
      return _json({
        'manifest': manifest.toJson(),
      }).change(headers: {'cache-control': 'no-store'});
    } on FileSystemException {
      return _json({'error': 'publication_unavailable'}, statusCode: 503);
    } on EpubPackageException {
      return _json({'error': 'invalid_publication'}, statusCode: 422);
    } on FormatException {
      return _json({'error': 'publication_limit'}, statusCode: 422);
    } on StateError {
      return _json({'error': 'publication_busy'}, statusCode: 503);
    }
  }

  Future<Response> _comicPages(
    Request request,
    String libraryId,
    String fileId,
  ) async {
    final located = _comicTrack(libraryId, fileId);
    if (located == null) return _notFound('file_not_found');
    if (!_canViewWork(request, located.work)) {
      return _notFound('file_not_found');
    }
    try {
      final manifest = await _comicManifest(File(located.track.absolutePath));
      return _json({
        'file_id': fileId,
        'page_count': manifest.pages.length,
        'pages': [
          for (var index = 0; index < manifest.pages.length; index++)
            {
              'index': index,
              'id': manifest.pages[index].id,
              'name': manifest.pages[index].name,
              'size': manifest.pages[index].size,
              'mime_type': manifest.pages[index].mimeType,
              if (manifest.pages[index].width != null)
                'width': manifest.pages[index].width,
              if (manifest.pages[index].height != null)
                'height': manifest.pages[index].height,
            },
        ],
      });
    } on ComicArchiveException catch (error) {
      return _badRequest(error.code);
    }
  }

  Future<Response> _comicPage(
    Request request,
    String libraryId,
    String fileId,
    String pageIndex,
  ) async {
    final located = _comicTrack(libraryId, fileId);
    if (located == null) return _notFound('file_not_found');
    if (!_canViewWork(request, located.work)) {
      return _notFound('file_not_found');
    }
    final index = int.tryParse(pageIndex);
    if (index == null || index < 0) return _badRequest('invalid_page_index');
    try {
      final file = File(located.track.absolutePath);
      final manifest = await _comicManifest(file);
      if (index >= manifest.pages.length) return _notFound('page_not_found');
      final page = manifest.pages[index];
      final stat = await file.stat();
      final etag =
          '"comic-$fileId-$index-${stat.size}-${stat.modified.millisecondsSinceEpoch}"';
      final headers = <String, String>{
        'content-type': page.mimeType,
        'cache-control': 'private, max-age=3600',
        'etag': etag,
      };
      if (request.headers['if-none-match'] == etag) {
        return Response.notModified(headers: headers);
      }
      final bytes = await _comicArchives.readPage(file.path, page);
      return Response.ok(bytes, headers: headers);
    } on ComicArchiveException catch (error) {
      return _badRequest(error.code);
    }
  }

  ({LibraryWorkSummary work, LibraryPlaybackTrack track})? _comicTrack(
    String libraryId,
    String fileId,
  ) {
    final entry = registry.lookup(libraryId);
    final located = entry?.findTrack(fileId);
    if (located == null ||
        !located.track.absolutePath.toLowerCase().endsWith('.cbz')) {
      return null;
    }
    return located;
  }

  Future<ComicArchiveManifest> _comicManifest(File file) async {
    if (!await file.exists()) {
      throw const ComicArchiveException('comic_file_missing');
    }
    final stat = await file.stat();
    final cached = _comicManifestCache[file.path];
    final modified = stat.modified.millisecondsSinceEpoch;
    if (cached != null &&
        cached.size == stat.size &&
        cached.modified == modified) {
      return cached.manifest;
    }
    final manifest = await _comicArchives.inspect(file.path);
    _comicManifestCache[file.path] = (
      size: stat.size,
      modified: modified,
      manifest: manifest,
    );
    return manifest;
  }

  Response _playlists(Request request, String libraryId) {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    return _json({
      'library_id': libraryId,
      'playlists': [
        for (final playlist in entry.library.listPlaylists())
          if (_canViewPlaylist(request, entry, playlist))
            _playlistJson(playlist),
      ],
    });
  }

  Response _playlist(Request request, String libraryId, String playlistId) {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    final playlist = entry.library.loadPlaylist(playlistId);
    if (playlist == null) return _notFound('playlist_not_found');
    if (!_canViewPlaylist(request, entry, playlist)) {
      return _notFound('playlist_not_found');
    }
    return _json(_playlistJson(playlist));
  }

  Future<Response> _createPlaylist(Request request, String libraryId) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (entry.library.isReadOnly) {
      return _json({'error': 'library_read_only'}, statusCode: 403);
    }
    final decoded = await _readJson(request);
    if (decoded == null) return _badRequest('invalid_json');
    final values = _playlistValues(entry, decoded);
    if (values == null) return _badRequest('invalid_playlist');
    if (!_canViewWorkIds(request, entry, values.workIds)) {
      return _badRequest('work_not_found');
    }
    // Eine Kennung darf mitgeschickt werden: eine Liste, die auf dem Handy
    // entstanden ist, soll hier dieselbe Liste sein und nicht eine zweite mit
    // gleichem Namen. Fehlt sie, vergibt die Bibliothek eine.
    final given = decoded['id'];
    if (given is String &&
        given.trim().isNotEmpty &&
        entry.library.loadPlaylist(given.trim()) != null) {
      return _json({
        'error': 'playlist_exists',
      }, statusCode: HttpStatus.conflict);
    }
    final playlist = entry.library.savePlaylist(
      playlistId: given is String && given.trim().isNotEmpty
          ? given.trim()
          : null,
      name: values.name,
      mediaType: values.mediaType,
      entries: values.entries,
    );
    return _json(_playlistJson(playlist), statusCode: HttpStatus.created);
  }

  Future<Response> _savePlaylist(
    Request request,
    String libraryId,
    String playlistId,
  ) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (entry.library.isReadOnly) {
      return _json({'error': 'library_read_only'}, statusCode: 403);
    }
    final current = entry.library.loadPlaylist(playlistId);
    if (current == null) return _notFound('playlist_not_found');
    if (!_canViewPlaylist(request, entry, current)) {
      return _notFound('playlist_not_found');
    }
    final decoded = await _readJson(request);
    if (decoded == null) return _badRequest('invalid_json');
    final expectedRevision = decoded['expected_revision'];
    if (expectedRevision is! int || expectedRevision < 1) {
      return _badRequest('invalid_playlist_revision');
    }
    if (expectedRevision != current.revision) {
      final visibleCurrent = _canViewPlaylist(request, entry, current)
          ? current
          : null;
      return _json({
        'error': 'playlist_conflict',
        'playlist': visibleCurrent == null
            ? null
            : _playlistJson(visibleCurrent),
      }, statusCode: HttpStatus.conflict);
    }
    final values = _playlistValues(entry, decoded);
    if (values == null) return _badRequest('invalid_playlist');
    if (!_canViewWorkIds(request, entry, values.workIds)) {
      return _badRequest('work_not_found');
    }
    final playlist = entry.library.savePlaylist(
      playlistId: playlistId,
      name: values.name,
      mediaType: values.mediaType,
      entries: values.entries,
    );
    return _json(_playlistJson(playlist));
  }

  Response _deletePlaylist(
    Request request,
    String libraryId,
    String playlistId,
  ) {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (entry.library.isReadOnly) {
      return _json({'error': 'library_read_only'}, statusCode: 403);
    }
    final current = entry.library.loadPlaylist(playlistId);
    if (current == null) return _notFound('playlist_not_found');
    if (!_canViewPlaylist(request, entry, current)) {
      return _notFound('playlist_not_found');
    }
    final expectedRevision = int.tryParse(
      request.url.queryParameters['expected_revision'] ?? '',
    );
    if (expectedRevision == null || expectedRevision < 1) {
      return _badRequest('invalid_playlist_revision');
    }
    if (expectedRevision != current.revision) {
      final visibleCurrent = _canViewPlaylist(request, entry, current)
          ? current
          : null;
      return _json({
        'error': 'playlist_conflict',
        'playlist': visibleCurrent == null
            ? null
            : _playlistJson(visibleCurrent),
      }, statusCode: HttpStatus.conflict);
    }
    entry.library.deletePlaylist(playlistId);
    return Response(HttpStatus.noContent);
  }

  Response _playbackSession(Request request, String libraryId) {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    final session = entry.library.latestPlaybackSession();
    final visibleSession =
        session != null && _canViewPlaybackSession(request, entry, session)
        ? session
        : null;
    return _json({
      'library_id': libraryId,
      'session': visibleSession == null
          ? null
          : _playbackSessionJson(visibleSession),
    });
  }

  Future<Response> _savePlaybackSession(
    Request request,
    String libraryId,
  ) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (entry.library.isReadOnly) {
      return _json({'error': 'library_read_only'}, statusCode: 403);
    }
    final decoded = await _readJson(request);
    if (decoded == null) return _badRequest('invalid_json');
    final expectedRevision = decoded['expected_revision'];
    if (expectedRevision is! int || expectedRevision < 0) {
      return _badRequest('invalid_session_revision');
    }
    final current = entry.library.latestPlaybackSession();
    if (expectedRevision != (current?.revision ?? 0)) {
      final visibleCurrent =
          current != null && _canViewPlaybackSession(request, entry, current)
          ? current
          : null;
      return _json({
        'error': 'playback_session_conflict',
        'session': visibleCurrent == null
            ? null
            : _playbackSessionJson(visibleCurrent),
      }, statusCode: HttpStatus.conflict);
    }
    final session = _playbackSessionFromJson(entry, libraryId, decoded);
    if (session == null) return _badRequest('invalid_playback_session');
    if (!_canViewPlaybackSession(request, entry, session)) {
      return _badRequest('work_not_found');
    }
    final saved = entry.library.savePlaybackSession(
      session,
      deviceId: decoded['device_id'] is String
          ? decoded['device_id'] as String
          : 'remote-peer',
      expectedRevision: expectedRevision,
    );
    return _json(_playbackSessionJson(saved));
  }

  static PlaybackSession? _playbackSessionFromJson(
    SharedFundusLibrary entry,
    String libraryId,
    Map<String, dynamic> decoded,
  ) {
    final itemsValue = decoded['items'];
    final currentIndex = decoded['current_index'];
    final positionValue = decoded['current_position'];
    final shuffleValue = decoded['shuffle_order'];
    final repeatValue = decoded['repeat_mode'];
    final playlistId = decoded['playlist_id'];
    final playlistRevision = decoded['playlist_revision'];
    if (itemsValue is! List ||
        itemsValue.isEmpty ||
        currentIndex is! int ||
        positionValue is! Map ||
        shuffleValue is! List ||
        shuffleValue.any((value) => value is! int) ||
        repeatValue is! String ||
        (playlistId != null && playlistId is! String) ||
        (playlistRevision != null && playlistRevision is! int)) {
      return null;
    }
    final items = <PlaybackSessionItem>[];
    for (var index = 0; index < itemsValue.length; index++) {
      final value = itemsValue[index];
      if (value is! Map ||
          value['work_id'] is! String ||
          value['file_ids'] is! List ||
          (value['file_ids'] as List).any((fileId) => fileId is! String)) {
        return null;
      }
      final workId = value['work_id'] as String;
      final work = entry.findWork(workId);
      if (work == null) return null;
      final validFileIds = entry
          .tracksFor(workId)
          .map((track) => track.fileId)
          .toSet();
      final fileIds = (value['file_ids'] as List).cast<String>();
      if (fileIds.any((fileId) => !validFileIds.contains(fileId))) return null;
      items.add(
        PlaybackSessionItem(workId: workId, fileIds: fileIds, position: index),
      );
    }
    if (items.map((item) => item.workId).toSet().length != items.length) {
      return null;
    }
    try {
      final session = PlaybackSession(
        id: 'current-$libraryId',
        playlistId: playlistId as String?,
        playlistRevision: playlistRevision as int?,
        items: items,
        currentIndex: currentIndex,
        currentPosition: MediaPosition.fromJson(
          positionValue.cast<String, Object?>(),
        ),
        repeatMode: RepeatMode.values.firstWhere(
          (mode) => mode.name == repeatValue,
        ),
        shuffleOrder: shuffleValue.cast<int>(),
      );
      session.validate();
      return session;
    } catch (_) {
      return null;
    }
  }

  static Future<Map<String, dynamic>?> _readJson(Request request) async {
    try {
      final bytes = <int>[];
      await for (final chunk in request.read()) {
        if (bytes.length + chunk.length > _maxJsonRequestBytes) {
          return null;
        }
        bytes.addAll(chunk);
      }
      final decoded = jsonDecode(utf8.decode(bytes));
      return decoded is Map<String, dynamic> ? decoded : null;
    } on FormatException {
      return null;
    }
  }

  /// Reads what a peer sent for a list.
  ///
  /// Two shapes are accepted: `work_ids`, which is what a peer that only
  /// knows whole works sends, and `items`, which may name a single file
  /// inside a work — an album is one work with a dozen tracks, and a
  /// playlist of albums is not a playlist. `items` wins where both are
  /// there, because it is the more exact statement of the same list.
  static ({
    String name,
    String? mediaType,
    List<String> workIds,
    List<PlaylistEntry> entries,
  })?
  _playlistValues(SharedFundusLibrary entry, Map<String, dynamic> decoded) {
    final name = decoded['name'];
    final mediaType = decoded['media_type'];
    final workIds = decoded['work_ids'];
    final items = decoded['items'];
    if (name is! String ||
        name.trim().isEmpty ||
        name.trim().length > 200 ||
        (mediaType != null && mediaType is! String)) {
      return null;
    }
    final List<PlaylistEntry> entries;
    if (items is List) {
      final parsed = <PlaylistEntry>[];
      for (final item in items) {
        if (item is! Map) return null;
        final workId = item['work_id'];
        final fileId = item['file_id'];
        if (workId is! String || (fileId != null && fileId is! String)) {
          return null;
        }
        parsed.add(PlaylistEntry(workId, fileId: fileId as String?));
      }
      entries = parsed;
    } else if (workIds is List && workIds.every((value) => value is String)) {
      entries = [for (final id in workIds.cast<String>()) PlaylistEntry(id)];
    } else {
      return null;
    }
    // Dieselbe Zeile zweimal ist ein Versehen; derselbe Titel einmal als
    // Werk und einmal als Datei ist keins.
    if (entries.toSet().length != entries.length ||
        entries.any((item) => entry.findWork(item.workId) == null)) {
      return null;
    }
    if (entries.any(
      (item) =>
          item.fileId != null &&
          !entry
              .tracksFor(item.workId)
              .any((track) => track.fileId == item.fileId),
    )) {
      return null;
    }
    final normalizedMediaType =
        mediaType is String && mediaType.trim().isNotEmpty
        ? mediaType.trim()
        : null;
    if (normalizedMediaType != null &&
        entries.any(
          (item) => entry.findWork(item.workId)?.kind != normalizedMediaType,
        )) {
      return null;
    }
    return (
      name: name.trim(),
      mediaType: normalizedMediaType,
      workIds: [for (final entry in entries) entry.workId],
      entries: entries,
    );
  }

  /// Welche Werke hier überhaupt etwas haben, das sich abgleichen ließe.
  ///
  /// Ein Werk ohne Stand, ohne Notiz, ohne Lesezeichen und ohne Schlagwort
  /// hat nichts zu vergleichen. Es trotzdem einzeln zu erfragen sind bei
  /// zehntausend Werken zehntausend Anfragen, deren Antwort feststeht — daran
  /// ist der erste Abgleich nach dem Koppeln erstickt.
  Future<Response> _syncIndex(Request request, String libraryId) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (request.url.queryParameters['detail'] == '1') {
      final all = await entry.library.syncSignatures();
      final visible = {
        for (final w in entry.works)
          if (_canViewWork(request, w)) w.id,
      };
      final known = request.url.queryParameters['known'];
      if (known != null &&
          known ==
              syncIndexDigest({
                for (final e in all.entries)
                  if (visible.contains(e.key)) e.key: e.value,
              })) {
        return _json({
          'library_id': libraryId,
          'unchanged': known,
          'batch': true,
        });
      }
      return _json({
        'library_id': libraryId,
        'batch': true,
        'works': [
          for (final id in all.keys)
            if (visible.contains(id)) id,
        ],
        'signatures': {
          for (final item in all.entries)
            if (visible.contains(item.key))
              item.key: [item.value.position, item.value.marks],
        },
      });
    }
    return _json({
      'library_id': libraryId,
      'works': [
        for (final workId in entry.library.worksWorthSyncing())
          if (_canViewWorkId(request, entry, workId)) workId,
      ],
    });
  }

  /// Welche Werke seit einem Zeitpunkt einen neuen Stand haben.
  ///
  /// Eine Frage statt zehntausend: das andere Gerät holt sich hier die Liste
  /// der Werke, die sich bewegt haben, und gleicht nur die ab. Ohne das
  /// dauerte „aktualisieren" auf einer großen Bibliothek anderthalb Minuten,
  /// und niemand drückt einen Knopf, der anderthalb Minuten dauert.
  Response _progressChanges(Request request, String libraryId) {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    final cursor = request.url.queryParameters['after_revision'];
    if (cursor != null) {
      final after = int.tryParse(cursor);
      if (after == null || after < 0) return _badRequest('invalid_cursor');
      final inline = request.url.queryParameters['inline'] == '1';
      final epoch = '${entry._session}:${_canViewAdult(request)}';
      final start = inline && request.url.queryParameters['epoch'] != epoch
          ? 0
          : after;
      final rawMarks = request.url.queryParameters['after_marks'];
      final markCursor = int.tryParse(rawMarks ?? '0');
      if (markCursor == null || markCursor < 0) {
        return _badRequest('invalid_marks_cursor');
      }
      var marks = request.url.queryParameters['epoch'] == epoch
          ? markCursor
          : 0;
      final edits = rawMarks == null
          ? <({int cursor, String workId})>[]
          : entry.library.annotationPage(
              marks,
              includeProtected: _canViewAdult(request),
            );
      final changedMarks = <String>[];
      final inlineMarks = <String, Object?>{};
      int payload = 0;
      for (final row in edits.take(25)) {
        if (_canViewWorkId(request, entry, row.workId)) {
          changedMarks.add(row.workId);
          if (inline && payload < 256 * 1024) {
            final values = _annotationsJson(
              request,
              entry,
              entry.library.loadAnnotations(row.workId),
            );
            payload += utf8.encode(jsonEncode(values)).length;
            if (payload <= 256 * 1024) inlineMarks[row.workId] = values;
          }
        }
        marks = row.cursor;
      }
      final rows = entry.library.progressPage(
        start,
        limit: 26,
        includeProtected: _canViewAdult(request),
      );
      final changes = <Map<String, Object?>>[];
      int bytes = 0, next = start;
      for (final row in rows.take(25)) {
        if (_canViewWorkId(request, entry, row.workId)) {
          final current = inline
              ? entry.library.loadProgress(row.workId)
              : null;
          final value = <String, Object?>{
            'work_id': row.workId,
            'updated_at': row.updatedAt.toUtc().toIso8601String(),
            'cursor': row.cursor,
            if (current != null) 'progress': _progressJson(current),
          };
          bytes += utf8.encode(jsonEncode(value)).length;
          if (bytes > 512 * 1024) {
            if (changes.isNotEmpty) break;
            // Keep the cursor moving. The client can fetch this one separately.
            value.remove('progress');
          }
          changes.add(value);
        }
        next = row.cursor;
      }
      return _json({
        'library_id': libraryId,
        'epoch': epoch,
        'next_revision': next,
        'changed': changes,
        if (rawMarks != null) 'next_marks': marks,
        if (rawMarks != null) 'changed_marks': changedMarks,
        if (inlineMarks.isNotEmpty) 'annotations': inlineMarks,
        'more':
            (rows.isNotEmpty && rows.last.cursor != next) || edits.length > 25,
      });
    }
    final raw = request.url.queryParameters['since'];
    DateTime? since;
    if (raw != null && raw.trim().isNotEmpty) {
      since = DateTime.tryParse(raw);
      if (since == null) {
        final number = int.tryParse(raw);
        if (number == null || number.abs() > 8640000000000000) {
          return _badRequest('invalid_since');
        }
        since = DateTime.fromMillisecondsSinceEpoch(number, isUtc: true);
      }
    }
    final changed = entry.library.progressChangedSince(since);
    return _json({
      'library_id': libraryId,
      'changed': [
        for (final row in changed)
          if (_canViewWorkId(request, entry, row.workId))
            {
              'work_id': row.workId,
              'updated_at': row.updatedAt.toUtc().toIso8601String(),
            },
      ],
    });
  }

  Response _progress(Request request, String libraryId, String workId) {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (!_canViewWorkId(request, entry, workId)) {
      return _notFound('work_not_found');
    }
    final progress = entry.library.loadProgress(workId);
    return _json({
      'library_id': libraryId,
      'work_id': workId,
      'progress': progress == null ? null : _progressJson(progress),
    });
  }

  Response _annotations(Request request, String libraryId, String workId) {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (!_canViewWorkId(request, entry, workId)) {
      return _notFound('work_not_found');
    }
    return _json(
      _annotationsJson(request, entry, entry.library.loadAnnotations(workId)),
    );
  }

  Future<Response> _saveNote(
    Request request,
    String libraryId,
    String workId,
  ) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (entry.library.isReadOnly) {
      return _json({'error': 'library_read_only'}, statusCode: 403);
    }
    if (!_canViewWorkId(request, entry, workId)) {
      return _notFound('work_not_found');
    }
    final decoded = await _readJson(request);
    final markdown = decoded?['markdown'];
    if (markdown is! String || markdown.trim().isEmpty) {
      return _badRequest('invalid_note');
    }
    final noteId = decoded?['id'];
    final created = _annotationDate(decoded?['created_at']);
    if (noteId != null &&
        (noteId is! String || !FundusId.isSafe(noteId) || created == null)) {
      return _badRequest('invalid_note_identity');
    }
    final annotations = await entry.library.saveWorkNote(
      workId,
      markdown,
      id: noteId as String?,
      createdAt: created,
    );
    return _json(_annotationsJson(request, entry, annotations));
  }

  Future<Response> _saveTags(
    Request request,
    String libraryId,
    String workId,
  ) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (entry.library.isReadOnly) {
      return _json({'error': 'library_read_only'}, statusCode: 403);
    }
    if (!_canViewWorkId(request, entry, workId)) {
      return _notFound('work_not_found');
    }
    final decoded = await _readJson(request);
    final tags = decoded?['tags'];
    if (tags is! List || tags.any((value) => value is! String)) {
      return _badRequest('invalid_tags');
    }
    final annotations = await entry.library.replaceWorkTags(
      workId,
      {
        ...tags.cast<String>().where(
          (tag) => _canViewAdult(request) || !entry.library.isTagProtected(tag),
        ),
        if (!_canViewAdult(request))
          ...entry.library
              .loadAnnotations(workId)
              .tags
              .where((tag) => !entry.publicTags.contains(tag)),
      }.toList(),
    );
    return _json(_annotationsJson(request, entry, annotations));
  }

  DateTime? _annotationDate(Object? value) {
    if (value is! String) return null;
    final date = DateTime.tryParse(value)?.toUtc();
    if (date == null ||
        date.isAfter(DateTime.now().toUtc().add(const Duration(minutes: 1)))) {
      return null;
    }
    return date;
  }

  Future<Response> _saveRating(
    Request request,
    String libraryId,
    String workId,
  ) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (entry.library.isReadOnly) {
      return _json({'error': 'library_read_only'}, statusCode: 403);
    }
    if (!_canViewWorkId(request, entry, workId)) {
      return _notFound('work_not_found');
    }
    final decoded = await _readJson(request);
    final value = decoded?['value'];
    if (value is! num || (value != -1 && value != 1)) {
      return _badRequest('invalid_rating');
    }
    final fileId = decoded?['file_id'];
    if (fileId is String &&
        !entry.tracksFor(workId).any((track) => track.fileId == fileId)) {
      return _badRequest('file_not_in_work');
    }
    final annotations = await entry.library.setRating(
      workId: workId,
      fileId: fileId is String ? fileId : null,
      value: value.toInt(),
      updatedAt: _annotationDate(decoded?['updated_at']),
    );
    return _json(_annotationsJson(request, entry, annotations));
  }

  Future<Response> _deleteRating(
    Request request,
    String libraryId,
    String workId,
  ) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (entry.library.isReadOnly) {
      return _json({'error': 'library_read_only'}, statusCode: 403);
    }
    if (!_canViewWorkId(request, entry, workId)) {
      return _notFound('work_not_found');
    }
    final fileId = request.url.queryParameters['file_id'];
    if (fileId != null &&
        !entry.tracksFor(workId).any((track) => track.fileId == fileId)) {
      return _badRequest('file_not_in_work');
    }
    final annotations = await entry.library.deleteRating(
      updatedAt: _annotationDate(request.url.queryParameters['updated_at']),
      workId: workId,
      fileId: fileId is String ? fileId : null,
    );
    return _json(_annotationsJson(request, entry, annotations));
  }

  Future<Response> _removeMark(
    Request request,
    String libraryId,
    String workId,
  ) async {
    final entry = registry.lookup(libraryId);
    if (entry == null || !_canViewWorkId(request, entry, workId)) {
      return _notFound('work_not_found');
    }
    if (entry.library.isReadOnly) {
      return _json({'error': 'library_read_only'}, statusCode: 403);
    }
    final data = await _readJson(request);
    final id = data?['id'], version = data?['version'];
    if (id is! String || version is! String) return _badRequest('invalid_mark');
    if (!await entry.library.applyMarkDeletion(workId, id, version)) {
      return _json({'error': 'mark_changed'}, statusCode: 409);
    }
    return _json({'removed': id, 'version': version});
  }

  Future<Response> _saveBookmark(
    Request request,
    String libraryId,
    String workId,
  ) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (entry.library.isReadOnly) {
      return _json({'error': 'library_read_only'}, statusCode: 403);
    }
    if (!_canViewWorkId(request, entry, workId)) {
      return _notFound('work_not_found');
    }
    final decoded = await _readJson(request);
    final fileId = decoded?['file_id'];
    final encodedPosition = decoded?['position'];
    if (fileId is! String || encodedPosition is! Map) {
      return _badRequest('invalid_bookmark');
    }
    if (!entry.tracksFor(workId).any((track) => track.fileId == fileId)) {
      return _badRequest('file_not_in_work');
    }
    final MediaPosition position;
    try {
      position = MediaPosition.fromJson(
        Map<String, Object?>.from(encodedPosition),
      );
    } on Object {
      return _badRequest('invalid_bookmark');
    }
    final id = decoded?['mark_id'];
    if (id != null && (id is! String || !entry.library.canInsertMark(id))) {
      return _json({'error': 'mark_changed'}, statusCode: 409);
    }
    final annotations = await entry.library.addMediaBookmark(
      id: id as String?,
      createdAt: _annotationDate(decoded?['created_at']),
      workId: workId,
      fileId: fileId,
      position: position,
      label: decoded?['label'] is String ? decoded!['label'] as String : null,
      note: decoded?['note'] is String ? decoded!['note'] as String : null,
    );
    return _json(_annotationsJson(request, entry, annotations));
  }

  Future<Response> _saveHighlight(
    Request request,
    String libraryId,
    String workId,
  ) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (entry.library.isReadOnly) {
      return _json({'error': 'library_read_only'}, statusCode: 403);
    }
    if (!_canViewWorkId(request, entry, workId)) {
      return _notFound('work_not_found');
    }
    final decoded = await _readJson(request);
    final fileId = decoded?['file_id'];
    final encodedPosition = decoded?['position'];
    final quote = decoded?['quote'];
    if (fileId is! String || encodedPosition is! Map || quote is! String) {
      return _badRequest('invalid_highlight');
    }
    if (!entry.tracksFor(workId).any((track) => track.fileId == fileId)) {
      return _badRequest('file_not_in_work');
    }
    final MediaPosition position;
    try {
      position = MediaPosition.fromJson(
        Map<String, Object?>.from(encodedPosition),
      );
    } on Object {
      return _badRequest('invalid_highlight');
    }
    final id = decoded?['mark_id'];
    if (id != null && (id is! String || !entry.library.canInsertMark(id))) {
      return _json({'error': 'mark_changed'}, statusCode: 409);
    }
    final annotations = await entry.library.addTextHighlight(
      id: id as String?,
      createdAt: _annotationDate(decoded?['created_at']),
      workId: workId,
      fileId: fileId,
      position: position,
      quote: quote,
      color: decoded?['color'] is String
          ? decoded!['color'] as String
          : '#FFF176',
      note: decoded?['note'] is String ? decoded!['note'] as String : null,
    );
    return _json(_annotationsJson(request, entry, annotations));
  }

  Future<Response> _deleteBookmark(
    Request request,
    String libraryId,
    String workId,
    String annotationId,
  ) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (entry.library.isReadOnly) {
      return _json({'error': 'library_read_only'}, statusCode: 403);
    }
    if (!_canViewWorkId(request, entry, workId)) {
      return _notFound('work_not_found');
    }
    return _json(
      _annotationsJson(
        request,
        entry,
        await entry.library.deleteBookmark(workId, annotationId),
      ),
    );
  }

  Future<Response> _deleteHighlight(
    Request request,
    String libraryId,
    String workId,
    String annotationId,
  ) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (entry.library.isReadOnly) {
      return _json({'error': 'library_read_only'}, statusCode: 403);
    }
    if (!_canViewWorkId(request, entry, workId)) {
      return _notFound('work_not_found');
    }
    return _json(
      _annotationsJson(
        request,
        entry,
        await entry.library.deleteHighlight(workId, annotationId),
      ),
    );
  }

  Map<String, Object?> _annotationsJson(
    Request request,
    SharedFundusLibrary entry,
    WorkAnnotations annotations,
  ) => {
    'deleted_marks': annotations.deletedMarks,
    'tags': [
      for (final tag in annotations.tags)
        if (_canViewAdult(request) || entry.publicTags.contains(tag)) tag,
    ],
    'notes': [
      for (final note in annotations.notes)
        {
          'id': note.id,
          'markdown': note.markdown,
          'created_at': note.createdAt.toUtc().toIso8601String(),
        },
    ],
    'bookmarks': [
      for (final bookmark in annotations.bookmarks)
        {
          'id': bookmark.id,
          'file_id': bookmark.fileId,
          'position': bookmark.mediaPosition.toJson(),
          'label': bookmark.label,
          'note': bookmark.note,
          'created_at': bookmark.createdAt.toUtc().toIso8601String(),
        },
    ],
    'highlights': [
      for (final highlight in annotations.highlights)
        {
          'id': highlight.id,
          'file_id': highlight.fileId,
          'position': highlight.mediaPosition.toJson(),
          'quote': highlight.quote,
          'color': highlight.color,
          'note': highlight.note,
          'created_at': highlight.createdAt.toUtc().toIso8601String(),
        },
    ],
    'note_ids': true,
    'rating_deletions': [
      for (final deletion in annotations.deletedRatings.entries)
        {
          'file_id': deletion.key.isEmpty ? null : deletion.key,
          'updated_at': deletion.value.toUtc().toIso8601String(),
        },
    ],
    'ratings': [
      for (final rating in annotations.ratings)
        {
          'id': rating.id,
          'file_id': rating.fileId,
          'value': rating.value,
          'user_id': rating.userId,
          'updated_at': rating.updatedAt.toUtc().toIso8601String(),
        },
    ],
  };

  Future<Response> _readerProfile(
    Request request,
    String libraryId,
    String workId,
    String deviceKey,
    String readerKind,
  ) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (!_canViewWorkId(request, entry, workId)) {
      return _notFound('work_not_found');
    }
    final profile = await entry.library.loadPortableReaderProfile(
      workId: workId,
      deviceKey: deviceKey,
      readerKind: readerKind,
    );
    return _json({'profile': profile});
  }

  Future<Response> _saveReaderProfile(
    Request request,
    String libraryId,
    String workId,
    String deviceKey,
    String readerKind,
  ) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (entry.library.isReadOnly) {
      return _json({'error': 'library_read_only'}, statusCode: 403);
    }
    if (!_canViewWorkId(request, entry, workId)) {
      return _notFound('work_not_found');
    }
    final decoded = await _readJson(request);
    final profile = decoded?['profile'];
    if (profile is! Map<String, dynamic>) {
      return _badRequest('invalid_reader_profile');
    }
    if (deviceKey.length > 128 ||
        !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(deviceKey) ||
        !{
          'comic',
          'manga',
          'pdf',
          'epub',
          'publication',
          'reflow',
          'text',
        }.contains(readerKind) ||
        utf8.encode(jsonEncode(profile)).length > 8192) {
      return _badRequest('invalid_reader_profile');
    }
    final caller = request.context['fundus_device_id'];
    if (caller is String && caller != deviceKey) {
      return _json({'error': 'device_mismatch'}, statusCode: 403);
    }
    await entry.library.savePortableReaderProfile(
      workId: workId,
      deviceKey: deviceKey,
      readerKind: readerKind,
      profile: Map<String, Object?>.from(profile),
    );
    return _json({'profile': profile});
  }

  Future<Response> _progressBatch(Request request, String libraryId) async {
    final body = await _readJson(request);
    final items = body?['items'];
    if (items is! List || items.isEmpty || items.length > 25) {
      return _badRequest('invalid_batch');
    }
    final results = <String, Object?>{};
    final ids = <String>{};
    for (final item in items) {
      if (item is! Map<String, dynamic> ||
          item['work_id'] is! String ||
          item['expected_revision'] is! int ||
          (item['expected_revision'] as int) < 0 ||
          !ids.add(item['work_id'] as String)) {
        return _badRequest('invalid_batch_item');
      }
    }
    for (final item in items.cast<Map<String, dynamic>>()) {
      final id = item['work_id'] as String;
      final response = await _writeProgress(request, libraryId, id, item);
      results[id] = {
        'status': response.statusCode,
        'result': jsonDecode(await response.readAsString()),
      };
    }
    return _json({'results': results});
  }

  Future<Response> _saveProgress(
    Request request,
    String libraryId,
    String workId,
  ) async =>
      _writeProgress(request, libraryId, workId, await _readJson(request));

  Future<Response> _writeProgress(
    Request request,
    String libraryId,
    String workId,
    Map<String, dynamic>? decoded,
  ) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (!_canViewWorkId(request, entry, workId)) {
      return _notFound('work_not_found');
    }
    if (entry.library.isReadOnly) {
      return _json({'error': 'library_read_only'}, statusCode: 403);
    }
    if (decoded == null) {
      return _badRequest('invalid_progress');
    }
    final expected = decoded['expected_revision'];
    if (expected != null && (expected is! int || expected < 0)) {
      return _badRequest('invalid_revision');
    }
    final fileId = decoded['file_id'];
    final seconds = decoded['position_seconds'];
    final encodedPosition = decoded['position'];
    final operationId = decoded['operation_id'];
    if (fileId is! String ||
        (encodedPosition is! Map &&
            (seconds is! num || !seconds.isFinite || seconds < 0)) ||
        operationId is! String ||
        operationId.trim().isEmpty) {
      return _badRequest('invalid_progress');
    }
    final validTrack = entry
        .tracksFor(workId)
        .any((track) => track.fileId == fileId);
    if (!validTrack) return _badRequest('file_not_in_work');
    // A paired token already identifies the caller. Do not let a client
    // overwrite another device's row (or its displayed name) by sending a
    // made-up id; the server-side pairing record is authoritative.
    final authenticatedDevice = request.context['fundus_device_id'] as String?;
    final deviceId =
        authenticatedDevice ??
        (decoded['device_id'] is String
            ? decoded['device_id'] as String
            : 'remote-peer');
    final deviceName = authenticatedDevice == null
        ? (decoded['device_name'] is String
              ? decoded['device_name'] as String
              : _deviceName(deviceId))
        : _deviceName(authenticatedDevice);
    final checkpoint = decoded['checkpoint'] == true;
    // Wann der Stand entstanden ist. Eine Zahl, die vor dem Jahr 2000 oder in
    // der Zukunft liegt, ist eine falsch gestellte Uhr und wird verworfen —
    // der Katalog stempelt dann selbst.
    final claimed = decoded['updated_at'];
    final DateTime? updatedAt;
    if (claimed is int &&
        claimed > 946684800000 &&
        claimed <= DateTime.now().millisecondsSinceEpoch + 60000) {
      updatedAt = DateTime.fromMillisecondsSinceEpoch(claimed, isUtc: true);
    } else {
      updatedAt = null;
    }
    final LibraryPlaybackProgress progress;
    try {
      if (encodedPosition is Map) {
        final MediaPosition mediaPosition;
        try {
          mediaPosition = MediaPosition.fromJson(
            Map<String, Object?>.from(encodedPosition),
          );
        } on Object {
          return _badRequest('invalid_progress_position');
        }
        final numeric = mediaPosition.numericValue;
        final total = mediaPosition.total;
        if ((numeric != null && (!numeric.isFinite || numeric < 0)) ||
            (total != null &&
                (!total.isFinite ||
                    total < 0 ||
                    (numeric != null && total < numeric)))) {
          return _badRequest('invalid_progress_position');
        }
        progress = entry.library.saveMediaProgress(
          workId: workId,
          fileId: fileId,
          position: mediaPosition,
          finished: decoded['finished'] == true,
          deviceId: deviceId,
          deviceName: deviceName,
          operationId: operationId,
          expectedRevision: expected as int?,
          updatedAt: updatedAt,
          checkpoint: checkpoint,
        );
      } else {
        final total = decoded['duration_seconds'];
        if (total != null &&
            (total is! num || !total.isFinite || total < seconds)) {
          return _badRequest('invalid_duration');
        }
        progress = entry.library.saveProgress(
          workId: workId,
          fileId: fileId,
          position: Duration(milliseconds: ((seconds as num) * 1000).round()),
          duration: total is num
              ? Duration(milliseconds: (total * 1000).round())
              : null,
          finished: decoded['finished'] == true,
          deviceId: deviceId,
          deviceName: deviceName,
          operationId: operationId,
          expectedRevision: expected as int?,
          checkpoint: checkpoint,
        );
      }
    } on ProgressChanged {
      return _json({'error': 'progress_changed'}, statusCode: 409);
    }
    final confirmCheckpoint = decoded['confirm_checkpoint'] == true;
    if (confirmCheckpoint) {
      if (!checkpoint ||
          !progress.checkpoint ||
          progress.deviceId != deviceId) {
        return _json({'error': 'checkpoint_not_confirmable'}, statusCode: 409);
      }
      try {
        await entry.library.persistProgressCheckpoint(progress);
      } on Object {
        return _json({'error': 'checkpoint_not_persisted'}, statusCode: 503);
      }
    }
    return _json({
      ..._progressJson(progress),
      if (confirmCheckpoint) 'checkpoint_persisted': true,
    });
  }

  Response _progressRevisions(
    Request request,
    String libraryId,
    String workId,
  ) {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (!_canViewWorkId(request, entry, workId)) {
      return _notFound('work_not_found');
    }
    return _json({
      'work_id': workId,
      'revisions': [
        // The history is pruned as it is written; the limit only caps what
        // one answer can cost on a library that has not been opened since.
        for (final revision in entry.library.listProgressRevisions(
          workId,
          limit: 200,
        ))
          _progressRevisionJson(revision),
      ],
    });
  }

  Future<Response> _restoreProgressRevision(
    Request request,
    String libraryId,
    String workId,
    String revision,
  ) async {
    final entry = registry.lookup(libraryId);
    if (entry == null) return _notFound('library_not_found');
    if (entry.library.isReadOnly) {
      return _json({'error': 'library_read_only'}, statusCode: 403);
    }
    if (!_canViewWorkId(request, entry, workId)) {
      return _notFound('work_not_found');
    }
    final parsedRevision = int.tryParse(revision);
    final decoded = await _readJson(request);
    if (parsedRevision == null || parsedRevision < 1 || decoded == null) {
      return _badRequest('invalid_progress_revision');
    }
    final operationId = decoded['operation_id'];
    if (operationId is! String || operationId.trim().isEmpty) {
      return _badRequest('invalid_progress_revision');
    }
    final authenticatedDevice = request.context['fundus_device_id'] as String?;
    final deviceId =
        authenticatedDevice ??
        (decoded['device_id'] is String
            ? decoded['device_id'] as String
            : 'remote-peer');
    final deviceName = authenticatedDevice == null
        ? (decoded['device_name'] is String
              ? decoded['device_name'] as String
              : _deviceName(deviceId))
        : _deviceName(authenticatedDevice);
    try {
      final restored = entry.library.restoreProgressRevision(
        workId: workId,
        revision: parsedRevision,
        deviceId: deviceId,
        deviceName: deviceName,
        operationId: operationId,
      );
      return _json(_progressJson(restored));
    } on StateError {
      return _notFound('progress_revision_not_found');
    }
  }

  Future<Response> _serveFile(
    Request request,
    File file, {
    required String resourceId,
  }) async {
    if (!await file.exists()) return _notFound('file_missing');
    final stat = await file.stat();
    final size = stat.size;
    final etag = '"$resourceId-$size-${stat.modified.millisecondsSinceEpoch}"';
    final headers = <String, String>{
      'accept-ranges': 'bytes',
      'content-type': _contentType(file.path),
      'etag': etag,
    };
    if (request.headers['if-none-match'] == etag &&
        request.headers['range'] == null) {
      return Response.notModified(headers: headers);
    }
    final rangeHeader = request.headers['range'];
    if (rangeHeader == null) {
      return Response.ok(
        file.openRead(),
        headers: {...headers, 'content-length': '$size'},
      );
    }
    final range = _parseRange(rangeHeader, size);
    if (range == null) {
      return Response(
        HttpStatus.requestedRangeNotSatisfiable,
        headers: {...headers, 'content-range': 'bytes */$size'},
      );
    }
    return Response(
      HttpStatus.partialContent,
      body: file.openRead(range.start, range.end + 1),
      headers: {
        ...headers,
        'content-length': '${range.end - range.start + 1}',
        'content-range': 'bytes ${range.start}-${range.end}/$size',
      },
    );
  }

  Middleware _authentication() {
    return (inner) {
      return (request) {
        if (request.url.path == 'health' ||
            request.url.path == 'v1/health' ||
            request.url.path == 'v1/pairing/claim') {
          return inner(request);
        }
        final authorization = request.headers['authorization'];
        final bearer = authorization?.startsWith('Bearer ') == true
            ? authorization!.substring(7)
            : null;
        final directToken = _constantTimeEquals(authorization, 'Bearer $token');
        final deviceId = directToken
            ? null
            : pairingAuthority?.authorizeDevice(bearer);
        if (!directToken && deviceId == null) {
          return _json({'error': 'unauthorized'}, statusCode: 401);
        }
        final guest = pairingAuthority?.guestFor(deviceId);
        if (bearer?.startsWith('guest.') == true && guest == null) {
          return _json({'error': 'unauthorized'}, statusCode: 401);
        }
        if (guest != null) {
          return _guestRequest(
            request.change(
              context: {
                ...request.context,
                'fundus_device_id': deviceId,
                'fundus_guest': guest,
                'fundus_adult_explicit': false,
              },
            ),
            deviceId!,
            guest,
          );
        }
        final authenticated = request.change(
          context: {
            ...request.context,
            'fundus_device_id': deviceId,
            'fundus_adult_explicit':
                directToken ||
                (deviceId != null &&
                    (pairingAuthority?.adultExplicitAllowed(deviceId) ??
                        false)),
          },
        );
        final libraryId = _libraryIdIn(authenticated.url.pathSegments);
        if (libraryId != null && !_canAccessLibrary(authenticated, libraryId)) {
          // Do not reveal whether a restricted library exists. From a paired
          // device it is indistinguishable from a library that was removed.
          return _json({'error': 'library_not_found'}, statusCode: 404);
        }
        return inner(authenticated);
      };
    };
  }

  // Closed route set. A future owner API cannot accidentally become public.
  Future<Response> _guestRequest(
    Request request,
    String deviceId,
    GuestGrant guest,
  ) async {
    bool valid() => identical(pairingAuthority?.guestFor(deviceId), guest);
    Response denied() => _json({'error': 'guest_read_only'}, statusCode: 403);
    Future<Response> serve(Request r) async {
      final path = r.url.pathSegments;
      if (r.method != 'GET' && r.method != 'HEAD') return denied();
      if (r.url.path == 'v1/capabilities') {
        return _json({
          'server_id': serverId,
          'api_version': 1,
          'guest': true,
          'capabilities': ['range_streaming', 'comic_pages', 'cover'],
        });
      }
      final entry = registry.lookup(guest.libraryId);
      if (entry == null || !entry.isUsable) {
        return _notFound('library_not_found');
      }
      final id = entry.id;
      final visible = entry.works.where((w) => _canViewWork(r, w));
      if (r.url.path == 'v1/libraries') {
        return _json({
          'libraries': [
            {
              'id': id,
              'name': 'Gastauswahl',
              'read_only': true,
              'work_count': visible.length,
            },
          ],
        });
      }
      if (path.length < 4 ||
          path[0] != 'v1' ||
          path[1] != 'libraries' ||
          path[2] != id) {
        return denied();
      }
      if (path[3] == 'catalogue' &&
          (path.length == 4 || (path.length == 5 && path.last == 'index'))) {
        final ids = _idsParameter(r);
        final works = visible
            .where((w) => ids == null || ids.contains(w.id))
            .toList();
        final index = path.length == 5;
        final start = (int.tryParse(r.url.queryParameters['cursor'] ?? '') ?? 0)
            .clamp(0, works.length);
        final rows = <Map<String, Object?>>[];
        for (final work in works.skip(start).take(index ? works.length : 100)) {
          final clean = <String, Object?>{
            'id': work.id,
            'kind': work.kind,
            'title': work.title,
            'authors': work.authors.isEmpty ? [work.author] : work.authors,
            'series': work.series,
            'series_sequence': work.seriesSequence,
            'language': work.language,
            'has_cover': work.coverPath != null,
            'files': [
              for (final track in entry._tracksForCurrentSnapshot(work.id))
                _trackJson(track),
            ],
          };
          rows.add(index ? {'id': work.id, 'hash': _hashOf(clean)} : clean);
        }
        return _json({
          'library_id': id,
          'works': rows,
          'snapshot': entry._snapshot,
          if (start + rows.length < works.length)
            'next_cursor': '${start + rows.length}',
        });
      }
      if (path.length == 6 && path[3] == 'works' && path.last == 'cover') {
        return _cover(r, id, path[4]);
      }
      if (path.length >= 6 && path[3] == 'files') {
        if (path.length == 6 && path[5] == 'content') {
          return _content(r, id, path[4]);
        }
        if (path.length >= 7 && path[5] == 'comic' && path[6] == 'pages') {
          if (path.length == 7) return _comicPages(r, id, path[4]);
          if (path.length == 8) return _comicPage(r, id, path[4], path.last);
        }
      }
      return denied();
    }

    try {
      final response = await (activity?.observe(serve) ?? serve)(request);
      if (!valid()) return denied();
      Stream<List<int>> limited() async* {
        await for (final part in response.read()) {
          if (!valid()) return;
          yield part;
        }
      }

      return response.change(
        body: limited(),
        headers: {'cache-control': 'private, no-store'},
      );
    } on Object {
      return _notFound('resource_unavailable');
    }
  }

  static String? _libraryIdIn(List<String> segments) {
    final index = segments.indexOf('libraries');
    if (index < 0 || index + 1 >= segments.length) return null;
    final value = segments[index + 1];
    return value.isEmpty ? null : value;
  }

  bool _canAccessLibrary(Request request, String libraryId) {
    final deviceId = request.context['fundus_device_id'];
    // The fixed internal token is used only by the host itself. Paired
    // devices are subject to the explicit allow-list.
    if (deviceId is! String || deviceId.isEmpty) return true;
    return pairingAuthority?.libraryAllowed(deviceId, libraryId) ?? false;
  }

  bool _canViewAdult(Request request) =>
      request.context['fundus_adult_explicit'] == true;

  bool _canViewWork(Request request, LibraryWorkSummary work) =>
      (request.context['fundus_guest'] == null ||
          (request.context['fundus_guest'] as GuestGrant).workIds.contains(
            work.id,
          )) &&
      (!work.isHhh || _canViewAdult(request));

  bool _canViewWorkId(
    Request request,
    SharedFundusLibrary entry,
    String workId,
  ) {
    final work = entry.findWork(workId);
    return work != null && _canViewWork(request, work);
  }

  bool _canViewWorkIds(
    Request request,
    SharedFundusLibrary entry,
    Iterable<String> workIds,
  ) => workIds.every((workId) => _canViewWorkId(request, entry, workId));

  bool _canViewPlaylist(
    Request request,
    SharedFundusLibrary entry,
    LibraryPlaylist playlist,
  ) => _canViewWorkIds(request, entry, playlist.workIds);

  bool _canViewPlaybackSession(
    Request request,
    SharedFundusLibrary entry,
    PlaybackSession session,
  ) => session.items.every(
    (item) => _canViewWorkId(request, entry, item.workId),
  );

  Middleware _jsonErrors() {
    return (inner) {
      return (request) async {
        try {
          return await inner(request);
        } on Object catch (error) {
          final libraryId = _libraryIdIn(request.url.pathSegments);
          final entry = libraryId == null ? null : registry.lookup(libraryId);
          // A schema probe can still hit cached pages while the next work
          // query fails with SQLITE_IOERR on an interrupted network share.
          // Remember that failure until the handle has actually been replaced.
          if (error is SqliteException && {10, 14}.contains(error.resultCode)) {
            entry?.markUnusable();
          }
          if (error is SqliteException && {5, 6}.contains(error.resultCode)) {
            return _json({'error': 'database_busy'}, statusCode: 503);
          }
          // Eine Bibliothek, deren Datenbank nicht mehr antwortet, ist kein
          // Programmfehler, sondern ein Zustand — sie wurde geschlossen, oder
          // die Freigabe darunter ist weggebrochen. Wer sie meldet, kann sie
          // auch wieder öffnen; bis dahin ist 503 die ehrlichere Antwort als
          // 500, weil sie „später nochmal" heißt statt „kaputt".
          final unusable = libraryId != null && entry?.isUsable == false;
          if (unusable) {
            onLibraryUnusable?.call(libraryId);
          }
          return _json(
            {'error': unusable ? 'library_unavailable' : 'internal_error'},
            statusCode: unusable ? HttpStatus.serviceUnavailable : 500,
          ).change(context: {'fundus_failure': '${error.runtimeType}: $error'});
        }
      };
    };
  }

  static Map<String, Object?> _libraryJson(
    SharedFundusLibrary entry, {
    required bool includeAdultExplicit,
  }) {
    final workCount = includeAdultExplicit
        ? entry.works.length
        : entry.works.where((work) => !work.isHhh).length;
    return {
      'id': entry.id,
      'name': entry.name,
      'available': true,
      'read_only': entry.library.isReadOnly,
      'work_count': workCount,
    };
  }

  static Map<String, Object?> _workJson(
    LibraryWorkSummary work, {
    Set<String>? visibleTags,
  }) => {
    'id': work.id,
    'kind': work.kind,
    'title': work.title,
    'authors': work.authors.isEmpty ? [work.author] : work.authors,
    'subtitle': work.subtitle,
    'alternate_titles': work.alternateTitles,
    'external_ids': work.externalIds,
    'publication_status': work.publicationStatus,
    'personal_status': work.personalStatus,
    'series': work.series,
    'series_sequence': work.seriesSequence,
    'narrators': work.narrators,
    'language': work.language,
    'description': work.description,
    'publisher': work.publisher,
    'published_year': work.publishedYear,
    'genres': work.genres,
    'content_style': work.contentStyle,
    'file_count': work.fileCount,
    'tags': [
      for (final tag in work.tags)
        if (visibleTags == null || visibleTags.contains(tag)) tag,
    ],
    if (work.contentSensitivity != null)
      'content_sensitivity': work.contentSensitivity,
    'added_at': work.addedAt.toUtc().toIso8601String(),
    'last_listened_at': work.lastListenedAt?.toUtc().toIso8601String(),
    'has_cover': work.coverPath != null,
    'progress': {
      'position_seconds': work.progressPosition?.inMilliseconds == null
          ? null
          : work.progressPosition!.inMilliseconds / 1000,
      'duration_seconds': work.progressDuration?.inMilliseconds == null
          ? null
          : work.progressDuration!.inMilliseconds / 1000,
      'track_index': work.progressTrackIndex,
      'finished': work.progressFinished,
    },
  };

  static Map<String, Object?> _trackJson(LibraryPlaybackTrack track) {
    final episode = track.episode ?? parseVideoEpisode(track.title);
    return {
      'id': track.fileId,
      'title': track.title,
      'position': track.index,
      'size_bytes': track.sizeBytes,
      'content_revision': track.contentRevision,
      'duration_seconds': track.duration?.inMilliseconds == null
          ? null
          : track.duration!.inMilliseconds / 1000,
      'audio': track.audioMetadata == null
          ? null
          : {
              'container': track.audioMetadata!.container,
              'codec': track.audioMetadata!.codec,
              'profile': track.audioMetadata!.profile,
              'channels': track.audioMetadata!.channels,
              'sample_rate_hz': track.audioMetadata!.sampleRateHz,
            },
      if (episode != null) 'episode': videoEpisodeToJson(episode),
      if (track.subtitles.isNotEmpty)
        'subtitles': [
          for (final subtitle in track.subtitles)
            {
              'id': subtitle.fileId,
              'title': subtitle.filename,
              'size_bytes': subtitle.sizeBytes,
              'content_revision': subtitle.contentRevision,
            },
        ],
    };
  }

  static Map<String, Object?> _chapterJson(LibraryPlaybackChapter chapter) => {
    'title': chapter.title,
    'file_id': chapter.fileId,
    'track_index': chapter.trackIndex,
    'position_seconds': chapter.position.inMilliseconds / 1000,
    'duration_seconds': chapter.duration?.inMilliseconds == null
        ? null
        : chapter.duration!.inMilliseconds / 1000,
  };

  Map<String, Object?> _progressJson(LibraryPlaybackProgress progress) => {
    'work_id': progress.workId,
    'file_id': progress.fileId,
    'position': progress.position.toJson(),
    'finished': progress.finished,
    'revision': progress.revision,
    'updated_at': progress.updatedAt.toUtc().toIso8601String(),
    'device_id': progress.deviceId,
    'checkpoint': progress.checkpoint,
    'device_name': progress.deviceName.trim().isEmpty
        ? _deviceName(progress.deviceId)
        : progress.deviceName,
  };

  Map<String, Object?> _progressRevisionJson(
    LibraryPlaybackRevision revision,
  ) => {
    'work_id': revision.workId,
    'file_id': revision.fileId,
    'position': revision.position.toJson(),
    'finished': revision.finished,
    'revision': revision.revision,
    'created_at': revision.createdAt.toUtc().toIso8601String(),
    'device_id': revision.deviceId,
    'device_name': revision.deviceName.trim().isEmpty
        ? _deviceName(revision.deviceId)
        : revision.deviceName,
    'checkpoint': revision.checkpoint,
  };

  String _deviceName(String deviceId) {
    if (deviceId == 'desktop-local' || deviceId == serverId) return serverName;
    return pairingAuthority?.devices
            .where((device) => device.id == deviceId)
            .firstOrNull
            ?.name ??
        'Unbekanntes Gerät';
  }

  static Map<String, Object?> _playlistJson(LibraryPlaylist playlist) => {
    'id': playlist.id,
    'name': playlist.name,
    'kind': playlist.kind.name,
    'media_type': playlist.mediaType,
    'work_ids': playlist.workIds,
    // Genauer als `work_ids`: eine Zeile darf eine einzelne Datei meinen.
    // Ältere Gegenstellen lesen weiter nur die Werke.
    'items': [
      for (final entry in playlist.entries)
        {'work_id': entry.workId, 'file_id': entry.fileId},
    ],
    'revision': playlist.revision,
    'created_at': playlist.createdAt.toUtc().toIso8601String(),
    'updated_at': playlist.updatedAt.toUtc().toIso8601String(),
  };

  static Map<String, Object?> _playbackSessionJson(PlaybackSession session) => {
    'id': session.id,
    'playlist_id': session.playlistId,
    'playlist_revision': session.playlistRevision,
    'items': [for (final item in session.items) item.toJson()],
    'current_index': session.currentIndex,
    'current_position': session.currentPosition.toJson(),
    'repeat_mode': session.repeatMode.name,
    'shuffle_order': session.shuffleOrder,
    'revision': session.revision,
    'updated_at': session.updatedAt?.toUtc().toIso8601String(),
  };

  static ({int start, int end})? _parseRange(String value, int size) {
    if (size <= 0 || !value.startsWith('bytes=') || value.contains(',')) {
      return null;
    }
    final parts = value.substring(6).split('-');
    if (parts.length != 2) return null;
    final startText = parts[0].trim();
    final endText = parts[1].trim();
    if (startText.isEmpty) {
      final suffix = int.tryParse(endText);
      if (suffix == null || suffix <= 0) return null;
      final length = suffix > size ? size : suffix;
      return (start: size - length, end: size - 1);
    }
    final start = int.tryParse(startText);
    final requestedEnd = endText.isEmpty ? size - 1 : int.tryParse(endText);
    if (start == null ||
        requestedEnd == null ||
        start < 0 ||
        start >= size ||
        requestedEnd < start) {
      return null;
    }
    return (start: start, end: requestedEnd >= size ? size - 1 : requestedEnd);
  }

  static String _contentType(String path) {
    final extension = path.toLowerCase().split('.').last;
    return switch (extension) {
      'mp3' => 'audio/mpeg',
      'm4a' || 'm4b' => 'audio/mp4',
      'flac' => 'audio/flac',
      'ogg' || 'opus' => 'audio/ogg',
      'wav' => 'audio/wav',
      'jpg' || 'jpeg' => 'image/jpeg',
      'png' => 'image/png',
      'webp' => 'image/webp',
      _ => 'application/octet-stream',
    };
  }

  static bool _constantTimeEquals(String? actual, String expected) {
    if (actual == null) return false;
    final actualBytes = utf8.encode(actual);
    final expectedBytes = utf8.encode(expected);
    var difference = actualBytes.length ^ expectedBytes.length;
    final length = actualBytes.length > expectedBytes.length
        ? actualBytes.length
        : expectedBytes.length;
    for (var index = 0; index < length; index++) {
      final left = index < actualBytes.length ? actualBytes[index] : 0;
      final right = index < expectedBytes.length ? expectedBytes[index] : 0;
      difference |= left ^ right;
    }
    return difference == 0;
  }

  static Response _badRequest(String error) =>
      _json({'error': error}, statusCode: HttpStatus.badRequest);

  static Response _notFound(String error) =>
      _json({'error': error}, statusCode: HttpStatus.notFound);

  static Response _json(Object body, {int statusCode = 200}) {
    return Response(
      statusCode,
      body: jsonEncode(body),
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  }
}
