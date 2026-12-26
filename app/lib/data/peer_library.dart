import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:fundus_client/fundus_client.dart';
import 'package:fundus_core/fundus_core.dart';
import 'package:fundus_design/fundus_design.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../app/app_settings.dart';
import '../app/fundus_log.dart';
import 'library_controller.dart';
import 'peer_connection.dart';
import 'peer_discovery.dart';

/// One paired Fundus, while this device is talking to it.
final class ConnectedPeer {
  ConnectedPeer({
    required this.peer,
    required this.client,
    required this.proxy,
    required this.libraryId,
    required this.sourceId,
    this.libraryName,
    this.lastContactAt,
    this.refused = false,
    this.lastMirror,
  });

  final PeerConnection peer;
  final FundusRemoteClient client;

  /// The loopback door the players fetch this peer's bytes through.
  final FundusStreamProxy proxy;

  /// The library over there that this device mirrors.
  final String libraryId;
  final String? libraryName;

  /// The local shell source row. One server may expose several libraries, so
  /// this is no longer necessarily just `peer-<serverId>`.
  final String sourceId;

  DateTime? lastContactAt;
  bool refused;
  RemoteMirrorReport? lastMirror;

  FundusConnectionState get connection {
    if (refused) return FundusConnectionState.refused;
    final last = lastContactAt;
    if (last == null) return FundusConnectionState.idle;
    return DateTime.now().difference(last) < PeerLibraries.staleAfter
        ? FundusConnectionState.connected
        : FundusConnectionState.idle;
  }

  Future<void> close() async {
    await proxy.close();
    client.close();
  }
}

/// The vault as a place where several Fundus libraries come together.
///
/// A phone has no media of its own and is not going to get any. What it has
/// is a vault that is only an index — a shell — into which every paired
/// machine's catalogue is mirrored, each under a source of its own. From
/// there the whole app works unchanged: one list, one work screen, one
/// progress table, and which machine a work belongs to is a property of the
/// work rather than a mode the app is in.
///
/// Several at once is the normal case, not an exception. Two Macs and a
/// server are three sources in one shell, and the ordinary filter is what
/// separates them again — by machine, by whether it is reachable right now,
/// by whether it was taken along.
///
/// Two things stay on this side and never travel: the bearer token and the
/// pinned certificate. Both live with the pairing, and a player reaches the
/// bytes through the peer's own [FundusStreamProxy].
class PeerLibraries extends ChangeNotifier {
  PeerLibraries({
    required this.settings,
    required this.library,
    FundusRemoteClient Function(PeerConnection peer)? connect,
    Future<Directory> Function()? storageRoot,
    PeerAddressDiscovery? discovery,
  }) : _connect = connect ?? _defaultConnect,
       _storageRoot = storageRoot ?? getApplicationSupportDirectory,
       _discovery = discovery ?? const PeerAddressDiscovery() {
    library.addListener(_listenForEdits);
  }

  final AppSettings settings;
  final LibraryController library;
  final FundusRemoteClient Function(PeerConnection peer) _connect;
  final Future<Directory> Function() _storageRoot;
  final PeerAddressDiscovery _discovery;

  final _locating = <String>{};
  final _searchAfter = <String, DateTime>{};
  final _unavailable = <String, DateTime>{};
  final _feeds = <String, FundusRemoteClient>{};
  final _feedRetry = <String, DateTime>{};
  final _online = <String>{};
  bool _disposed = false;
  bool live(String serverId) => _online.contains(serverId);
  String? Function()? playingSource;

  FundusLibrary? _observed;
  StreamSubscription<void>? _edits;
  Timer? _pendingEdit;
  void _listenForEdits() {
    final current = library.library;
    final target =
        _foreground &&
            !_disposed &&
            _online.isNotEmpty &&
            current?.isPrimaryProfile == true &&
            settings.liveSync
        ? current
        : null;
    if (identical(target, _observed)) return;
    _observed = target;
    unawaited(_edits?.cancel());
    _pendingEdit?.cancel();
    _edits = target?.annotationUpdates.listen((_) {
      _pendingEdit?.cancel();
      _pendingEdit = Timer(const Duration(milliseconds: 600), () {
        if (!_disposed && _foreground && identical(_observed, target)) {
          onChanges?.call();
        }
      });
    });
  }

  void _stopFeed(String id) {
    _online.remove(id);
    _listenForEdits();
    _feeds.remove(id)?.close();
  }

  void _watch(ConnectedPeer first) {
    final peer = first.peer;
    final id = peer.serverId;
    if (peer.isGuest ||
        !settings.liveSync ||
        !first.client.supportsLiveChanges ||
        _feeds.containsKey(id) ||
        (_feedRetry[id]?.isAfter(DateTime.now()) ?? false)) {
      return;
    }
    final feed = _connect(peer);
    _feeds[id] = feed;
    unawaited(() async {
      try {
        await for (final digest in feed.changes()) {
          if (_disposed ||
              !_foreground ||
              !identical(_feeds[id], feed) ||
              !settings.liveSync ||
              !identical(forSource(first.sourceId), first)) {
            break;
          }
          final changed = first.client.changeHint != digest;
          first.client.changeHint = digest;
          final connected = _online.add(id);
          if (connected) _listenForEdits();
          for (final e in _connected.values.where(
            (e) => e.peer.serverId == id,
          )) {
            e.lastContactAt = DateTime.now();
          }
          if (changed) onChanges?.call();
          if (changed || connected) notifyListeners();
        }
      } on Object {
        // The ordinary polling path remains active for older or sleeping hosts.
      } finally {
        if (identical(_feeds[id], feed)) {
          _stopFeed(id);
          _feedRetry[id] = DateTime.now().add(const Duration(minutes: 1));
          if (!_disposed) notifyListeners();
        }
      }
    }());
  }

  Future<void> setLive(bool value) async {
    await settings.setLiveSync(value);
    if (!value) {
      for (final id in _feeds.keys.toList()) {
        _stopFeed(id);
      }
    } else {
      _feedRetry.clear();
      await checkReachability();
    }
    if (!_disposed) notifyListeners();
  }

  Future<NetworkMeasurement> diagnose(PeerConnection peer) async {
    final client = _connect(peer);
    try {
      return await client.diagnose();
    } finally {
      client.close();
    }
  }

  Future<void> share(PeerConnection peer, bool enabled) async {
    await settings.setShareStatus(peer, enabled);
    if (!_foreground || _disposed || peer.isGuest) return;
    if (enabled) {
      await checkReachability();
    } else {
      final client = _connect(peer);
      try {
        await client.ping(status: 'clear');
      } finally {
        client.close();
      }
    }
  }

  String? _report(List<ConnectedPeer> group) {
    final v = library.library;
    if (v == null ||
        !v.isPrimaryProfile ||
        !settings.shareStatus(group.first.peer)) {
      return null;
    }
    final playing = playingSource?.call();
    final bytes = group.fold<int>(
      0,
      (n, e) => n + v.offlineMediaBytes(e.sourceId),
    );
    return '${group.any((e) => e.sourceId == playing) ? 1 : 0},$bytes';
  }

  static FundusRemoteClient _defaultConnect(PeerConnection peer) =>
      FundusRemoteClient(
        baseUri: peer.baseUri,
        token: peer.token,
        certificateFingerprint: peer.certificateFingerprint.isEmpty
            ? null
            : peer.certificateFingerprint,
      );

  /// How often each peer is asked whether it is still there.
  ///
  /// Short enough that the mark means „now" rather than „recently", long
  /// enough that a phone in a pocket is not working all evening. It is also
  /// what keeps this device lit on the *other* side: over there a device
  /// counts as present because its requests keep arriving.
  static const heartbeat = Duration(seconds: 20);

  /// After this long without an answer a mark goes out.
  static const staleAfter = Duration(seconds: 45);

  /// The source id a peer's works are filed under.
  static String sourceIdFor(PeerConnection peer, [String? libraryId]) {
    final id = libraryId?.trim();
    if (id == null || id.isEmpty) return 'peer-${peer.serverId}';
    final safe = id.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_');
    return 'peer-${peer.serverId}--$safe';
  }

  final Map<String, ConnectedPeer> _connected = {};
  Timer? _pulse;
  bool _foreground = true;
  bool _busy = false;
  String? _failure;

  List<ConnectedPeer> get connected =>
      _connected.values.toList(growable: false);

  ConnectedPeer? peerFor(String serverId) => _connected.values
      .where((entry) => entry.peer.serverId == serverId)
      .firstOrNull;

  /// The peer a work belongs to, by the source it was mirrored under.
  ConnectedPeer? forSource(String sourceId) => _connected.values
      .where((entry) => entry.sourceId == sourceId)
      .firstOrNull;

  bool get isBusy => _busy;
  String? get failure => _failure;
  bool get hasConnection => _connected.isNotEmpty;

  /// Heartbeats are a foreground status indicator, not a background service.
  /// The media session keeps audio alive independently when playback is active.
  void setForeground(bool value) {
    if (_foreground == value) return;
    _foreground = value;
    if (_foreground) {
      _startPulse();
    } else {
      _stopPulse();
    }
  }

  /// The best of the marks: green while any paired machine answers.
  FundusConnectionState get connection {
    if (_connected.isEmpty) return FundusConnectionState.idle;
    final states = _connected.values.map((entry) => entry.connection);
    if (states.contains(FundusConnectionState.connected)) {
      return FundusConnectionState.connected;
    }
    if (states.every((state) => state == FundusConnectionState.refused)) {
      return FundusConnectionState.refused;
    }
    return FundusConnectionState.idle;
  }

  /// Opens the shell vault, creating it the first time.
  ///
  /// A device that has no library of its own needs one before a catalogue can
  /// be written into it, and asking someone to „create a library" on a phone
  /// that will never hold a file is asking them to understand the plumbing.
  /// So it is made, once, where this installation keeps its own things.
  Future<bool> ensureShellVault() async {
    if (library.isOpen) return true;
    final support = await _storageRoot();
    final room = Directory(p.join(support.path, 'shell'));
    await room.create(recursive: true);
    await library.open(room, createIfMissing: true);
    if (!library.isOpen) {
      _failure = library.error ?? 'Die Bibliothek ließ sich nicht anlegen.';
      notifyListeners();
      return false;
    }
    library.library?.setVaultDisplayName('Meine Werke');
    return true;
  }

  /// Connects to every paired machine and brings its catalogue in.
  ///
  /// Best effort by design: a machine that is switched off is the normal
  /// case, and the others should not wait for it.
  Future<void> connectAll({bool mirror = true}) async {
    if (settings.peers.isEmpty) return;
    _busy = true;
    _failure = null;
    notifyListeners();
    for (final peer in settings.peers) {
      await _open(peer, mirror: mirror);
    }
    _startPulse();
    _busy = false;
    notifyListeners();
  }

  /// Connects to one machine and fetches its catalogue.
  Future<bool> connect(PeerConnection peer, {bool mirror = true}) async {
    _busy = true;
    _failure = null;
    notifyListeners();
    final opened = await _open(peer, mirror: mirror);
    if (opened || _unavailable.isNotEmpty) _startPulse();
    _busy = false;
    notifyListeners();
    return opened;
  }

  Future<bool> _open(PeerConnection peer, {required bool mirror}) async {
    if (!await ensureShellVault()) return false;
    final vault = library.library;
    if (vault == null) return false;
    _searchAfter.remove(peer.serverId);
    _retryAt.removeWhere((k, _) => k.$1 == peer.serverId);
    return _attempt(peer, mirror: mirror, mayRelocate: true);
  }

  /// Rediscover only this paired server via its pinned mDNS identity.
  Future<bool> _relocate(PeerConnection peer, {required bool mirror}) async {
    final id = peer.serverId;
    if (!_foreground ||
        _disposed ||
        peer.certificateFingerprint.isEmpty ||
        (_searchAfter[id]?.isAfter(DateTime.now()) ?? false) ||
        !_locating.add(id)) {
      return false;
    }
    final vault = library.library;
    _searchAfter[id] = DateTime.now().add(const Duration(minutes: 2));
    try {
      final found = await _discovery.locate(peer);
      if (_disposed ||
          !_foreground ||
          !identical(vault, library.library) ||
          found == null ||
          found == peer.baseUrl) {
        return false;
      }
      final current = settings.peers.where((p) => p.serverId == id).firstOrNull;
      if (current == null ||
          current.token != peer.token ||
          current.baseUrl != peer.baseUrl ||
          current.certificateFingerprint != peer.certificateFingerprint) {
        return false;
      }
      final moved = current.copyWith(baseUrl: found);
      final opened = await _attempt(moved, mirror: mirror, mayRelocate: false);
      if (opened) {
        FundusLog.instance.info('peer.relocated', {
          'server': id,
          'action': 'address_updated',
        });
        onChanges?.call();
      }
      return opened;
    } on Object {
      return false;
    } finally {
      _locating.remove(id);
    }
  }

  Future<bool> _attempt(
    PeerConnection peer, {
    required bool mirror,
    required bool mayRelocate,
  }) async {
    final vault = library.library;
    if (vault == null) return false;

    final discovery = _connect(peer);
    try {
      final offered = await discovery.libraries();
      if (_disposed ||
          !identical(vault, library.library) ||
          (!mayRelocate &&
              (!_foreground ||
                  !settings.peers.any(
                    (p) =>
                        p.serverId == peer.serverId &&
                        p.token == peer.token &&
                        p.certificateFingerprint == peer.certificateFingerprint,
                  )))) {
        discovery.close();
        return false;
      }
      if (offered.isEmpty) {
        discovery.close();
        _failure =
            'Auf „${peer.name}" ist gerade keine Bibliothek freigegeben. '
            'Schalte dort die Freigabe ein und öffne eine Bibliothek.';
        return false;
      }

      discovery.close();
      // Reconcile instead of tearing every proxy down. A player may still be
      // reading through an existing loopback proxy, while a newly shared
      // second library must nevertheless be discovered immediately.
      final current = {
        for (final entry in _connected.values)
          if (entry.peer.serverId == peer.serverId) entry.libraryId: entry,
      };
      final offeredIds = {for (final item in offered) item.id};
      for (final entry in current.values.where(
        (entry) => !offeredIds.contains(entry.libraryId),
      )) {
        _connected.remove(entry.sourceId);
        await entry.close();
        vault.setSourceReachable(entry.sourceId, reachable: false);
      }
      final entries = <ConnectedPeer>[];
      for (final offeredLibrary in offered) {
        final existing = current[offeredLibrary.id];
        if (existing != null &&
            (existing.peer.token != peer.token ||
                existing.peer.certificateFingerprint !=
                    peer.certificateFingerprint ||
                existing.peer.baseUrl != peer.baseUrl)) {
          _stopFeed(peer.serverId);
          _connected.remove(existing.sourceId);
          await existing.close();
        } else if (existing != null) {
          existing.lastContactAt = DateTime.now();
          existing.refused = false;
          _connected[existing.sourceId] = existing;
          entries.add(existing);
          vault.setSourceReachable(existing.sourceId, reachable: true);
          continue;
        }
        final client = _connect(peer);
        try {
          final proxy = await FundusStreamProxy.start(
            baseUri: peer.baseUri,
            token: peer.token,
            libraryId: offeredLibrary.id,
            certificateFingerprint: peer.certificateFingerprint.isEmpty
                ? null
                : peer.certificateFingerprint,
          );
          final sourceId = _sourceIdFor(
            vault,
            peer,
            offeredLibrary.id,
            offered.length,
          );
          final entry = ConnectedPeer(
            peer: peer.copyWith(libraryId: offeredLibrary.id),
            client: client,
            proxy: proxy,
            libraryId: offeredLibrary.id,
            libraryName: offeredLibrary.name,
            sourceId: sourceId,
            lastContactAt: DateTime.now(),
          );
          _connected[sourceId] = entry;
          entries.add(entry);
          vault.registerPeerSource(
            sourceId: sourceId,
            displayName: offered.length == 1
                ? peer.name
                : '${peer.name} · ${offeredLibrary.name}',
            libraryId: offeredLibrary.id,
            certificatePin: peer.certificateFingerprint.isEmpty
                ? null
                : peer.certificateFingerprint,
            baseUrl: peer.baseUrl,
          );
          vault.setSourceReachable(sourceId, reachable: true);
        } on Object {
          client.close();
        }
      }
      if (entries.isEmpty) {
        throw const FundusRemoteException(
          'Keine der freigegebenen Bibliotheken konnte geöffnet werden.',
        );
      }
      await settings.savePeer(
        peer.copyWith(libraryId: entries.first.libraryId),
      );
      for (final entry in entries) {
        if (mirror) await _mirrorWithRecovery(entry);
      }
      final activeSources = {
        for (final entry in _connected.values)
          if (entry.peer.serverId == peer.serverId) entry.sourceId,
      };
      for (final source in vault.listSources()) {
        if (source.kind == LibrarySourceKind.peer &&
            source.id.startsWith('peer-${peer.serverId}') &&
            !activeSources.contains(source.id)) {
          vault.setSourceReachable(source.id, reachable: false);
        }
      }
      await library.refreshAsync();
      // Erreichbar: eine spätere Suche darf wieder stattfinden, falls dieser
      // Server noch einmal umzieht.
      _searchAfter.remove(peer.serverId);
      _unavailable.remove(peer.serverId);
      return true;
    } on FundusRemoteException catch (error) {
      discovery.close();
      // `isTransient` ist genau die richtige Frage: wer mit 401 antwortet, ist
      // erreichbar und will uns nicht — dann hilft keine andere Adresse. Wer
      // gar nicht antwortet, ist entweder aus oder woanders.
      if (mayRelocate &&
          error.isTransient &&
          await _relocate(peer, mirror: mirror)) {
        return true;
      }
      if (error.isTransient &&
          peer.certificateFingerprint.isNotEmpty &&
          peerFor(peer.serverId) == null) {
        _unavailable[peer.serverId] = DateTime.now().add(
          const Duration(minutes: 1),
        );
      } else {
        _unavailable.remove(peer.serverId);
      }
      _failure = error.message;
      await _markUnreachable(peer, refused: error.statusCode == 401);
      return false;
    } on RemoteWorkIdCollision catch (error) {
      discovery.close();
      // The peer answered; this is a local catalogue-integrity conflict, not
      // a dead server. Keep the existing source reachable so playback of
      // already mirrored works continues, while making the actionable cause
      // visible instead of reporting a misleading timeout/unreachable state.
      _failure =
          'Katalog-Konflikt bei „${peer.name}": Werk ${error.workId} '
          'gehört bereits zu „${error.existingSourceId}".';
      await library.refreshAsync();
      return false;
    } on RemoteFileIdCollision catch (error) {
      discovery.close();
      _failure =
          'Katalog-Konflikt bei „${peer.name}": Datei ${error.fileId} '
          'gehört bereits zu „${error.existingSourceId}".';
      await library.refreshAsync();
      return false;
    } on Object catch (error) {
      discovery.close();
      if (mayRelocate && await _relocate(peer, mirror: mirror)) return true;
      _failure = 'Die Verbindung zu „${peer.name}" kam nicht zustande: $error';
      await _markUnreachable(peer, refused: false);
      return false;
    }
  }

  /// Fetches the catalogues again, for every machine that answers.
  Future<void> refresh() async {
    _busy = true;
    _failure = null;
    // Wer von Hand auffrischt, will es wissen — und hat vielleicht gerade den
    // Server eingeschaltet, den die letzte Suche nicht gefunden hat.
    _searchAfter.clear();
    notifyListeners();
    // Asking /libraries again is important: the server's selection and the
    // per-device allow-list can change while the first proxy remains green.
    for (final peer in settings.peers) {
      await _open(peer, mirror: true);
    }
    await library.refreshAsync();
    _busy = false;
    notifyListeners();
  }

  Future<void> _mirror(ConnectedPeer entry) async {
    final vault = library.library;
    if (vault == null) return;
    if (entry.peer.isGuest) {
      await settings.markGuestSource(vault.manifest.libraryId, entry.sourceId);
    }
    entry.lastMirror = await FundusCatalogueMirror(
      library: vault,
      client: entry.client,
      libraryId: entry.libraryId,
      sourceId: entry.sourceId,
      // Phones should not leave a visible fraction of a novel shelf blank on
      // first connection. The mirror still bounds each pass, while the
      // client-specific value is generous enough for normal libraries.
      coverLimit: 500,
    ).run();
    if (entry.peer.isGuest) return;
    // Listen gehören der Bibliothek, nicht dem Gerät, auf dem sie entstanden
    // sind — sie reisen mit dem Katalog. Scheitert das, ist der Katalog
    // trotzdem da; eine fehlende Liste ist kein Grund, alles hinzuwerfen.
    try {
      final moved = await FundusPlaylistSync(
        library: vault,
        client: entry.client,
        libraryId: entry.libraryId,
        sourceId: entry.sourceId,
      ).run();
      if (!moved.isEmpty) {
        FundusLog.instance.info('sync.playlists', {
          'geholt': moved.pulled,
          'geschickt': moved.pushed,
          'hier_weg': moved.removedHere,
          'dort_weg': moved.removedThere,
        });
      }
    } on Object catch (error) {
      FundusLog.instance.warn('sync.playlists', {'error': '$error'});
    }
  }

  /// Recovers a shell whose old peer identity survived a rename/reinstall.
  ///
  /// Work and file IDs are deliberately portable. If an older source row is
  /// still present, the mirror refuses to overwrite it; here we reuse that
  /// source row and retry with the same connection handles instead. This is
  /// safe because the server has already authenticated the request and the
  /// collision is on the same catalogue pass.
  Future<void> _mirrorWithRecovery(ConnectedPeer entry) async {
    final vault = library.library;
    if (vault == null) return;
    var current = entry;
    final rebound = <String>{};
    // A vault can contain more than one legacy source after several server
    // renames/reinstalls. Rebinding only the first collision still exposed
    // the second one as an error, although all of them are the same remote
    // library. Walk the chain until the mirror completes.
    for (var attempt = 0; attempt < 8; attempt++) {
      try {
        await _mirror(current);
        return;
      } on RemoteWorkIdCollision catch (error) {
        current = await _recoverSourceCollision(
          current,
          error.existingSourceId,
          rebound,
        );
      } on RemoteFileIdCollision catch (error) {
        current = await _recoverSourceCollision(
          current,
          error.existingSourceId,
          rebound,
        );
      }
    }
    throw StateError('Zu viele alte Peer-Quellen beim Katalog-Abgleich.');
  }

  Future<ConnectedPeer> _recoverSourceCollision(
    ConnectedPeer current,
    String existingSourceId,
    Set<String> rebound,
  ) async {
    final vault = library.library;
    if (vault == null) return current;
    if (rebound.isEmpty) {
      rebound.add(existingSourceId);
      return _retryOnExistingSource(current, existingSourceId);
    }
    if (existingSourceId == current.sourceId) {
      throw StateError('Peer-Katalog-Konflikt kann nicht umgebunden werden.');
    }
    // The catalogue is split across two historical identities. Moving the
    // old rows into the already selected canonical source keeps their stable
    // work/file ids and therefore every progress, annotation and offline
    // reference. Merely switching identities would oscillate forever.
    vault.mergePeerSource(
      fromSourceId: existingSourceId,
      intoSourceId: current.sourceId,
    );
    _connected.remove(existingSourceId);
    rebound.add(existingSourceId);
    return current;
  }

  Future<ConnectedPeer> _retryOnExistingSource(
    ConnectedPeer entry,
    String existingSourceId,
  ) async {
    final vault = library.library;
    if (vault == null || existingSourceId == entry.sourceId) {
      throw StateError('Peer-Katalog-Konflikt kann nicht umgebunden werden.');
    }
    // Do not delete the new source here: it may already contain offline
    // copies from an earlier attempt. It is harmless to keep the empty/stale
    // source row while the authenticated connection is rebound below.
    _connected.remove(entry.sourceId);
    final recovered = ConnectedPeer(
      peer: entry.peer,
      client: entry.client,
      proxy: entry.proxy,
      libraryId: entry.libraryId,
      libraryName: entry.libraryName,
      sourceId: existingSourceId,
      lastContactAt: entry.lastContactAt,
      refused: false,
      lastMirror: entry.lastMirror,
    );
    _connected[existingSourceId] = recovered;
    vault.registerPeerSource(
      sourceId: existingSourceId,
      displayName: entry.libraryName == null
          ? entry.peer.name
          : '${entry.peer.name} · ${entry.libraryName}',
      libraryId: entry.libraryId,
      certificatePin: entry.peer.certificateFingerprint.isEmpty
          ? null
          : entry.peer.certificateFingerprint,
      baseUrl: entry.peer.baseUrl,
    );
    vault.setSourceReachable(existingSourceId, reachable: true);
    return recovered;
  }

  /// Lets go of one machine. Its works stay in the index — that is what
  /// makes the library readable when nothing answers.
  Future<void> disconnect(String serverId) async {
    _stopFeed(serverId);
    _unavailable.remove(serverId);
    final entries = _connected.values
        .where((entry) => entry.peer.serverId == serverId)
        .toList(growable: false);
    for (final entry in entries) {
      _connected.remove(entry.sourceId);
      await entry.close();
      library.library?.setSourceReachable(entry.sourceId, reachable: false);
    }
    if (entries.isNotEmpty) await library.refreshAsync();
    if (_connected.isEmpty && _unavailable.isEmpty) _stopPulse();
    notifyListeners();
  }

  /// Forgets a machine altogether: the pairing, the connection, and the works
  /// this device only knew about through it.
  Future<void> forget(String serverId) async {
    await disconnect(serverId);
    final sourceIds =
        library.library
            ?.listSources()
            .where(
              (source) =>
                  source.kind == LibrarySourceKind.peer &&
                  source.id.startsWith('peer-$serverId'),
            )
            .map((source) => source.id)
            .toList(growable: false) ??
        const <String>[];
    for (final sourceId in sourceIds) {
      library.library?.dropSource(sourceId);
    }
    await settings.forgetPeer(serverId);
    await library.refreshAsync();
    notifyListeners();
  }

  Future<void> closeAll() async {
    _unavailable.clear();
    _stopPulse();
    for (final entry in _connected.values) {
      await entry.close();
      library.library?.setSourceReachable(entry.sourceId, reachable: false);
    }
    _connected.clear();
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    library.removeListener(_listenForEdits);
    _listenForEdits();
    _stopPulse();
    for (final entry in _connected.values) {
      unawaited(entry.close());
    }
    super.dispose();
  }

  Future<void> _markUnreachable(
    PeerConnection peer, {
    required bool refused,
  }) async {
    final entries = _connected.values
        .where((entry) => entry.peer.serverId == peer.serverId)
        .toList(growable: false);
    if (entries.isNotEmpty) {
      for (final entry in entries) {
        entry.refused = refused;
        library.library?.setSourceReachable(entry.sourceId, reachable: false);
      }
      // A failed re-open is not proof that the already-running connection is
      // gone. Keep its source available until its own heartbeat goes stale.
      if (entries.any(
        (entry) => entry.connection == FundusConnectionState.connected,
      )) {
        await library.refreshAsync();
        return;
      }
    }
    for (final source in library.library?.listSources() ?? const []) {
      if (source.kind == LibrarySourceKind.peer &&
          source.id.startsWith('peer-${peer.serverId}')) {
        library.library?.setSourceReachable(source.id, reachable: false);
      }
    }
    await library.refreshAsync();
  }

  /// Asks every connected machine whether it is still there.
  ///
  /// A failure is not worth reporting: a laptop that went to sleep is the
  /// normal case, and the mark going out says it better than a message.
  bool _checkingReachability = false;
  VoidCallback? onChanges;
  final _misses = <(String, String, String, String), int>{};
  final _retryAt = <(String, String, String, String), DateTime>{};

  void _startPulse() {
    if (!_foreground) return;
    _pulse ??= Timer.periodic(heartbeat, (_) => unawaited(checkReachability()));
    if (settings.liveSync ||
        connected.any((e) => settings.shareStatus(e.peer))) {
      unawaited(checkReachability());
    }
  }

  /// A single authenticated ping covers all libraries on the same connection.
  Future<void> checkReachability() async {
    if (!_foreground ||
        _disposed ||
        _checkingReachability ||
        library.library == null) {
      return;
    }
    _checkingReachability = true;
    var updated = false;
    try {
      if (!_busy) {
        for (final id in _unavailable.keys.toList()) {
          if (_disposed || !_foreground || _busy) return;
          final peer = settings.peers
              .where((p) => p.serverId == id)
              .firstOrNull;
          if (peer == null || peerFor(id) != null) {
            _unavailable.remove(id);
            continue;
          }
          if (_unavailable[id]?.isAfter(DateTime.now()) ?? true) continue;
          _unavailable[id] = DateTime.now().add(const Duration(minutes: 2));
          updated = true;
          if (await _attempt(peer, mirror: true, mayRelocate: true)) {
            _failure = null;
            onChanges?.call();
          }
        }
      }
      final groups = <(String, String, String, String), List<ConnectedPeer>>{};
      for (final entry in _connected.values) {
        final p = entry.peer;
        (groups[(p.serverId, p.baseUrl, p.certificateFingerprint, p.token)] ??=
                [])
            .add(entry);
      }
      _misses.removeWhere((key, _) => !groups.containsKey(key));
      _retryAt.removeWhere((key, _) => !groups.containsKey(key));
      await Future.wait(
        groups.entries.map((group) async {
          final key = group.key;
          final due = _retryAt[key];
          if (due != null && due.isAfter(DateTime.now())) return;
          final first = group.value.first;
          final peer = first.peer;
          final client = first.client;
          final last = client.changeHint;
          String? status;
          try {
            status = _report(group.value);
          } on Object {
            // A storage read failure cannot turn into a connectivity failure.
          }
          if (live(peer.serverId) &&
              status == null &&
              first.connection == FundusConnectionState.connected) {
            return;
          }
          updated = true;
          final ok = await client.ping(status: status);
          if (!_foreground || _pulse == null) return;
          if (!identical(_connected[first.sourceId], first)) return;
          if (ok) {
            _watch(first);
            if (client.changeHint != null &&
                last != client.changeHint &&
                group.value.any(
                  (entry) => identical(_connected[entry.sourceId], entry),
                )) {
              onChanges?.call();
            }
            _retryAt.remove(key);
            _misses.remove(key);
          } else {
            _stopFeed(peer.serverId);
            if (!client.accessDenied &&
                !_busy &&
                await _relocate(peer, mirror: true)) {
              return;
            }
            final failures = ((_misses[key] ?? 0) + 1).clamp(1, 4);
            _misses[key] = failures;
            _retryAt[key] = DateTime.now().add(
              heartbeat * (1 << (failures - 1)),
            );
          }
          for (final entry in group.value) {
            if (!identical(_connected[entry.sourceId], entry)) continue;
            if (ok) {
              entry.lastContactAt = DateTime.now();
              entry.refused = false;
            } else {
              entry.refused = client.accessDenied;
              entry.lastContactAt = null;
            }
            library.library?.setSourceReachable(entry.sourceId, reachable: ok);
          }
        }),
      );
      if (updated && _foreground && _pulse != null) notifyListeners();
    } finally {
      _checkingReachability = false;
    }
  }

  void _stopPulse() {
    for (final id in _feeds.keys.toList()) {
      _stopFeed(id);
    }
    _retryAt.clear();
    _misses.clear();
    _pulse?.cancel();
    _pulse = null;
  }

  static String _sourceIdFor(
    FundusLibrary vault,
    PeerConnection peer,
    String libraryId,
    int offeredCount,
  ) {
    final specific = sourceIdFor(peer, libraryId);
    // A server name/identity can change after a reinstall or an older
    // migration even though the served vault keeps the same library id. Reuse
    // the existing source in that case; otherwise the portable work ids look
    // like a collision between two peers and the phone can never reconnect.
    final sameLibrary = vault.listSources().where(
      (source) =>
          source.kind == LibrarySourceKind.peer &&
          source.libraryId == libraryId,
    );
    // `libraryId` is the vault's stable identity.  The server id and address
    // are deliberately not part of this match: both can change after a
    // rename, reinstall, DHCP lease change, or migration while the paired
    // library remains the same.  Prefer the current address when there are
    // duplicate legacy rows, otherwise reuse the oldest matching source.
    final previous =
        sameLibrary
            .where((source) => source.baseUrl == peer.baseUrl)
            .firstOrNull ??
        sameLibrary.firstOrNull;
    if (previous != null) return previous.id;
    if (vault.listSources().any((source) => source.id == specific)) {
      return specific;
    }
    final legacy = sourceIdFor(peer);
    if (offeredCount == 1) return legacy;
    final legacySource = vault.listSources().where(
      (source) => source.id == legacy && source.libraryId == libraryId,
    );
    if (legacySource.isNotEmpty) return legacy;
    return specific;
  }
}
