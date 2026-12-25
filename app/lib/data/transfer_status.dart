part of 'sync_controller.dart';

final class TransferStatus {
  const TransferStatus(
    this.peer,
    this.id,
    this.name,
    this.confirmed,
    this.pending,
    this.failed,
    this.indexFailed,
  );
  final PeerConnection peer;
  final String id, name;
  final DateTime? confirmed;
  final int pending;
  final Set<String> failed;
  final bool indexFailed;
  bool get needsRetry => indexFailed || failed.isNotEmpty;
  bool get current => confirmed != null && !needsRetry && pending == 0;
}

extension TransferChecks on SyncController {
  String _receiptKey(FundusLibrary vault, PeerConnection peer, String id) => [
    vault.manifest.libraryId,
    peer.serverId,
    peer.certificateFingerprint,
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
    final complete =
        report != null &&
        failed.isEmpty &&
        (only == null || old['full_attempt'] == true);
    await settings.saveTransferReceipt(key, {
      'marks': marks,
      'failed': failed.toList(),
      'index_failed': report == null && only == null,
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
    for (final peer in peers) {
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
        final pending = marks.entries.where((e) {
          final work = library.workById(e.key);
          return work != null &&
              (source == null || work.summary.sourceId == source.id) &&
              agreed[e.key] != e.value;
        }).length;
        final failed = (data['failed'] as List? ?? [])
            .whereType<String>()
            .where((id) => library.workById(id) != null)
            .toSet();
        result.add(
          TransferStatus(
            peer,
            target.key,
            source?.displayName ?? peer.name,
            DateTime.tryParse('${data['confirmed']}'),
            pending,
            failed,
            data['index_failed'] == true,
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
      onlyWorks: status.indexFailed ? null : status.failed,
    );
  }
}
