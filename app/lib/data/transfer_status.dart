part of 'sync_controller.dart';

final class TransferStatus {
  const TransferStatus(
    this.peer,
    this.id,
    this.name,
    this.confirmed,
    this.pending,
    this.failed,
    this.indexFailed, {
    this.queued = const {},
    this.blocked = const {},
    this.choices = const {},
    this.denied = false,
    this.missing = 0,
    this.cursor = 0,
    this.contact,
  });
  final Set<String> queued, blocked, choices;
  final bool denied;
  final int missing, cursor;
  final DateTime? contact;
  final PeerConnection peer;
  final String id, name;
  final DateTime? confirmed;
  final int pending;
  final Set<String> failed;
  final bool indexFailed;
  bool get needsRetry =>
      indexFailed || failed.isNotEmpty || blocked.isNotEmpty || missing > 0;
  bool get current =>
      confirmed != null &&
      !needsRetry &&
      pending == 0 &&
      queued.isEmpty &&
      choices.isEmpty;
}

extension TransferChecks on SyncController {
  String _receiptKey(FundusLibrary vault, PeerConnection peer, String id) => [
    vault.manifest.libraryId,
    _deviceKey(vault, peer),
    id,
  ].map(Uri.encodeComponent).join('/');

  Future<void> _saveTransfer(
    FundusLibrary vault,
    PeerConnection peer,
    String id,
    Map<String, String> before, {
    SyncReport? report,
    Set<String>? only,
    Set<String> attempted = const {},
    Set<String> missing = const {},
  }) async {
    final key = _receiptKey(vault, peer, id);
    final old = settings.transferReceipt(key);
    final marks = Map<String, String>.from(old['marks'] as Map? ?? {});
    final failed = only == null
        ? <String>{}
        : (old['failed'] as List? ?? []).whereType<String>().toSet();
    if (report != null) {
      failed.removeAll(attempted);
      failed.addAll(
        report.entries
            .where(
              (e) =>
                  e.decision == SyncDecision.failed ||
                  e.decision == SyncDecision.skipped,
            )
            .map((e) => e.workId),
      );
      if (only == null) marks.clear();
      // Confirm the exact input only. Changes made while a request was in
      // flight (including incoming merges) are checked again on the next pass.
      for (final work in attempted) {
        if (!failed.contains(work) && before[work] != null) {
          marks[work] = before[work]!;
        }
      }
    } else if (only != null) {
      failed.addAll(only);
    }
    if (_busy && report != null && failed.isEmpty) {
      final pullKey = 'pull-${_deviceKey(vault, peer)}:$id';
      final state = settings.syncState(pullKey);
      if (state['denied'] == true ||
          state['waiting'] != null ||
          state['pendingMarks'] != null) {
        state.remove('denied');
        for (final field in ['waiting', 'pendingMarks']) {
          if (state[field] case final List pending) {
            state[field] = pending
                .where((item) => !attempted.contains(item))
                .toList();
          }
        }
        await _saveSyncState(pullKey, state);
      }
    }
    final complete =
        report != null &&
        missing.isEmpty &&
        failed.isEmpty &&
        (only == null || old['full_attempt'] == true);
    await settings.saveTransferReceipt(key, {
      'marks': marks,
      'failed': failed.toList(),
      'missing': only == null ? missing.toList() : old['missing'],
      'index_failed': only == null
          ? report == null || missing.isNotEmpty
          : old['index_failed'] == true,
      'full_attempt': only == null
          ? report != null
          : old['full_attempt'] == true,
      'confirmed': complete
          ? DateTime.now().toUtc().toIso8601String()
          : old['confirmed'],
    });
  }

  Future<List<TransferStatus>> transferStatus() async {
    final vault = _syncVault;
    if (vault == null || peers.isEmpty) return [];
    final marks = await vault.syncDigests();
    if (!identical(vault, _syncVault)) return [];
    final result = <TransferStatus>[];
    final decisions = vault.worksWithProgressChoices();
    for (final peer in syncPeers) {
      final sources = _sources(vault, peer);
      final targets = {
        for (final source in sources) source.libraryId: source,
        if (sources.isEmpty)
          (peer.libraryId.isEmpty ? vault.manifest.libraryId : peer.libraryId):
              null,
      };
      for (final target in targets.entries) {
        final data = settings.transferReceipt(
          _receiptKey(vault, peer, target.key),
        );
        final agreed = data['marks'] as Map? ?? {};
        final source = target.value;
        bool belongs(String id) =>
            library.workById(id)?.summary.sourceId ==
            (source?.id ?? FundusDatabase.localSourceId);
        final queue = settings.syncState(_queueKey(vault, peer));
        final state = settings.syncState(
          'pull-${_deviceKey(vault, peer)}:${target.key}',
        );
        final contact = state['contact'] as int?;
        final missing = {
          ...(data['missing'] as List? ?? []).whereType<String>(),
          ...(state['waiting'] as List? ?? []).whereType<String>(),
          ...(state['pendingMarks'] as List? ?? []).whereType<String>(),
        }.where((id) => vault.workSummary(id) == null).length;
        final pending = marks.entries.where((e) {
          final work = library.workById(e.key);
          return work != null &&
              (source == null || work.summary.sourceId == source.id) &&
              agreed[e.key] != e.value;
        }).length;
        final failed = {
          ...(data['failed'] as List? ?? []).whereType<String>(),
          ...(state['waiting'] as List? ?? []).whereType<String>(),
          ...(state['pendingMarks'] as List? ?? []).whereType<String>(),
        }.where(belongs).toSet();
        result.add(
          TransferStatus(
            peer,
            target.key,
            source?.displayName ?? peer.name,
            DateTime.tryParse('${data['confirmed']}'),
            pending,
            failed,
            data['index_failed'] == true || state['denied'] == true,
            choices: decisions.where(belongs).toSet(),
            queued: queue.keys.where(belongs).toSet(),
            blocked: queue.keys
                .where(
                  (id) =>
                      belongs(id) &&
                      queue[id] is Map &&
                      (queue[id] as Map)['blocked'] == true,
                )
                .toSet(),
            missing: missing,
            denied: state['denied'] == true,
            cursor: state['cursor'] as int? ?? 0,
            contact: contact == null
                ? peer.lastSyncAt
                : DateTime.fromMillisecondsSinceEpoch(contact),
          ),
        );
      }
    }
    return result;
  }

  Future<SyncReport?> retryTransfer(TransferStatus status) {
    if (!status.needsRetry) return Future.value();
    return syncWith(
      status.peer,
      onlyLibrary: status.id,
      onlyWorks: status.indexFailed || status.missing > 0
          ? null
          : {...status.failed, ...status.blocked},
    );
  }
}

final class DeviceDifference {
  const DeviceDifference(
    this.id,
    this.title,
    this.labels,
    this.downloads, {
    this.personal = false,
    this.marksChanged = false,
    this.catalogue = false,
  });
  final String id, title;
  final List<String> labels;
  final Set<String> downloads;
  final bool personal, catalogue, marksChanged;
}

extension DeviceCompare on SyncController {
  Future<MarkConflict?> firstMarkConflict(
    TransferStatus status,
    String workId,
  ) async {
    final vault = _syncVault;
    final peer = status.peer;
    bool valid() =>
        identical(vault, _syncVault) &&
        library.workById(workId) != null &&
        syncPeers.any(
          (p) =>
              p.serverId == peer.serverId &&
              p.token == peer.token &&
              p.certificateFingerprint == peer.certificateFingerprint &&
              p.baseUrl == peer.baseUrl,
        );
    if (vault == null || vault.isReadOnly || !valid()) return null;
    final sources = _sources(vault, peer);
    final source = library.workById(workId)!.summary.sourceId;
    if (sources.isEmpty
        ? source != FundusDatabase.localSourceId
        : !sources.any((s) => s.id == source && s.libraryId == status.id)) {
      return null;
    }
    final client = _connect(peer);
    try {
      if (await _libraryIdForWork(peer, client, vault, workId) != status.id ||
          !valid()) {
        return null;
      }
      final there = await client.annotations(status.id, workId);
      if (!valid() || !there.supportsMarkIds) return null;
      final here = vault.loadAnnotations(workId);
      final active = {
        for (final m in [...there.bookmarks, ...there.highlights]) m.id: m,
      };
      for (final id in {...active.keys, ...there.deletedMarks.keys}) {
        final m = active[id];
        final remote = m?.fingerprint ?? there.deletedMarks[id]!;
        final local = here.versionOf(id) ?? here.deletedMarks[id];
        final deleted = here.deletedMarks.containsKey(id);
        if (!FundusId.isSafe(id) ||
            local == null ||
            local == remote ||
            (deleted && m == null)) {
          continue;
        }
        final localB = here.bookmarks.where((b) => b.id == id).firstOrNull;
        final localH = here.highlights.where((h) => h.id == id).firstOrNull;
        final created = m?.createdAt ?? DateTime.now();
        return (
          workId: workId,
          id: id,
          localVersion: local,
          remoteVersion: remote,
          localDeleted: deleted,
          remoteDeleted: m == null,
          description: [
            if (!deleted)
              'Hier · ${localB?.note ?? localH?.note ?? localB?.label ?? localH?.quote ?? localB?.displayPosition ?? "Marke"}',
            if (m != null)
              'Dort · ${m.note ?? m.label ?? m.quote ?? m.position.displayValue}',
          ].join('\n'),
          bookmark: m != null && m.quote == null
              ? LibraryBookmark(
                  id: id,
                  workId: workId,
                  fileId: m.fileId,
                  mediaPosition: m.position,
                  createdAt: created,
                  label: m.label,
                  note: m.note,
                )
              : null,
          highlight: m != null && m.quote != null
              ? LibraryHighlight(
                  id: id,
                  workId: workId,
                  fileId: m.fileId,
                  mediaPosition: m.position,
                  createdAt: created,
                  quote: m.quote!,
                  color: m.color ?? LibraryHighlight.defaultColor,
                  note: m.note,
                )
              : null,
        );
      }
      return null;
    } finally {
      client.close();
    }
  }

  Future<bool> decideMark(
    TransferStatus target,
    MarkConflict reviewed, {
    required bool keep,
  }) async {
    final vault = _syncVault;
    if (vault == null || _busy || _disposed) return false;
    final current = await firstMarkConflict(target, reviewed.workId);
    if (current == null ||
        !identical(vault, _syncVault) ||
        _busy ||
        _disposed ||
        reviewed.id != current.id ||
        reviewed.localVersion != current.localVersion ||
        reviewed.remoteVersion != current.remoteVersion ||
        reviewed.localDeleted != current.localDeleted ||
        reviewed.remoteDeleted != current.remoteDeleted) {
      return false;
    }
    if (!await vault.resolveMarkConflict(current, keep: keep)) return false;
    if (!identical(vault, _syncVault)) return false;
    library.refreshWork(current.workId);
    await enqueue(current.workId);
    return true;
  }

  /// Only an explicit preview contacts the peer. Neither catalogue nor
  /// annotations are imported by this read-only operation.
  Future<List<DeviceDifference>> compare(TransferStatus status) async {
    final vault = _syncVault;
    final peer = status.peer;
    bool valid() =>
        vault != null &&
        identical(vault, _syncVault) &&
        peers.any((p) => p.serverId == peer.serverId && p.token == peer.token);
    if (vault == null || !valid()) throw StateError('Verbindung geändert.');
    final source = _sources(
      vault,
      peer,
    ).where((s) => s.libraryId == status.id).firstOrNull;
    final client = _connect(peer);
    try {
      final names = <String, String>{};
      final remote = await client.catalogueIndex(status.id, preview: names);
      final worth = await client.worksWorthSyncing(status.id);
      if (!valid()) throw StateError('Verbindung geändert.');
      final here = await vault.syncSignatures();
      final there = client.remoteSignatures;
      final mirror = source == null
          ? const <String, String>{}
          : await vault.loadMirrorState(source.id);
      final local = {
        for (final w in library.works)
          if (w.summary.sourceId ==
              (source?.id ?? FundusDatabase.localSourceId))
            w.id: w.title,
      };
      final offline = await _missingFiles(
        vault,
        local.keys.toSet(),
        source != null,
      );
      if (!valid()) throw StateError('Verbindung geändert.');
      final rows = <DeviceDifference>[];
      for (final id in {...local.keys, ...remote.keys}) {
        if (!local.containsKey(id)) {
          if (names.containsKey(id) && vault.workSummary(id) == null) {
            rows.add(
              DeviceDifference(
                id,
                names[id]!,
                const ['Fehlt hier im Katalog'],
                const {},
                catalogue: true,
              ),
            );
          }
          continue;
        }
        if (library.workById(id) == null) continue;
        if (!remote.containsKey(id)) {
          rows.add(
            DeviceDifference(id, local[id]!, const [
              'Auf der Gegenstelle nicht verfügbar',
            ], const {}),
          );
          continue;
        }
        final changed = source != null && mirror[id] != remote[id];
        final positions =
            there != null && here[id]?.position != there[id]?.position;
        final marks = there != null && here[id]?.marks != there[id]?.marks;
        final legacy =
            there == null && (here.containsKey(id) || worth.contains(id));
        final files = offline[id] ?? const <String>{};
        final labels = [
          if (changed) 'Katalog aktualisieren',
          if (positions)
            here[id]?.position == null
                ? 'Stand fehlt hier'
                : there[id]?.position == null
                ? 'Stand fehlt dort'
                : 'Abweichender Stand',
          if (marks) 'Anmerkungen oder Bewertung weichen ab',
          if (legacy) 'Ältere Gegenstelle · Abgleich erforderlich',
          if (status.queued.contains(id)) 'Zum Senden vorgemerkt',
          if (status.failed.contains(id)) 'Übertragung fehlgeschlagen',
          if (status.choices.contains(id)) 'Position beim Öffnen auswählen',
          if (files.isNotEmpty) '${files.length} Dateien fehlen offline',
        ];
        if (labels.isNotEmpty) {
          rows.add(
            DeviceDifference(
              id,
              local[id]!,
              labels,
              source == null ? const {} : files,
              personal:
                  positions ||
                  marks ||
                  legacy ||
                  status.queued.contains(id) ||
                  status.failed.contains(id),
              catalogue: changed,
              marksChanged: marks,
            ),
          );
        }
      }
      return rows..sort((a, b) => a.title.compareTo(b.title));
    } finally {
      client.close();
    }
  }
}

Future<Map<String, Set<String>>> _missingFiles(
  FundusLibrary vault,
  Set<String> ids,
  bool remote,
) => vault.inspect((reader) async {
  final result = <String, Set<String>>{};
  for (final id in ids) {
    final local = remote
        ? null
        : {
            for (final track in reader.playbackTracks(id))
              track.fileId: track.absolutePath,
          };
    for (final file in reader.contentFiles(id)) {
      final path = file.offlinePath ?? local?[file.fileId];
      final stat = path == null || path.isEmpty
          ? null
          : await FileStat.stat(path);
      if (stat == null ||
          stat.type != FileSystemEntityType.file ||
          (file.sizeBytes > 0 && stat.size != file.sizeBytes)) {
        (result[id] ??= {}).add(file.fileId);
      }
    }
  }
  return result;
});
