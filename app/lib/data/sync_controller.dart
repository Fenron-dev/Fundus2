import 'package:flutter/foundation.dart';
import 'package:fundus_client/fundus_client.dart';
import 'package:fundus_core/fundus_core.dart';

import '../app/app_settings.dart';
import 'library_controller.dart';
import 'peer_connection.dart';

part 'transfer_status.dart';

/// Connecting to another Fundus and keeping both sides in step.
///
/// It owns no rules of its own — pairing lives in the client package and the
/// reconciliation in [FundusSync]. What it owns is the part that belongs to
/// this app: which connections exist, when they last ran, and what to say
/// about it.
class SyncController extends ChangeNotifier {
  SyncController({
    required this.settings,
    required this.library,
    FundusRemoteClient Function(PeerConnection peer)? connect,
  }) : _connect = connect ?? _defaultConnect;

  final AppSettings settings;
  final LibraryController library;

  /// How a connection is opened. Injectable so a test can answer without a
  /// network.
  final FundusRemoteClient Function(PeerConnection peer) _connect;

  static FundusRemoteClient _defaultConnect(PeerConnection peer) =>
      FundusRemoteClient(
        baseUri: peer.baseUri,
        token: peer.token,
        certificateFingerprint: peer.certificateFingerprint,
      );

  bool _busy = false;
  String? _failure;

  FundusLibrary? get _syncVault {
    final vault = library.library;
    return vault != null && vault.isPrimaryProfile ? vault : null;
  }

  bool get isBusy => _busy;
  String? get failure => _failure;
  List<PeerConnection> get peers => settings.peers;
  VoidCallback? onCheckpointsConfirmed;

  Set<String> _confirmationTargets(
    FundusLibrary vault,
    PeerConnection peer,
    Iterable<String> targetIds,
  ) {
    try {
      return _requiredConfirmations(vault, peer, targetIds);
    } on FormatException {
      // An optional/future cleanup format must not block progress syncing.
      return const {};
    }
  }

  Set<String> _requiredConfirmations(
    FundusLibrary vault,
    PeerConnection peer,
    Iterable<String> targetIds,
  ) {
    final policy = settings.offlinePolicy;
    if (!policy.enabled || !policy.removeConsumed) return const {};
    final receipts = settings.offlineCheckpointReceipts;
    final sources = {
      for (final source in vault.listSources()) source.id: source,
    };
    final visible = {for (final work in library.works) work.id: work};
    return {
      for (final id in targetIds)
        if (visible[id] case final work?)
          if (sources[work.summary.sourceId]?.kind == LibrarySourceKind.peer &&
              sources[work.summary.sourceId]?.baseUrl == peer.baseUrl)
            if (vault.loadProgress(work.id) case final progress?
                when progress.deviceId == settings.deviceKey &&
                    progress.checkpoint)
              if (!receipts.any(
                (receipt) =>
                    receipt.vaultId == vault.manifest.libraryId &&
                    receipt.sourceId == work.summary.sourceId &&
                    receipt.peerServerId == peer.serverId &&
                    receipt.peerLibraryId ==
                        sources[work.summary.sourceId]?.libraryId &&
                    receipt.peerCertificatePin == peer.certificateFingerprint &&
                    receipt.matches(
                      progress,
                      currentDeviceId: settings.deviceKey,
                    ),
              ))
                work.id,
    };
  }

  /// Pairs with the Fundus a code came from.
  ///
  /// The code says where and who; the PIN, read off the other screen, says
  /// that it really is the person standing there.
  Future<bool> pair({required String code, required String pin}) async {
    _busy = true;
    _failure = null;
    notifyListeners();
    try {
      final parsed = FundusPairingCode.parse(code);
      final result = await FundusRemoteClient.claim(
        code: parsed,
        pin: pin,
        deviceId: settings.deviceKey,
        deviceName: settings.deviceName,
      );
      await settings.savePeer(
        PeerConnection(
          serverId: result.serverId,
          name: result.serverName.isEmpty
              ? (parsed.serverName ?? 'Fundus')
              : result.serverName,
          baseUrl: parsed.baseUri.toString(),
          token: result.token,
          certificateFingerprint: parsed.certificateFingerprint,
        ),
      );
      _busy = false;
      notifyListeners();
      return true;
    } on FormatException catch (error) {
      _failure = error.message;
    } on FundusRemoteException catch (error) {
      _failure = error.message;
    } on Object catch (error) {
      _failure = 'Die Kopplung ist fehlgeschlagen: $error';
    }
    _busy = false;
    notifyListeners();
    return false;
  }

  Future<void> forget(String serverId) async {
    await settings.forgetPeer(serverId);
    notifyListeners();
  }

  List<LibrarySource> _sources(FundusLibrary vault, PeerConnection peer) =>
      vault
          .listSources()
          .where(
            (s) =>
                s.kind == LibrarySourceKind.peer &&
                s.baseUrl == peer.baseUrl &&
                s.libraryId.isNotEmpty &&
                (s.certificatePin == null ||
                    s.certificatePin!.isEmpty ||
                    s.certificatePin == peer.certificateFingerprint),
          )
          .toList();

  Future<SyncReport?> syncWith(
    PeerConnection peer, {
    String? onlyLibrary,
    Set<String>? onlyWorks,
  }) async {
    if (_busy) return null;
    final vault = _syncVault;
    if (library.library?.isPrimaryProfile == false ||
        vault?.isReadOnly == true) {
      _failure = 'Abgleich nur im beschreibbaren Standardprofil möglich.';
      notifyListeners();
      return null;
    }
    if (vault == null) {
      _failure =
          'Dieses Gerät hat keine eigene Bibliothek. Öffne eine Bibliothek oder verbinde dich mit einem Server.';
      notifyListeners();
      return null;
    }
    _busy = true;
    _failure = null;
    notifyListeners();
    final client = _connect(peer);
    final reports = <SyncReport>[];
    final errors = <String>[];
    final started = DateTime.now();
    String? primary;
    try {
      final sources = _sources(vault, peer);
      final targets = <String, String>{
        for (final source in sources) source.libraryId: source.displayName,
      };
      if (targets.isEmpty) {
        final id = await _libraryIdFor(peer, client, vault);
        if (id == null) {
          final offered = await client.libraries();
          throw FundusRemoteException(
            offered.isEmpty
                ? 'Auf „${peer.name}“ ist keine Bibliothek freigegeben.'
                : 'Die geöffnete Bibliothek gibt es dort nicht. Freigegeben sind ${_naming(offered)}.',
          );
        }
        targets[id] = peer.name;
      }
      primary = targets.keys.first;
      if (onlyLibrary != null && !targets.containsKey(onlyLibrary)) {
        throw const FundusRemoteException(
          'Die gewählte Bibliothek ist nicht mehr verbunden.',
        );
      }
      final before = await vault.syncDigests();
      for (final target in targets.entries) {
        if (onlyLibrary != null && target.key != onlyLibrary) continue;
        if (!identical(vault, library.library)) {
          throw const FundusRemoteException('Bibliothek gewechselt.');
        }
        try {
          final id = target.key;
          final targetIds = onlyWorks == null
              ? (await _worthSyncing(vault, peer, client, id)).toList()
              : onlyWorks.where((workId) {
                  final work = library.workById(workId);
                  return work != null &&
                      (sources.isEmpty ||
                          sources.any(
                            (source) =>
                                source.libraryId == id &&
                                source.id == work.summary.sourceId,
                          ));
                }).toList();
          final report = await FundusSync(
            library: vault,
            client: client,
            libraryId: id,
            deviceId: settings.deviceKey,
            deviceName: settings.deviceName,
            peerName: peer.name,
            baseline: SyncBaseline(await vault.loadSyncBaseline(peer.serverId)),
            checkpointConfirmationsRequired: _confirmationTargets(
              vault,
              peer,
              targetIds,
            ),
          ).run(workIds: targetIds);
          await _record(vault, peer, report, libraryId: id);
          await _saveTransfer(
            vault,
            peer,
            id,
            before,
            report: report,
            only: onlyWorks,
            attempted: targetIds.toSet(),
          );
          reports.add(report);
          if (report.failures.isNotEmpty || report.skipped > 0) {
            errors.add('${target.value} · ${report.summary}');
          }
        } on FundusRemoteException catch (e) {
          await _saveTransfer(vault, peer, target.key, before, only: onlyWorks);
          errors.add('${target.value} · ${e.message}');
          if (e.statusCode == 401) {
            for (final missed
                in targets.keys.skipWhile((key) => key != target.key).skip(1)) {
              if (onlyLibrary == null) {
                await _saveTransfer(vault, peer, missed, before);
              }
            }
            break;
          }
        }
      }
      if (identical(vault, library.library)) await library.refreshAsync();
    } on FundusRemoteException catch (e) {
      errors.add(e.message);
    } on Object catch (e) {
      errors.add('Abgleich fehlgeschlagen: $e');
    } finally {
      client.close();
      _failure = errors.isEmpty ? null : errors.join(' · ');
      final summary = SyncReport.combine(reports);
      try {
        final current = peers
            .where((p) => p.serverId == peer.serverId)
            .firstOrNull;
        if (current != null && current.token == peer.token) {
          await settings.savePeer(
            current.copyWith(
              libraryId: primary,
              lastAttemptAt: started,
              lastSyncAt:
                  errors.isEmpty && onlyLibrary == null && onlyWorks == null
                  ? DateTime.now()
                  : null,
              lastResult: _failure ?? summary.summary,
            ),
          );
        }
      } finally {
        _busy = false;
        notifyListeners();
      }
    }
    if (reports.isEmpty) return null;
    return SyncReport.combine([
      ...reports,
      if (errors.isNotEmpty && reports.every((r) => r.failures.isEmpty))
        SyncReport(failures: errors),
    ]);
  }

  /// Sends one work's reading state on, quietly.
  ///
  /// Called when a player or a reader is closed. Pressing a button after
  /// every chapter is not a synchronisation, it is a chore — and the case
  /// this exists for is finishing an episode on the phone and finding the
  /// Mac at the same place. It reports nothing and disturbs nothing: a peer
  /// that is asleep simply does not answer.
  /// How long a machine gets to answer before playback goes ahead.
  ///
  /// This runs between pressing play and anything happening, so it is short
  /// on purpose. A Mac that is asleep must cost a moment, not the evening.
  static const askTimeout = Duration(milliseconds: 1800);

  /// Asks every paired machine where *this one work* stands, right now.
  ///
  /// The periodic round is the wrong tool for the question „ich habe eben am
  /// Mac aufgehört, wo bin ich?" — it runs over the whole catalogue, at its
  /// own rhythm, about works nobody is thinking about. One work, one call, at
  /// the moment somebody wants that work, is what makes a position show up
  /// straight away on whichever device is picked up next.
  ///
  /// Returns the furthest position any machine reports, or null when nobody
  /// answers in time and when nobody has anything.
  Future<({RemoteProgress progress, String peerName})?> furthestElsewhere(
    String workId,
  ) async {
    final vault = _syncVault;
    if (vault == null || peers.isEmpty) return null;
    final asked = await Future.wait([
      for (final peer in peers) _askOne(peer, vault, workId),
    ]);
    // Welche Stelle weiter ist, entscheidet nicht die Seitenzahl allein: bei
    // einem Manga fängt jedes Kapitel wieder bei Seite eins an.
    final order = [
      for (final track in vault.playbackTracks(workId)) track.fileId,
    ];
    ({RemoteProgress progress, String peerName})? best;
    for (final answer in asked) {
      if (answer == null) continue;
      if (best == null ||
          comparePositions(
                answer.progress.position,
                best.progress.position,
                fileOrder: order,
              ) >
              0) {
        best = answer;
      }
    }
    return best;
  }

  /// Was jedes gekoppelte Gerät zu diesem einen Werk sagt.
  ///
  /// Nicht „das weiteste", sondern alle: die Geräteseite eines Werks zeigt,
  /// wer wo steht, und lässt dann wählen. Ein Gerät, das schläft, fehlt
  /// einfach — das ist die Auskunft, nicht ein Fehler.
  Future<List<({String peerName, String serverId, RemoteProgress progress})>>
  progressEverywhere(String workId) async {
    final vault = _syncVault;
    if (vault == null || peers.isEmpty) return const [];
    final asked = await Future.wait([
      for (final peer in peers) _progressForPeer(peer, vault, workId),
    ]);
    return [
      for (var peerIndex = 0; peerIndex < asked.length; peerIndex++)
        for (final progress in asked[peerIndex])
          (
            peerName: peerNameForProgress(peers[peerIndex], progress),
            serverId: peers[peerIndex].serverId,
            progress: progress,
          ),
    ];
  }

  /// A device tab is rebuilt when the surrounding scope receives a progress
  /// tick. Rebuilding must not start another network round for the same work;
  /// otherwise opening the tab can create a burst of identical 20-second
  /// requests while the connection indicator still looks green.
  final _progressInFlight = <String, Future<List<RemoteProgress>>>{};
  final _progressCache =
      <String, ({DateTime at, List<RemoteProgress> value})>{};

  Future<List<RemoteProgress>> _progressForPeer(
    PeerConnection peer,
    FundusLibrary vault,
    String workId,
  ) {
    final key = '${peer.serverId}:$workId';
    final cached = _progressCache[key];
    if (cached != null &&
        DateTime.now().difference(cached.at) < const Duration(seconds: 3)) {
      return Future.value(cached.value);
    }
    final running = _progressInFlight[key];
    if (running != null) return running;
    final request = _askMany(peer, vault, workId);
    _progressInFlight[key] = request;
    return request
        .then((value) {
          _progressCache[key] = (at: DateTime.now(), value: value);
          return value;
        })
        .whenComplete(() => _progressInFlight.remove(key));
  }

  /// Reads the per-device journal exposed by a paired server. A server may
  /// have several clients (phone, tablet, desktop); asking only for its
  /// current row made the last writer hide all the others.
  Future<List<RemoteProgress>> _askMany(
    PeerConnection peer,
    FundusLibrary vault,
    String workId,
  ) async {
    final client = _connect(peer);
    try {
      final libraryId = await _libraryIdForWork(
        peer,
        client,
        vault,
        workId,
      ).timeout(askTimeout);
      if (libraryId == null) return const [];
      final revisions = await client
          .progressRevisions(libraryId, workId)
          .timeout(askTimeout);
      // One row per device: revisions are deliberately a history, while the
      // device screen answers the question „where does each stand now?".
      final latest = <String, RemoteProgress>{};
      for (final revision in revisions) {
        final previous = latest[revision.deviceId];
        if (previous == null ||
            revision.updatedAt.isAfter(previous.updatedAt)) {
          latest[revision.deviceId] = revision;
        }
      }
      return latest.values.toList(growable: false);
    } on Object {
      return const [];
    } finally {
      client.close();
    }
  }

  String peerNameForProgress(PeerConnection peer, RemoteProgress progress) =>
      progress.deviceName.trim().isNotEmpty
      ? progress.deviceName
      : progress.deviceId.isEmpty || progress.deviceId == peer.serverId
      ? peer.name
      : '${peer.name} · ${progress.deviceId}';

  Future<({RemoteProgress progress, String peerName})?> _askOne(
    PeerConnection peer,
    FundusLibrary vault,
    String workId,
  ) async {
    final client = _connect(peer);
    try {
      final libraryId = await _libraryIdForWork(
        peer,
        client,
        vault,
        workId,
      ).timeout(askTimeout);
      if (libraryId == null) return null;
      final progress = await client
          .progress(libraryId, workId)
          .timeout(askTimeout);
      if (progress == null) return null;
      return (progress: progress, peerName: peer.name);
    } on Object {
      // A machine that is off, asleep or slow is not news here: the work
      // opens at the position this device knows.
      return null;
    } finally {
      client.close();
    }
  }

  Future<void> pushWork(String workId) async {
    final vault = _syncVault;
    if (vault == null ||
        library.workById(workId) == null ||
        peers.isEmpty ||
        _busy) {
      return;
    }
    for (final peer in peers) {
      final client = _connect(peer);
      try {
        final libraryId = await _libraryIdForWork(peer, client, vault, workId);
        if (libraryId == null) continue;
        final report = await FundusSync(
          library: vault,
          client: client,
          libraryId: libraryId,
          deviceId: settings.deviceKey,
          deviceName: settings.deviceName,
          peerName: peer.name,
          baseline: SyncBaseline(await vault.loadSyncBaseline(peer.serverId)),
          checkpointConfirmationsRequired: _confirmationTargets(vault, peer, [
            workId,
          ]),
        ).run(workIds: [workId]);
        await _record(vault, peer, report, libraryId: libraryId);
      } on Object {
        // Silence is the right answer here. This runs on the way out of a
        // player; a machine that is switched off is not news, and the manual
        // sync says so properly when the person asks.
      } finally {
        client.close();
      }
    }
  }

  /// Holt nur, was sich drüben bewegt hat.
  ///
  /// Der große Abgleich fragt jedes Werk einzeln — bei zehntausend Werken
  /// ist das anderthalb Minuten, und deshalb drückte man den Knopf von Hand
  /// und wartete. Hier wird einmal gefragt, welche Werke einen neuen Stand
  /// haben, und nur die werden abgeglichen. Das ist billig genug, um von
  /// selbst zu laufen.
  ///
  /// Gibt die Werke zurück, die sich geändert haben — die Oberfläche frischt
  /// genau diese Zeilen auf, statt die ganze Bibliothek neu zu lesen.
  /// Wie viele Werke ein Auffrischen höchstens anfasst.
  ///
  /// Der Rest kommt in der nächsten Runde. Eine Bibliothek mit hunderten
  /// angefangenen Werken darf beim ersten Blick nicht hunderte Anfragen
  /// auslösen — genau das hat den Server zugeschüttet.
  static const catchUpBatch = 25;

  /// Holt nur, was sich drüben bewegt hat.
  ///
  /// Ausdrücklich nur *holen*: kein Zurückschieben, keine Notizen. Der
  /// vollständige Abgleich schiebt auch — und weil jedes Schieben drüben
  /// einen neuen Zeitstempel setzt, fand die nächste Runde dieselben Werke
  /// wieder als „geändert" vor. Das war die Endlosschleife im Protokoll.
  ///
  /// Gibt die Werke zurück, die sich geändert haben — die Oberfläche frischt
  /// genau diese Zeilen auf, statt die ganze Bibliothek neu zu lesen.
  Future<Set<String>> pullRecent() =>
      _pullInFlight ??= _pullRecent().whenComplete(() => _pullInFlight = null);

  Future<Set<String>> _pullRecent() async {
    final vault = _syncVault;
    if (vault == null || vault.isReadOnly || peers.isEmpty || _busy) {
      return const {};
    }
    final touched = <String>{};
    for (final peer in peers) {
      final client = _connect(peer);
      try {
        final sources = _sources(vault, peer);
        final targets = sources.isEmpty
            ? <({String key, String libraryId})>[]
            : [
                for (final source in sources)
                  (key: source.id, libraryId: source.libraryId),
              ];
        if (targets.isEmpty) {
          final libraryId = await _libraryIdFor(peer, client, vault);
          if (libraryId == null) continue;
          targets.add((key: peer.serverId, libraryId: libraryId));
        }
        for (final target in targets) {
          final key =
              '${vault.manifest.libraryId}:${peer.serverId}:${target.libraryId}';
          final page = await client.progressPage(
            target.libraryId,
            _lastPull[key] ?? 0,
          );
          final legacy = _legacySeen.putIfAbsent(key, () => {});
          final queue = page.next == null
              ? page.changes
                    .where((e) => legacy[e.workId] != e.updatedAt)
                    .take(catchUpBatch)
              : page.changes;
          for (final entry in queue) {
            if (!identical(vault, library.library)) return touched;
            final theirs = await client.progress(
              target.libraryId,
              entry.workId,
            );
            if (!identical(vault, library.library)) return touched;
            final mine = vault.loadProgress(entry.workId);
            if (theirs != null &&
                (mine == null || !theirs.updatedAt.isBefore(mine.updatedAt)) &&
                (mine == null ||
                    !_samePosition(mine, theirs) ||
                    mine.updatedAt != theirs.updatedAt) &&
                _carryOver(vault, peer, mine, theirs)) {
              touched.add(entry.workId);
            }
            if (page.next == null) legacy[entry.workId] = entry.updatedAt;
          }
          // Commit whole pages. Interrupted pages are retried idempotently.
          if (page.next != null) _lastPull[key] = page.next!;
        }
      } on Object {
        // Ein Gerät, das gerade schläft, ist keine Meldung wert — dies läuft
        // im Hintergrund, und der Knopf sagt es richtig, wenn jemand fragt.
      } finally {
        client.close();
      }
    }
    if (touched.isNotEmpty) notifyListeners();
    return touched;
  }

  /// Schreibt einen Stand von drüben hierher — oder legt ihn als Frage ab.
  ///
  /// Weiter *und* älter ist der einzige Fall, der nicht zu entscheiden ist:
  /// hier steht die weitere Stelle, drüben die neuere. Dann wird nichts
  /// überschrieben, sondern beim nächsten Öffnen gefragt.
  bool _carryOver(
    FundusLibrary vault,
    PeerConnection peer,
    LibraryPlaybackProgress? mine,
    RemoteProgress theirs,
  ) {
    if (vault.isReadOnly) return false;
    final order = [
      for (final track in vault.playbackTracks(theirs.workId)) track.fileId,
    ];
    final furtherHere =
        mine != null &&
        comparePositions(mine.position, theirs.position, fileOrder: order) > 0;
    // Derselbe Titel, nur eine andere Sekunde, ist keine Frage: gemeint ist
    // die weitere Stelle. Gefragt wird, wenn zwei Geräte an verschiedenen
    // Stücken eines Werks stehen — oder wenn das Werk nur aus einem Stück
    // besteht, denn dann ist dieselbe Datei das ganze Werk.
    final sameFile =
        mine != null &&
        order.length > 1 &&
        mine.position.fileId != null &&
        mine.position.fileId == theirs.position.fileId;
    // Background catch-up must not silently turn another device's current
    // position into this device's position. Keep the local row untouched and
    // leave a choice for the next explicit play; otherwise dragging on the
    // phone immediately overwrites the Mac's visible stand (and vice versa).
    if (mine != null &&
        theirs.deviceId.isNotEmpty &&
        mine.deviceId != theirs.deviceId &&
        !_samePosition(mine, theirs)) {
      vault.recordProgressChoice(
        LibraryProgressChoice(
          workId: theirs.workId,
          position: theirs.position,
          fileId: theirs.fileId,
          finished: theirs.finished,
          deviceId: theirs.deviceId,
          deviceName: theirs.deviceName.trim().isEmpty
              ? peer.name
              : theirs.deviceName,
          updatedAt: theirs.updatedAt,
          recordedAt: DateTime.now().toUtc(),
        ),
      );
      return false;
    }
    if (furtherHere && sameFile) return false;
    if (furtherHere) {
      vault.recordProgressChoice(
        LibraryProgressChoice(
          workId: theirs.workId,
          position: theirs.position,
          fileId: theirs.fileId,
          finished: theirs.finished,
          deviceId: theirs.deviceId,
          deviceName: theirs.deviceName.trim().isEmpty
              ? peer.name
              : theirs.deviceName,
          updatedAt: theirs.updatedAt,
          recordedAt: DateTime.now().toUtc(),
        ),
      );
      return false;
    }
    vault.saveMediaProgress(
      workId: theirs.workId,
      fileId: theirs.fileId ?? theirs.position.fileId ?? '',
      position: theirs.position,
      finished: theirs.finished,
      deviceId: theirs.deviceId.isEmpty ? settings.deviceKey : theirs.deviceId,
      deviceName: theirs.deviceName.trim().isEmpty
          ? (theirs.deviceId == settings.deviceKey
                ? settings.deviceName
                : peer.name)
          : theirs.deviceName,
      updatedAt: theirs.updatedAt,
    );
    return true;
  }

  static bool _samePosition(
    LibraryPlaybackProgress mine,
    RemoteProgress theirs,
  ) =>
      mine.fileId == theirs.fileId &&
      mine.finished == theirs.finished &&
      mine.position.kind == theirs.position.kind &&
      mine.position.elementId == theirs.position.elementId &&
      (mine.position.numericValue ?? 0) == (theirs.position.numericValue ?? 0);

  /// Bis wann von jeder Gegenstelle schon geholt wurde. Nur für diese
  /// Sitzung: beim Start einmal alles zu prüfen ist billiger, als sich zu
  /// merken, was man verpasst haben könnte.
  final Map<String, int> _lastPull = {};
  final _legacySeen = <String, Map<String, DateTime>>{};
  Future<Set<String>>? _pullInFlight;

  Future<SyncReport?> syncAll() async {
    final reports = <SyncReport>[];
    final errors = <String>[];
    for (final peer in peers) {
      final report = await syncWith(peer);
      if (report != null) reports.add(report);
      if (_failure != null) errors.add('${peer.name} · $_failure');
    }
    if (errors.isNotEmpty) {
      _failure = errors.join(' · ');
      notifyListeners();
    }
    if (reports.isEmpty) return null;
    return SyncReport.combine([
      ...reports,
      if (errors.isNotEmpty && reports.every((r) => r.failures.isEmpty))
        SyncReport(failures: errors),
    ]);
  }

  /// Welche Werke dieser Abgleich anfasst.
  ///
  /// Nicht alle: ein Werk, das nie jemand geöffnet und nie jemand
  /// beschriftet hat, hat auf keiner Seite einen Stand, eine Notiz oder ein
  /// Schlagwort — es abzugleichen ist eine Anfrage, deren Antwort feststeht.
  /// Bei zehntausend Werken sind das zehntausend Anfragen für nichts, und
  /// genau daran ist der erste Abgleich nach dem Koppeln erstickt.
  ///
  /// Gefragt werden beide Seiten, sonst käme ein Lesezeichen, das drüben
  /// gesetzt wurde, nie herüber.
  Future<Iterable<String>> _worthSyncing(
    FundusLibrary vault,
    PeerConnection peer,
    FundusRemoteClient client,
    String libraryId,
  ) async {
    final worth = <String>{
      ...vault.worksWorthSyncing(),
      ...await client.worksWorthSyncing(libraryId),
    };
    // Und davon nur, wofür diese Gegenstelle zuständig ist: eine andere nach
    // den Werken einer dritten zu fragen wäre eine Runde 404er.
    final sources = _sources(vault, peer);
    worth.retainWhere((id) => library.workById(id) != null);
    if (sources.isEmpty) return worth;
    final sourceIds = {
      for (final source in sources)
        if (source.libraryId == libraryId) source.id,
    };
    return vault.worksInSources(worth, sourceIds);
  }

  /// Writes down what was agreed and what was decided.
  ///
  /// The baseline is the point the next run measures from; the journal is
  /// what a person reads when a position turns up where they did not leave
  /// it. Both belong to the library, not to this installation.
  Future<void> _record(
    FundusLibrary vault,
    PeerConnection peer,
    SyncReport report, {
    required String libraryId,
  }) async {
    if (vault.isReadOnly) return;
    await vault.saveSyncBaseline(peer.serverId, report.agreedMarks);
    if (report.confirmedCheckpoints.isNotEmpty &&
        identical(library.library, vault) &&
        settings.offlinePolicy.removeConsumed) {
      final sources = {
        for (final source in vault.listSources()) source.id: source,
      };
      final confirmed = <OfflineCheckpointReceipt>[];
      for (final entry in report.confirmedCheckpoints.entries) {
        final work = library.workById(entry.key);
        final current = vault.loadProgress(entry.key);
        final source = sources[work?.summary.sourceId];
        if (work == null ||
            current == null ||
            source?.kind != LibrarySourceKind.peer ||
            source!.baseUrl != peer.baseUrl ||
            source.libraryId != libraryId ||
            OfflineCheckpointReceipt.fingerprintOf(current) !=
                OfflineCheckpointReceipt.fingerprintOf(entry.value)) {
          continue;
        }
        confirmed.add(
          OfflineCheckpointReceipt(
            vaultId: vault.manifest.libraryId,
            sourceId: source.id,
            peerServerId: peer.serverId,
            peerCertificatePin: peer.certificateFingerprint,
            peerLibraryId: libraryId,
            deviceId: settings.deviceKey,
            workId: entry.key,
            fingerprint: OfflineCheckpointReceipt.fingerprintOf(current),
            confirmedAt: DateTime.now().toUtc(),
          ),
        );
      }
      if (confirmed.isNotEmpty) {
        await settings.saveOfflineCheckpointReceipts(confirmed);
        onCheckpointsConfirmed?.call();
      }
    }
    if (report.entries.isEmpty) return;
    final previous = await vault.loadSyncJournal(peer.serverId);
    await vault.saveSyncJournal(peer.serverId, [
      for (final entry in report.entries.reversed) entry.toJson(),
      ...previous,
    ]);
    _journal = null;
    journalRevision++;
  }

  /// The journal of the peer last synced with, newest first.
  int journalRevision = 0;
  List<SyncEntry>? _journal;

  List<SyncEntry> get journal =>
      _syncVault == null ? const [] : _journal ?? const [];

  /// Reads the journal for a peer. Held until the next sync writes to it.
  Future<List<SyncEntry>> loadJournal(PeerConnection peer) async {
    final vault = _syncVault;
    if (vault == null) return const [];
    final raw = await vault.loadSyncJournal(peer.serverId);
    if (!identical(vault, _syncVault)) return const [];
    final entries = [for (final entry in raw) SyncEntry.fromJson(entry)];
    _journal = entries;
    notifyListeners();
    return entries;
  }

  /// Turns a decision around: takes the other side's value after all.
  ///
  /// This is what makes „der neuere Stand gewinnt" bearable — the rule
  /// decides in the moment, and a person who disagrees can say so afterwards
  /// without hunting for the position by hand.
  Future<bool> revert(PeerConnection peer, SyncEntry entry) async {
    final vault = _syncVault;
    if (_busy ||
        vault == null ||
        vault.isReadOnly ||
        library.workById(entry.workId) == null) {
      return false;
    }
    _busy = true;
    _failure = null;
    notifyListeners();
    final client = _connect(peer);
    try {
      final libraryId = await _libraryIdForWork(
        peer,
        client,
        vault,
        entry.workId,
      );
      if (libraryId == null) return _finish(false);
      if (!entry.canRevert || libraryId != entry.libraryId) {
        _failure = 'Für diesen älteren Eintrag fehlt eine eindeutige Version.';
        return _finish(false);
      }
      final remote = await client.progress(libraryId, entry.workId);
      final current = vault.loadProgress(entry.workId);
      final winner = entry.choseRemote!
          ? entry.remotePosition!
          : entry.localPosition!;
      final previous = entry.choseRemote!
          ? entry.localPosition!
          : entry.remotePosition!;
      if (current == null ||
          current.revision != entry.localRevision ||
          remote == null ||
          remote.revision != entry.remoteRevision ||
          current.position.syncKey != winner.position.syncKey ||
          remote.position.withFileId(remote.fileId).syncKey !=
              winner.position.syncKey ||
          current.finished != winner.finished ||
          remote.finished != winner.finished) {
        _failure =
            'Der Stand wurde inzwischen geändert. Bitte erneut abgleichen.';
        return _finish(false);
      }
      final ack = await client.saveProgress(
        libraryId: libraryId,
        workId: entry.workId,
        fileId: previous.position.fileId!,
        position: previous.position,
        finished: previous.finished,
        deviceId: settings.deviceKey,
        deviceName: settings.deviceName,
        checkpoint: true,
        expectedRevision: remote.revision,
      );
      if (ack == null ||
          ack.position.withFileId(ack.fileId).syncKey !=
              previous.position.syncKey ||
          ack.finished != previous.finished ||
          vault.loadProgress(entry.workId)?.revision != current.revision) {
        _failure =
            'Die Rücknahme wurde nicht bestätigt. Bitte erneut abgleichen.';
        return _finish(false);
      }
      final saved = vault.saveMediaProgress(
        workId: entry.workId,
        fileId: previous.position.fileId!,
        position: previous.position,
        finished: previous.finished,
        deviceId: settings.deviceKey,
        deviceName: settings.deviceName,
        updatedAt: ack.updatedAt,
        checkpoint: true,
      );
      if (saved.position.syncKey != previous.position.syncKey ||
          saved.finished != previous.finished) {
        return _finish(false);
      }
      vault.clearProgressChoice(entry.workId);
      final baseline = Map.of(await vault.loadSyncBaseline(peer.serverId));
      baseline[entry.workId] = '${saved.position.syncKey}|${saved.finished}';
      await vault.saveSyncBaseline(peer.serverId, baseline);
      final entries = await vault.loadSyncJournal(peer.serverId);
      for (final row in entries) {
        if (row['work_id'] == entry.workId &&
            row['at'] == entry.at.toUtc().toIso8601String()) {
          row['decision'] = SyncDecision.reverted.name;
        }
      }
      await vault.saveSyncJournal(peer.serverId, entries);
      journalRevision++;
      library.refreshWork(entry.workId);
      return _finish(true);
    } on FundusRemoteException catch (error) {
      _failure = error.message;
    } on Object catch (error) {
      _failure = 'Das ließ sich nicht zurücknehmen: $error';
    } finally {
      client.close();
    }
    return _finish(false);
  }

  bool _finish(bool value) {
    _busy = false;
    notifyListeners();
    return value;
  }

  static String _naming(List<RemoteLibrary> libraries) => libraries.length == 1
      ? '„${libraries.single.name}"'
      : '${libraries.length} andere';

  /// Which library over there is the one open here.
  ///
  /// Two cases, and they are answered differently.
  ///
  /// A vault that mirrors this peer says so itself: it carries a source row
  /// for it naming the library the works came from. That is authoritative and
  /// costs no request.
  ///
  /// Otherwise this is a vault of its own, and the match is by the vault's id
  /// — not by name, and deliberately not by what a previous sync stored: a
  /// remembered id is wrong the moment the other side opens a different
  /// library, and writing a reading position into the wrong library is worse
  /// than not writing it.
  Future<String?> _libraryIdFor(
    PeerConnection peer,
    FundusRemoteClient client,
    FundusLibrary vault,
  ) async {
    // The pairing remembers the selected library. Re-querying the full
    // library list for every progress check is needlessly expensive on a
    // sleeping Mac and was the source of the 20-second mobile timeout.
    if (peer.libraryId.isNotEmpty) return peer.libraryId;
    final mirrored = vault
        .listSources()
        .where((source) => source.id == 'peer-${peer.serverId}')
        .firstOrNull;
    if (mirrored != null && mirrored.libraryId.isNotEmpty) {
      return mirrored.libraryId;
    }
    final libraries = await client.libraries();
    for (final candidate in libraries) {
      if (candidate.id == vault.manifest.libraryId) return candidate.id;
    }
    return null;
  }

  /// A shell vault can contain several sources from one server. Progress and
  /// annotations must follow the work's source instead of falling back to the
  /// first library remembered on the peer.
  Future<String?> _libraryIdForWork(
    PeerConnection peer,
    FundusRemoteClient client,
    FundusLibrary vault,
    String workId,
  ) async {
    final work = vault.workSummary(workId);
    if (work != null) {
      final source = vault
          .listSources()
          .where((candidate) => candidate.id == work.sourceId)
          .firstOrNull;
      if (source?.kind == LibrarySourceKind.peer &&
          source?.baseUrl == peer.baseUrl &&
          source!.libraryId.isNotEmpty) {
        return source.libraryId;
      }
    }
    return _libraryIdFor(peer, client, vault);
  }
}
