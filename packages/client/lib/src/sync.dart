import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:fundus_core/fundus_core.dart';

import 'remote_client.dart';
import 'sync_journal.dart';

/// What one round of syncing changed.
final class SyncReport {
  const SyncReport({
    this.pulledProgress = 0,
    this.pushedProgress = 0,
    this.pulledMarks = 0,
    this.pushedMarks = 0,
    this.skipped = 0,
    this.failures = const [],
    this.entries = const [],
    this.agreedMarks = const {},
    this.confirmedCheckpoints = const {},
  });

  factory SyncReport.combine(Iterable<SyncReport> reports) {
    final parts = reports.toList();
    return SyncReport(
      pulledProgress: parts.fold(0, (n, r) => n + r.pulledProgress),
      pushedProgress: parts.fold(0, (n, r) => n + r.pushedProgress),
      pulledMarks: parts.fold(0, (n, r) => n + r.pulledMarks),
      pushedMarks: parts.fold(0, (n, r) => n + r.pushedMarks),
      skipped: parts.fold(0, (n, r) => n + r.skipped),
      failures: [for (final r in parts) ...r.failures],
      entries: [for (final r in parts) ...r.entries],
      agreedMarks: {for (final r in parts) ...r.agreedMarks},
      confirmedCheckpoints: {for (final r in parts) ...r.confirmedCheckpoints},
    );
  }
  final int pulledProgress;
  final int pushedProgress;
  final int pulledMarks;
  final int pushedMarks;

  /// Works the other side does not have. Not a failure: two libraries are
  /// allowed to differ.
  final int skipped;
  final List<String> failures;

  /// What was decided, work by work. The rule is „the newer write wins"; this
  /// is what makes that visible instead of leaving it to be guessed at.
  final List<SyncEntry> entries;

  /// The decisions worth a second look.
  List<SyncEntry> get conflicts =>
      entries.where((entry) => entry.isConflict).toList(growable: false);

  /// Where both sides ended up, per work — the baseline for the next run.
  final Map<String, String> agreedMarks;
  final Map<String, LibraryPlaybackProgress> confirmedCheckpoints;

  bool get changedAnything =>
      pulledProgress > 0 ||
      pushedProgress > 0 ||
      pulledMarks > 0 ||
      pushedMarks > 0;

  String get summary {
    if (failures.isNotEmpty && !changedAnything) {
      return 'Abgleich fehlgeschlagen: ${failures.first}';
    }
    if (skipped > 0 && !changedAnything) {
      return skipped == 1
          ? 'Ein Werk nicht abgeglichen.'
          : '$skipped Werke nicht abgeglichen.';
    }
    if (!changedAnything) return 'Nichts zu tun — alles war schon gleich.';
    final parts = <String>[
      if (pulledProgress > 0)
        pulledProgress == 1
            ? '1 Stand geholt'
            : '$pulledProgress Stände geholt',
      if (pushedProgress > 0)
        pushedProgress == 1
            ? '1 Stand gesendet'
            : '$pushedProgress Stände gesendet',
      if (pulledMarks > 0)
        pulledMarks == 1 ? '1 Marke geholt' : '$pulledMarks Marken geholt',
      if (skipped > 0) '$skipped übersprungen',
      if (pushedMarks > 0)
        pushedMarks == 1 ? '1 Marke gesendet' : '$pushedMarks Marken gesendet',
    ];
    final tail = failures.isEmpty ? '' : ' · ${failures.length} Fehler';
    return '${parts.join(', ')}$tail';
  }

  SyncReport _add({
    int pulledProgress = 0,
    int pushedProgress = 0,
    int pulledMarks = 0,
    int pushedMarks = 0,
    int skipped = 0,
    String? failure,
    SyncEntry? entry,
  }) => SyncReport(
    pulledProgress: this.pulledProgress + pulledProgress,
    pushedProgress: this.pushedProgress + pushedProgress,
    pulledMarks: this.pulledMarks + pulledMarks,
    pushedMarks: this.pushedMarks + pushedMarks,
    skipped: this.skipped + skipped,
    failures: failure == null ? failures : (failures..add(failure)),
    entries: entry == null ? entries : (entries..add(entry)),
    agreedMarks: agreedMarks,
    confirmedCheckpoints: confirmedCheckpoints,
  );
}

/// Bringing two Fundus installations to the same reading state.
///
/// What is synced is what a person carries between devices: where they are in
/// a work, and the marks and notes they left. Not the files, not the
/// catalogue — a work exists on both sides or it does not, and where it does
/// not there is nothing to reconcile.
///
/// The rule is deliberately the simplest one that is defensible: **the newer
/// write wins**, per work. Reading positions are not mergeable — being at
/// minute 12 on one device and minute 40 on another has no middle that means
/// anything — so a rule that picks is better than a dialog nobody reads.
/// Marks are different: they add up rather than replace, so both sides keep
/// everything either side has.
final class FundusSync {
  FundusSync({
    required this.library,
    required this.client,
    required this.libraryId,
    required this.deviceId,
    this.deviceName = '',
    this.peerName = '',
    this.baseline = const SyncBaseline({}),
    this.inlineMarks = const {},
    this.checkpointConfirmationsRequired = const {},
  }) : _agreed = Map.of(baseline.marks);

  /// What both sides agreed on last time, per work. Without it a comparison
  /// of two positions cannot tell „the other one moved" from „both moved".
  final SyncBaseline baseline;
  final Map<String, String> _agreed;
  Map<String, String> _titles = const {};
  final Map<String, RemoteAnnotations> inlineMarks;
  final Set<String> checkpointConfirmationsRequired;
  final Map<String, LibraryPlaybackProgress> _confirmed = {};

  final FundusLibrary library;
  final FundusRemoteClient client;

  /// The library on the other side that answers for this vault.
  final String libraryId;
  final String deviceId;

  /// Human-readable name sent with local writes and retained when a remote
  /// position is mirrored into this vault.
  final String deviceName;

  /// What the machine on the other side calls itself.
  ///
  /// „mac" is an answer to „welchen Stand willst du?"; a device id is not.
  final String peerName;

  /// Reconciles every work of the local vault.
  Future<SyncReport> run({
    Iterable<String>? workIds,
    bool marksOnly = false,
    Map<String, ({String? position, String? marks})>? localSignatures,
  }) async {
    if (library.isReadOnly || !library.isPrimaryProfile) {
      throw const FundusRemoteException(
        'Abgleich nur im beschreibbaren Standardprofil möglich.',
      );
    }
    var report = SyncReport(entries: <SyncEntry>[], failures: <String>[]);
    final List<String> ids;
    if (workIds == null) {
      _titles = {for (final work in library.listWorks()) work.id: work.title};
      ids = _titles.keys.toList();
    } else {
      ids = workIds.toList(growable: false);
      _titles = library.workTitles(ids);
    }
    final remote = client.remoteSignatures;
    final positionsEqual = <String>{}, marksEqual = <String>{};
    final initial = <String>[];
    if (remote != null && localSignatures != null) {
      for (final id in ids) {
        final here = localSignatures[id], there = remote[id];
        if (here?.marks == there?.marks) marksEqual.add(id);
        if (checkpointConfirmationsRequired.contains(id)) continue;
        if (here?.position == there?.position) {
          positionsEqual.add(id);
          if (here?.position != null && !baseline.marks.containsKey(id)) {
            final mine = library.loadProgress(id);
            if (mine != null) _remember(id, mine);
          }
        } else if (there?.position == null &&
            client.supportsBatch &&
            marksEqual.contains(id)) {
          initial.add(id);
        }
      }
      if (initial.length > 1) {
        for (var start = 0; start < initial.length; start += 25) {
          final rows = [
            for (final id in initial.skip(start).take(25))
              ?library.loadProgress(id),
          ];
          if (rows.isEmpty) continue;
          final saved = await client.sendNewProgress(
            libraryId,
            rows,
            deviceId,
            deviceName,
          );
          for (final row in rows) {
            positionsEqual.add(row.workId);
            final accepted = saved[row.workId];
            if (accepted == null || !_samePlace(row, accepted)) {
              await _preserveConcurrent(row.workId);
              report = report._add(
                failure: 'Stand nicht bestätigt. Bitte erneut vergleichen.',
                entry: _entry(row.workId, SyncDecision.failed),
              );
              continue;
            }
            report = report._add(
              pushedProgress: 1,
              entry: _entry(row.workId, SyncDecision.pushed, mine: row),
            );
          }
        }
      }
    }
    for (final workId in ids) {
      if (positionsEqual.contains(workId) && marksEqual.contains(workId)) {
        continue;
      }
      try {
        report = await _syncWork(
          workId,
          report,
          position: !marksOnly && !positionsEqual.contains(workId),
          marks: !marksEqual.contains(workId),
        );
      } on FundusRemoteException catch (error) {
        // One work that cannot be reconciled must not stop the rest; a
        // library where the other side is missing half the works would
        // otherwise never sync at all.
        if (error.statusCode == 404) {
          report = report._add(
            skipped: 1,
            entry: _entry(workId, SyncDecision.skipped),
          );
          continue;
        }
        report = report._add(
          failure: error.message,
          entry: _entry(workId, SyncDecision.failed, note: error.message),
        );
        if (!error.isTransient && error.statusCode == 401) {
          // The remaining works were not attempted. Retain them for retry.
          var rest = false;
          for (final pending in ids) {
            if (rest) {
              report = report._add(
                entry: _entry(pending, SyncDecision.skipped),
                skipped: 1,
              );
            }
            if (pending == workId) rest = true;
          }
          break;
        }
      }
    }
    // What both sides hold now, for the next run to measure from.
    return SyncReport(
      pulledProgress: report.pulledProgress,
      pushedProgress: report.pushedProgress,
      pulledMarks: report.pulledMarks,
      pushedMarks: report.pushedMarks,
      skipped: report.skipped,
      failures: List.unmodifiable(report.failures),
      entries: List.unmodifiable(report.entries),
      agreedMarks: Map.unmodifiable(_agreed),
      confirmedCheckpoints: Map.unmodifiable(_confirmed),
    );
  }

  Future<SyncReport> _syncWork(
    String workId,
    SyncReport report, {
    required bool position,
    required bool marks,
  }) async {
    final result = position ? await _syncProgress(workId, report) : report;
    if (!marks) return result;
    try {
      return await _syncMarks(workId, result);
    } on FundusRemoteException catch (error) {
      return result._add(
        failure: error.message,
        entry: _entry(workId, SyncDecision.failed, note: error.message),
      );
    }
  }

  /// Reconciles one work's reading position.
  ///
  /// Three points, not two. Comparing two positions says which is further
  /// along; it never says which one *moved*. The baseline — what both sides
  /// agreed on last time — is what turns „one of these is newer" into „both
  /// of these changed", which is the only case worth calling a conflict.
  ///
  /// A conflict still resolves rather than stopping: a position is not
  /// mergeable, and asking in the middle of a sync would mean asking about
  /// works nobody is thinking about. It is written into the journal with
  /// both values, and can be turned around afterwards.
  Future<SyncReport> _syncProgress(String workId, SyncReport report) async {
    final mine = library.loadProgress(workId);
    final theirs = await client.progress(libraryId, workId);
    if (library.loadProgress(workId)?.revision != mine?.revision) {
      throw const FundusRemoteException(
        'Stand während des Abgleichs geändert. Bitte erneut versuchen.',
      );
    }
    final base = baseline[workId];

    if (theirs == null) {
      if (mine == null) return report;
      await _push(workId, mine, expectedRevision: 0);
      return report._add(
        pushedProgress: 1,
        entry: _entry(workId, SyncDecision.pushed, mine: mine),
      );
    }
    if (mine == null) {
      _pull(workId, theirs);
      return report._add(
        pulledProgress: 1,
        entry: _entry(workId, SyncDecision.pulled, theirs: theirs),
      );
    }

    // The same write coming back is not a change.
    if (_samePlace(mine, theirs)) {
      // An autosave at this position does not prove the closing checkpoint
      // was saved. Explicit cleanup opt-in requests a durable acknowledgement.
      if (checkpointConfirmationsRequired.contains(workId) &&
          mine.checkpoint &&
          mine.deviceId == deviceId) {
        await _push(workId, mine, expectedRevision: theirs.revision);
        _remember(workId, mine);
        return report._add(
          pushedProgress: 1,
          entry: _entry(workId, SyncDecision.pushed, mine: mine),
        );
      }
      _remember(workId, mine);
      return report;
    }

    final mineMark = _markOf(mine);
    final theirsMark = _markOfRemote(theirs);

    // Whoever wrote last, and where that is a draw, whoever is further along
    // — that one has most likely actually read it.
    bool takeTheirs() =>
        theirs.updatedAt.isAfter(mine.updatedAt.toUtc()) ||
        (!mine.updatedAt.toUtc().isAfter(theirs.updatedAt) &&
            (theirs.position.numericValue ?? 0) >
                (mine.position.numericValue ?? 0));

    // No baseline: these two have never been reconciled, so there is no third
    // point and nothing to call a conflict. The old rule, and no drama.
    if (base == null) {
      if (takeTheirs()) {
        _keepAsQuestion(workId, mine);
        _pull(workId, theirs);
        return report._add(
          pulledProgress: 1,
          entry: _entry(
            workId,
            SyncDecision.pulled,
            mine: mine,
            theirs: theirs,
          ),
        );
      }
      _keepAsQuestion(workId, theirs);
      await _push(workId, mine, expectedRevision: theirs.revision);
      return report._add(
        pushedProgress: 1,
        entry: _entry(workId, SyncDecision.pushed, mine: mine, theirs: theirs),
      );
    }

    final mineMoved = base != mineMark;
    final theirsMoved = base != theirsMark;

    // Only one side moved: nothing to weigh up.
    if (!mineMoved) {
      _pull(workId, theirs);
      return report._add(
        pulledProgress: 1,
        entry: _entry(workId, SyncDecision.pulled, mine: mine, theirs: theirs),
      );
    }
    if (!theirsMoved) {
      await _push(workId, mine, expectedRevision: theirs.revision);
      return report._add(
        pushedProgress: 1,
        entry: _entry(workId, SyncDecision.pushed, mine: mine, theirs: theirs),
      );
    }

    // Both moved since they last agreed. Something has to be chosen — a
    // position is not mergeable — but it is written down as contested.
    final chooseTheirs = takeTheirs();
    int? remoteRevision = theirs.revision;
    if (chooseTheirs) {
      _keepAsQuestion(workId, mine);
      _pull(workId, theirs);
    } else {
      _keepAsQuestion(workId, theirs);
      remoteRevision = await _push(
        workId,
        mine,
        expectedRevision: theirs.revision,
      );
    }
    return report._add(
      pulledProgress: chooseTheirs ? 1 : 0,
      pushedProgress: chooseTheirs ? 0 : 1,
      entry: _entry(
        workId,
        SyncDecision.conflict,
        choseRemote: chooseTheirs,
        remoteRevision: remoteRevision,
        mine: mine,
        theirs: theirs,
        note: chooseTheirs
            ? 'Der Stand von dort wurde übernommen.'
            : 'Der Stand von hier wurde gesendet.',
      ),
    );
  }

  /// Keeps the position that lost, as a question for when the work is opened.
  ///
  /// Something has to be chosen during a sync — a position is not mergeable,
  /// and asking about works nobody is thinking about is not asking. But the
  /// side that lost is exactly what someone would want to be asked about, so
  /// it is written down rather than dropped, and the question is put at the
  /// moment it means something: pressing play.
  void _keepAsQuestion(String workId, Object losing) {
    if (library.isReadOnly) return;
    final choice = switch (losing) {
      LibraryPlaybackProgress value => LibraryProgressChoice(
        workId: workId,
        position: value.position,
        fileId: value.fileId,
        finished: value.finished,
        deviceId: value.deviceId,
        deviceName: value.deviceName.trim().isNotEmpty
            ? value.deviceName
            : value.deviceId == deviceId
            ? deviceName
            : '',
        updatedAt: value.updatedAt,
        recordedAt: DateTime.now().toUtc(),
      ),
      RemoteProgress value => LibraryProgressChoice(
        workId: workId,
        position: value.position,
        fileId: value.fileId,
        finished: value.finished,
        deviceId: value.deviceId.isEmpty ? libraryId : value.deviceId,
        deviceName: value.deviceName.trim().isEmpty
            ? peerName
            : value.deviceName,
        updatedAt: value.updatedAt,
        recordedAt: DateTime.now().toUtc(),
      ),
      _ => null,
    };
    if (choice == null) return;
    try {
      library.recordProgressChoice(choice);
    } on Object {
      // A question that cannot be written down is not worth failing a sync
      // over; the decision itself already stands.
    }
  }

  /// A short, comparable description of where a side stands.
  ///
  /// It has to change whenever the position does and stay identical when it
  /// does not — the whole baseline rests on that.
  static String _markOf(LibraryPlaybackProgress value) =>
      '${value.position.withFileId(value.fileId).syncKey}|${value.finished}';

  static String _markOfRemote(RemoteProgress value) =>
      '${value.position.withFileId(value.fileId).syncKey}|${value.finished}';

  void _remember(String workId, LibraryPlaybackProgress value) =>
      _agreed[workId] = _markOf(value);

  /// Where the two sides ended up, for the next run to compare against.
  Map<String, String> get agreed => Map.unmodifiable(_agreed);

  SyncEntry _entry(
    String workId,
    SyncDecision decision, {
    LibraryPlaybackProgress? mine,
    RemoteProgress? theirs,
    String? note,
    bool? choseRemote,
    int? remoteRevision,
  }) {
    // Whatever was decided is what both sides hold now, so that is the point
    // the next run measures from.
    final settled = switch (decision) {
      SyncDecision.pulled => theirs == null ? null : _markOfRemote(theirs),
      SyncDecision.pushed => mine == null ? null : _markOf(mine),
      SyncDecision.conflict =>
        choseRemote == true
            ? (theirs == null ? null : _markOfRemote(theirs))
            : (mine == null ? null : _markOf(mine)),
      _ => null,
    };
    if (settled != null) _agreed[workId] = settled;

    return SyncEntry(
      workId: workId,
      title: _titles[workId] ?? workId,
      libraryId: libraryId,
      choseRemote: choseRemote,
      remoteRevision: remoteRevision,
      localRevision: choseRemote == null
          ? null
          : library.loadProgress(workId)?.revision,
      localPosition: choseRemote == null || mine == null
          ? null
          : SyncPosition(
              mine.position.withFileId(mine.fileId),
              mine.finished,
              mine.revision,
            ),
      remotePosition: choseRemote == null || theirs == null
          ? null
          : SyncPosition(
              theirs.position.withFileId(theirs.fileId),
              theirs.finished,
              theirs.revision,
            ),
      decision: decision,
      at: DateTime.now(),
      mine: mine == null ? null : _describe(mine.position),
      theirs: theirs == null ? null : _describe(theirs.position),
      note: note,
    );
  }

  /// A position in words. „Minute 42" is a thing a person can weigh up;
  /// „2520.0" is not.
  static String _describe(MediaPosition position) => switch (position.kind) {
    MediaPositionKind.time => _time(position.numericValue ?? 0),
    MediaPositionKind.page => 'Seite ${(position.numericValue ?? 0).round()}',
    _ =>
      position.label ??
          (position.numericValue == null
              ? 'Anfang'
              : '${(position.numericValue! * 100).round()} %'),
  };

  static String _time(double seconds) {
    final whole = seconds.round();
    final hours = whole ~/ 3600;
    final minutes = (whole % 3600) ~/ 60;
    if (hours > 0) return '$hours h $minutes min';
    return '$minutes min';
  }

  static bool _samePlace(LibraryPlaybackProgress mine, RemoteProgress theirs) =>
      _markOf(mine) == _markOfRemote(theirs);

  void _pull(String workId, RemoteProgress theirs) {
    if (library.isReadOnly) return;
    library.saveMediaProgress(
      workId: workId,
      fileId: theirs.fileId ?? '',
      position: theirs.position,
      finished: theirs.finished,
      // The write keeps the name of the device it came from, so the history
      // still shows where a jump came from.
      deviceId: theirs.deviceId.isEmpty ? deviceId : theirs.deviceId,
      deviceName: theirs.deviceName.trim().isEmpty
          ? peerName
          : theirs.deviceName,
      // Und mit dem Zeitpunkt, an dem der Stand entstanden ist. Sonst sieht
      // jedes Gerät seine eigene Reihenfolge unter „Zuletzt gesehen": nicht
      // wann etwas lief, sondern wann es hier ankam.
      updatedAt: theirs.updatedAt,
    );
  }

  Future<void> _preserveConcurrent(String workId) async {
    try {
      final latest = await client.progress(libraryId, workId);
      final mine = library.loadProgress(workId);
      if (latest != null && mine != null && !_samePlace(mine, latest)) {
        _keepAsQuestion(workId, latest);
      }
    } on FundusRemoteException {
      // The unconfirmed write remains pending for the next reconciliation.
    }
  }

  Future<int?> _push(
    String workId,
    LibraryPlaybackProgress mine, {
    int? expectedRevision,
  }) async {
    final confirm =
        checkpointConfirmationsRequired.contains(workId) &&
        mine.checkpoint &&
        mine.deviceId == deviceId;
    final RemoteProgress? acknowledged;
    try {
      acknowledged = await client.saveProgress(
        operationId: sha256
            .convert(
              utf8.encode(
                jsonEncode([
                  deviceId,
                  libraryId,
                  workId,
                  mine.operationId,
                  mine.revision,
                  mine.updatedAt.millisecondsSinceEpoch,
                  expectedRevision,
                  confirm,
                ]),
              ),
            )
            .toString(),
        libraryId: libraryId,
        workId: workId,
        fileId: mine.fileId ?? '',
        position: mine.position,
        finished: mine.finished,
        deviceId: deviceId,
        deviceName: deviceName,
        updatedAt: mine.updatedAt,
        checkpoint: mine.checkpoint,
        confirmCheckpoint: confirm,
        expectedRevision: expectedRevision,
      );
    } on FundusRemoteException catch (error) {
      if (error.statusCode == 409) await _preserveConcurrent(workId);
      rethrow;
    }
    if (acknowledged == null ||
        acknowledged.workId != workId ||
        !_samePlace(mine, acknowledged)) {
      throw const FundusRemoteException(
        'Stand nicht bestätigt. Bitte erneut vergleichen.',
        statusCode: 409,
      );
    }
    if (confirm &&
        acknowledged.checkpointPersisted &&
        acknowledged.checkpoint &&
        acknowledged.deviceId == deviceId &&
        acknowledged.workId == workId &&
        acknowledged.revision > 0 &&
        _samePlace(mine, acknowledged)) {
      _confirmed[workId] = mine;
    }
    // A legacy peer may confirm the position without guaranteeing a
    // portable checkpoint. Only _confirmed grants cleanup permission.
    return acknowledged.revision;
  }

  Future<SyncReport> _syncMarks(String workId, SyncReport report) async {
    final mine = library.loadAnnotations(workId);
    final theirs =
        inlineMarks[workId] ?? await client.annotations(libraryId, workId);

    var result = report;

    // Never infer deletion from absence. A tombstone is valid only for the
    // exact version that was removed, so a concurrent edit survives.
    if (!theirs.supportsMarkIds && mine.deletedMarks.isNotEmpty) {
      throw const FundusRemoteException(
        'Bitte die Gegenstelle für gelöschte Marken aktualisieren.',
        statusCode: 409,
      );
    }
    final remoteMarks = {
      for (final mark in [...theirs.bookmarks, ...theirs.highlights])
        mark.id: mark,
    };
    const conflict = FundusRemoteException(
      'Marke auf beiden Geräten unterschiedlich geändert. Bitte prüfen.',
      statusCode: 409,
    );
    for (final item in theirs.deletedMarks.entries) {
      if (mine.deletedMarks.containsKey(item.key)) continue;
      if (!await library.applyMarkDeletion(workId, item.key, item.value)) {
        throw conflict;
      }
      result = result._add(pulledMarks: 1);
    }
    for (final item in mine.deletedMarks.entries) {
      if (theirs.deletedMarks.containsKey(item.key)) continue;
      final other = remoteMarks[item.key];
      if (other != null && other.fingerprint != item.value) throw conflict;
      await client.removeMark(libraryId, workId, item.key, item.value);
      result = result._add(pushedMarks: 1);
    }
    final localMarks = {
      for (final b in mine.bookmarks) b.id: _fingerprintOf(b),
      for (final h in mine.highlights) h.id: _fingerprintOfHighlight(h),
    };
    final legacyLocal = localMarks.values.toSet();
    final legacyRemote = remoteMarks.values.map((m) => m.fingerprint).toSet();
    for (final mark in remoteMarks.values) {
      if (mine.deletedMarks.containsKey(mark.id)) continue;
      if (localMarks.containsKey(mark.id)) {
        if (localMarks[mark.id] != mark.fingerprint) throw conflict;
        continue;
      }
      if (!theirs.supportsMarkIds && legacyLocal.contains(mark.fingerprint)) {
        continue;
      }
      final id = theirs.supportsMarkIds ? mark.id : null;
      if (id != null && !library.canInsertMark(id)) throw conflict;
      if (mark.quote == null) {
        await library.addMediaBookmark(
          workId: workId,
          id: id,
          createdAt: mark.createdAt,
          fileId: mark.fileId ?? '',
          position: mark.position,
          label: mark.label,
          note: mark.note,
        );
      } else {
        await library.addTextHighlight(
          workId: workId,
          id: id,
          createdAt: mark.createdAt,
          fileId: mark.fileId ?? '',
          position: mark.position,
          quote: mark.quote!,
          color: mark.color ?? '#FFF176',
          note: mark.note,
        );
      }
      result = result._add(pulledMarks: 1);
    }
    bool send(String id) =>
        !theirs.deletedMarks.containsKey(id) &&
        !remoteMarks.containsKey(id) &&
        (theirs.supportsMarkIds || !legacyRemote.contains(localMarks[id]));
    for (final b in mine.bookmarks.where((b) => send(b.id))) {
      await client.saveBookmark(
        libraryId: libraryId,
        workId: workId,
        id: b.id,
        createdAt: b.createdAt,
        fileId: b.fileId ?? '',
        position: b.mediaPosition,
        label: b.label,
        note: b.note,
      );
      result = result._add(pushedMarks: 1);
    }
    for (final h in mine.highlights.where((h) => send(h.id))) {
      await client.saveHighlight(
        libraryId: libraryId,
        workId: workId,
        id: h.id,
        createdAt: h.createdAt,
        fileId: h.fileId ?? '',
        position: h.mediaPosition,
        quote: h.quote,
        color: h.color,
        note: h.note,
      );
      result = result._add(pushedMarks: 1);
    }

    final localNotes = {for (final n in mine.notes) n.id: n};
    final remoteNotes = {for (final n in theirs.notes) n.id: n};
    if (!library.isReadOnly) {
      for (final note in theirs.notes) {
        if (localNotes.containsKey(note.id)) {
          if (localNotes[note.id]!.markdown != note.markdown) throw conflict;
          continue;
        }
        await library.saveWorkNote(
          workId,
          note.markdown,
          id: note.id,
          createdAt: note.createdAt,
        );
        result = result._add(pulledMarks: 1);
      }
    }
    for (final note in mine.notes) {
      if (remoteNotes.containsKey(note.id)) continue;
      if (!theirs.supportsNoteIds) {
        throw const FundusRemoteException(
          'Bitte die Gegenstelle für Werknotizen aktualisieren.',
        );
      }
      await client.saveNote(libraryId: libraryId, workId: workId, note: note);
      result = result._add(pushedMarks: 1);
    }

    // Merge current votes and durable deletions by their original timestamp.
    // On a tie deletion wins, then a deterministic vote ordering.
    final local = <String, RemoteRating>{
      for (final r in mine.ratings)
        r.fileId ?? '': RemoteRating(
          fileId: r.fileId,
          value: r.value,
          updatedAt: r.updatedAt,
        ),
      for (final d in mine.deletedRatings.entries)
        d.key: RemoteRating(
          fileId: d.key.isEmpty ? null : d.key,
          value: 0,
          updatedAt: d.value,
        ),
    };
    final remote = {for (final r in theirs.ratings) r.fileId ?? '': r};
    for (final key in {...local.keys, ...remote.keys}) {
      final a = local[key], b = remote[key];
      final at = a?.updatedAt?.millisecondsSinceEpoch ?? 0,
          bt = b?.updatedAt?.millisecondsSinceEpoch ?? 0;
      if (a != null && b != null && a.value == b.value && at == bt) continue;
      int rank(int v) => v == 0 ? 2 : v;
      final pull =
          b != null &&
          (a == null || bt > at || (at == bt && rank(b.value) > rank(a.value)));
      if (pull) {
        if (library.isReadOnly) continue;
        if (b.value == 0) {
          await library.deleteRating(
            workId: workId,
            fileId: b.fileId,
            updatedAt: b.updatedAt,
          );
        } else {
          await library.setRating(
            workId: workId,
            fileId: b.fileId,
            value: b.value,
            updatedAt: b.updatedAt,
          );
        }
        result = result._add(pulledMarks: 1);
      } else if (a != null) {
        if (a.value == 0) {
          if (!theirs.supportsDeletions) {
            throw const FundusRemoteException(
              'Bitte die Gegenstelle für gelöschte Bewertungen aktualisieren.',
            );
          }
          await client.deleteRating(
            libraryId: libraryId,
            workId: workId,
            fileId: a.fileId,
            updatedAt: a.updatedAt,
          );
        } else {
          await client.saveRating(
            libraryId: libraryId,
            workId: workId,
            fileId: a.fileId,
            value: a.value,
            updatedAt: a.updatedAt,
          );
        }
        result = result._add(pushedMarks: 1);
      }
    }

    return result;
  }

  /// The same rule the remote side uses, applied to a local mark.
  static String _fingerprintOf(LibraryBookmark bookmark) => RemoteMark(
    id: bookmark.id,
    fileId: bookmark.fileId,
    position: bookmark.mediaPosition,
    label: bookmark.label,
    note: bookmark.note,
  ).fingerprint;

  static String _fingerprintOfHighlight(LibraryHighlight highlight) =>
      RemoteMark(
        id: highlight.id,
        fileId: highlight.fileId,
        position: highlight.mediaPosition,
        quote: highlight.quote,
        note: highlight.note,
        color: highlight.color,
      ).fingerprint;
}
