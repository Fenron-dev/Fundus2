import 'package:fundus_core/fundus_core.dart';

/// Immutable positions survive subsequent writes to either device.
final class SyncPosition {
  const SyncPosition(this.position, this.finished, this.revision);
  final MediaPosition position;
  final bool finished;
  final int revision;
  Map<String, Object?> toJson() => {
    'position': position.toJson(),
    'finished': finished,
    'revision': revision,
  };
  static SyncPosition? read(Object? data) {
    if (data is! Map || data['revision'] is! int || data['position'] is! Map) {
      return null;
    }
    try {
      final p = MediaPosition.fromJson(
        Map<String, Object?>.from(data['position'] as Map),
      );
      if (p.fileId == null || p.fileId!.isEmpty) return null;
      return SyncPosition(p, data['finished'] == true, data['revision'] as int);
    } on Object {
      return null;
    }
  }
}

/// What the sync decided about one work.
enum SyncDecision {
  /// The other side's state was newer and was taken.
  pulled('Von dort übernommen'),

  /// This side's state was newer and was sent.
  pushed('Dorthin gesendet'),

  /// Both sides had moved since they were last the same. One was chosen —
  /// the entry says which, and it can still be turned around.
  conflict('Beide geändert'),

  /// Nothing to do.
  unchanged('Unverändert'),

  /// The work does not exist on the other side.
  skipped('Dort nicht vorhanden'),

  /// Something went wrong for this work alone.
  reverted('Andere Position übernommen'),
  failed('Fehlgeschlagen');

  const SyncDecision(this.label);

  final String label;
}

/// One line of what happened, so that „der neuere Stand gewinnt" stops being
/// a rule applied in the dark.
///
/// A conflict is not a failure and does not stop anything: a position is not
/// mergeable, so something has to be chosen, and asking in the middle of a
/// sync would mean asking about works nobody is thinking about. It is
/// recorded instead, with both values, and can be turned around afterwards.
final class SyncEntry {
  const SyncEntry({
    required this.workId,
    required this.title,
    required this.decision,
    required this.at,
    this.mine,
    this.theirs,
    this.note,
    this.localPosition,
    this.remotePosition,
    this.choseRemote,
    this.localRevision,
    this.remoteRevision,
    this.libraryId,
  });

  factory SyncEntry.fromJson(Map<String, Object?> value) => SyncEntry(
    workId: '${value['work_id'] ?? ''}',
    title: '${value['title'] ?? ''}',
    decision: SyncDecision.values.firstWhere(
      (decision) => decision.name == value['decision'],
      orElse: () => SyncDecision.unchanged,
    ),
    at: DateTime.tryParse('${value['at'] ?? ''}') ?? DateTime.now(),
    mine: value['mine'] as String?,
    theirs: value['theirs'] as String?,
    note: value['note'] as String?,
    localPosition: SyncPosition.read(value['local_position']),
    remotePosition: SyncPosition.read(value['remote_position']),
    choseRemote: value['chose_remote'] as bool?,
    localRevision: value['local_revision'] as int?,
    remoteRevision: value['remote_revision'] as int?,
    libraryId: value['library_id'] as String?,
  );

  final String workId;
  final String title;
  final SyncDecision decision;
  final DateTime at;

  /// Where each side stood, in words. Kept as text rather than as numbers:
  /// this is a record for a person to read, and a chapter and a minute mean
  /// more than a float.
  final String? mine;
  final String? theirs;
  final String? note;
  final String? libraryId;
  final SyncPosition? localPosition, remotePosition;
  final bool? choseRemote;
  final int? localRevision, remoteRevision;
  bool get canRevert =>
      isConflict &&
      choseRemote != null &&
      localPosition != null &&
      remotePosition != null &&
      localRevision != null &&
      remoteRevision != null;

  bool get isConflict => decision == SyncDecision.conflict;

  Map<String, Object?> toJson() => {
    'work_id': workId,
    'title': title,
    'decision': decision.name,
    'at': at.toUtc().toIso8601String(),
    'mine': mine,
    'theirs': theirs,
    'note': note,
    'library_id': ?libraryId,
    'local_position': ?localPosition?.toJson(),
    'remote_position': ?remotePosition?.toJson(),
    'chose_remote': ?choseRemote,
    'local_revision': ?localRevision,
    'remote_revision': ?remoteRevision,
  };
}

/// What both sides agreed on last time, per work.
///
/// Without it there is no way to tell „the other side moved" from „both
/// moved": a comparison of two positions says which is further, never which
/// changed. This is the third point that makes a conflict visible.
final class SyncBaseline {
  const SyncBaseline(this.marks);

  factory SyncBaseline.fromJson(Map<String, String> value) =>
      SyncBaseline(Map.unmodifiable(value));

  final Map<String, String> marks;

  String? operator [](String workId) => marks[workId];

  SyncBaseline with_(String workId, String mark) =>
      SyncBaseline({...marks, workId: mark});

  Map<String, String> toJson() => marks;
}
