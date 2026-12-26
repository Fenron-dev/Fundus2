import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:sqlite3/sqlite3.dart';
import 'package:crypto/crypto.dart';

import '../import/abs_importer.dart';
import '../import/document_importer.dart';
import '../library/remote_catalogue.dart';
import '../library/work_annotations.dart';
import '../model/fundus_id.dart';
import '../model/podcast_subscription.dart';
import '../model/usage_summary.dart';
import '../model/content_updates.dart';
import '../model/library_playlist.dart';
import '../model/library_source.dart';
import '../model/media_position.dart';
import '../model/metadata_history.dart';
import '../model/metadata_history_policy.dart';
import '../model/metadata_image.dart';
import '../model/person_role.dart';
import '../model/person_profile.dart';
import '../model/playback_session.dart';
import '../model/work_property.dart';
import '../playback/library_playback.dart';
import '../publication/publication_manifest.dart';
import '../scan/library_scanner.dart';
import '../scan/audio_technical_metadata.dart';
import '../video/video_metadata.dart';

part 'schema_migrations.dart';
part 'schema_tables.dart';

/// The row changed after it was read by the caller.
final class ProgressChanged implements Exception {
  const ProgressChanged();
}

void _probeFileWorker(({String path, SendPort replyTo}) request) {
  Database? database;
  var healthy = false;
  try {
    database = sqlite3.open(request.path, mode: OpenMode.readOnly);
    database.execute('PRAGMA busy_timeout = 1000');
    database.select('SELECT name FROM sqlite_master LIMIT 1');
    healthy = true;
  } on SqliteException catch (error) {
    // A live writer may briefly hold the database lock. That is not a lost
    // network share and must not trigger a host reopen.
    healthy = error.resultCode == 5 || error.resultCode == 6;
  } on Object {
    healthy = false;
  } finally {
    database?.close();
  }
  request.replyTo.send(healthy);
}

final class LibraryWorkSummary {
  const LibraryWorkSummary({
    required this.id,
    required this.kind,
    required this.title,
    required this.author,
    this.authors = const [],
    required this.fileCount,
    required this.addedAt,
    this.series,
    this.seriesSequence,
    this.sourcePath = '',
    this.favourite = false,
    this.coverPath,
    this.hasFolderCover = false,
    this.backdropPath,
    this.language,
    this.subtitle,
    this.alternateTitles = const [],
    this.description,
    this.narrators = const [],
    this.genres = const [],
    this.publisher,
    this.publishedYear,
    this.isbn,
    this.asin,
    this.explicit,
    this.contentSensitivity,
    this.contentStyle,
    this.publicationStatus = 'unknown',
    this.personalStatus = 'unseen',
    this.externalIds = const {},
    this.abridged,
    this.progressPosition,
    this.progressDuration,
    this.mediaProgress,
    this.progressTrackIndex,
    this.progressFinished = false,
    this.status = 'available',
    this.metadataOrigins = const {},
    this.tags = const [],
    this.lastListenedAt,
    this.offline = false,
    this.sourceServerName,
    this.sourceLibraryName,
    this.sourceId = 'local',
    this.availability = 'available',
  });

  final String id;
  final String kind;
  final String title;
  final String author;
  final List<String> authors;
  final int fileCount;
  final DateTime addedAt;
  final String? series;
  final double? seriesSequence;

  /// Where the work lies in the vault, as a path relative to its root:
  /// `Podcasts/Auf ein Bier`. The folder view groups by it, and a folder is
  /// the one thing about a work that is never a matter of opinion.
  final String sourcePath;

  /// Whether somebody marked this work as one they keep coming back to.
  final bool favourite;

  final String? coverPath;

  /// Whether the picture is a file lying next to the work rather than one
  /// Fundus fetched.
  ///
  /// A `cover.jpg` in the folder is somebody's decision and stays; a fetched
  /// one is only the best answer so far, and the next match may know better.
  final bool hasFolderCover;

  /// A wide picture for the places a poster does not fill: the stage, the
  /// head of a detail page. Relative to the vault, like a cover.
  final String? backdropPath;
  final String? language;
  final String? subtitle;
  final List<String> alternateTitles;
  final String? description;
  final List<String> narrators;
  final List<String> genres;
  final String? publisher;
  final int? publishedYear;
  final String? isbn;
  final String? asin;
  final bool? explicit;

  /// Portable sensitivity classification. `adult_explicit` is rendered as HHH.
  final String? contentSensitivity;

  /// Provider-neutral style such as `anime`, persisted in metadata JSON.
  final String? contentStyle;
  final String publicationStatus;
  final String personalStatus;

  /// Where a match came from: `itunes`, `tmdb`, `feed`. Kept so a later run
  /// can go back to the same place rather than searching again.
  final Map<String, String> externalIds;
  final bool? abridged;
  final Duration? progressPosition;
  final Duration? progressDuration;
  final MediaPosition? mediaProgress;
  final int? progressTrackIndex;
  final bool progressFinished;
  final String status;
  final Map<String, WorkMetadataOrigin> metadataOrigins;
  final List<String> tags;
  final DateTime? lastListenedAt;
  final bool offline;

  /// The source this work was catalogued from — the locally opened vault is
  /// one of them, so this is never empty.
  final String sourceId;

  /// Where the bytes are: `available`, `offline_copy`, `remote`,
  /// `unreachable` or `in_archive`. Origin is a property of the work, which is
  /// why it travels with the summary rather than with the view showing it.
  final String availability;

  final String? sourceServerName;
  final String? sourceLibraryName;

  bool get available => status == 'available';

  bool get isHhh => contentSensitivity == 'adult_explicit';

  /// The same work with its pictures pointing somewhere else.
  ///
  /// The library hands out absolute paths and the database stores relative
  /// ones, so exactly one thing changes on the way out. Written here, beside
  /// the fields, because a copy assembled at the call site quietly loses
  /// whatever field is added next.
  LibraryWorkSummary withPictures({
    String? coverPath,
    String? backdropPath,
    List<String>? tags,
  }) => LibraryWorkSummary(
    id: id,
    kind: kind,
    title: title,
    author: author,
    authors: authors,
    fileCount: fileCount,
    addedAt: addedAt,
    series: series,
    seriesSequence: seriesSequence,
    sourcePath: sourcePath,
    favourite: favourite,
    coverPath: coverPath,
    hasFolderCover: hasFolderCover,
    backdropPath: backdropPath,
    language: language,
    subtitle: subtitle,
    alternateTitles: alternateTitles,
    description: description,
    narrators: narrators,
    genres: genres,
    publisher: publisher,
    publishedYear: publishedYear,
    isbn: isbn,
    asin: asin,
    explicit: explicit,
    contentSensitivity: contentSensitivity,
    contentStyle: contentStyle,
    publicationStatus: publicationStatus,
    personalStatus: personalStatus,
    externalIds: externalIds,
    abridged: abridged,
    progressPosition: progressPosition,
    progressDuration: progressDuration,
    mediaProgress: mediaProgress,
    progressTrackIndex: progressTrackIndex,
    progressFinished: progressFinished,
    status: status,
    metadataOrigins: metadataOrigins,
    tags: tags ?? this.tags,
    lastListenedAt: lastListenedAt,
    offline: offline,
    sourceServerName: sourceServerName,
    sourceLibraryName: sourceLibraryName,
    sourceId: sourceId,
    availability: availability,
  );
}

/// What a feed says about one file: a podcast episode's own text.
final class FileDetail {
  const FileDetail({this.title, this.description, this.publishedAt});

  final String? title;
  final String? description;
  final DateTime? publishedAt;

  bool get isEmpty =>
      title == null && description == null && publishedAt == null;
}

final class WorkMetadataOrigin {
  const WorkMetadataOrigin({required this.source, required this.updatedAt});

  final WorkMetadataSource source;
  final DateTime updatedAt;
}

final class FundusDatabase {
  FundusDatabase._(this._database, [this.profileId = 'default']) {
    _database.createFunction(
      functionName: 'fundus_user',
      argumentCount: const AllowedArgumentCount(0),
      deterministic: true,
      function: (_) => profileId,
    );
  }
  // Fixed for the lifetime of the connection, including delayed writes.
  final String profileId;

  static const schemaVersion = 30;

  /// How much progress history one work keeps.
  ///
  /// Every autosave used to stay forever; read aloud, that is one row per
  /// sentence. The history is for three things, and these are what is kept:
  /// where each device stands (its newest row), its last deliberate stop
  /// points, and a short trail of recent autosaves.
  static const progressAutosavesKept = 20;
  static const progressCheckpointsKeptPerDevice = 10;

  /// How long the operation id of a pruned row is still recognised, so that
  /// a retried write counts once even after its row is gone.
  static const progressOperationMemory = Duration(days: 7);

  /// The identifier of the vault that is open in this database file. The
  /// locally opened vault is a source like any other — that is the point of
  /// the `sources` table — and this is its row.
  static const localSourceId = 'local';
  static const supportedContentSensitivities = {
    'general',
    'mature',
    'adult_explicit',
    'unknown',
  };

  final Database _database;
  int _transactionDepth = 0;
  int _savepointCounter = 0;

  factory FundusDatabase.openFile(
    File file, {
    bool readOnly = false,
    String profileId = 'default',
  }) {
    if (!FundusId.isSafe(profileId)) {
      throw const FormatException('Ungültiges Profil.');
    }
    if (!readOnly) file.parent.createSync(recursive: true);
    final instance = FundusDatabase._(
      sqlite3.open(
        file.path,
        mode: readOnly ? OpenMode.readOnly : OpenMode.readWriteCreate,
      ),
      profileId,
    );
    instance._initialize(readOnly: readOnly);
    return instance;
  }

  /// Probes a vault without letting an SMB/SQLite call block the UI isolate.
  /// The worker opens the file strictly read-only and is stopped after the
  /// deadline; it never shares a writable connection with the live library.
  static final Map<String, Future<bool>> _activeHealthProbes = {};

  static Future<bool> probeFile(
    File file, {
    Duration timeout = const Duration(seconds: 3),
  }) {
    final path = file.absolute.path;
    return _activeHealthProbes.putIfAbsent(path, () {
      final result = Completer<bool>();
      final reply = ReceivePort();
      final exited = ReceivePort();
      Isolate? worker;
      var timedOut = false;
      var exitClosed = false;
      void closeExit() {
        if (exitClosed) return;
        exitClosed = true;
        _activeHealthProbes.remove(path);
        exited.close();
      }

      // An OS call may ignore isolate cancellation until the share responds.
      // Keep the completed timeout result for this path until the old worker
      // actually exits, so a 15-second heartbeat cannot spawn an unbounded
      // number of blocked native calls.
      exited.listen((_) => closeExit());
      unawaited(() async {
        try {
          worker = await Isolate.spawn(
            _probeFileWorker,
            (path: path, replyTo: reply.sendPort),
            onError: reply.sendPort,
            onExit: exited.sendPort,
          );
          final answer = await reply.first.timeout(timeout);
          result.complete(answer == true);
        } on TimeoutException {
          timedOut = true;
          result.complete(false);
        } on Object {
          result.complete(false);
        } finally {
          worker?.kill(priority: Isolate.immediate);
          reply.close();
          // A worker that already answered has finished its SQLite call.
          // Closing its exit port now avoids keeping CLI/test processes alive
          // if an OS/runtime never sends the redundant exit notification.
          if (!timedOut || worker == null) closeExit();
        }
      }());
      return result.future;
    });
  }

  factory FundusDatabase.inMemory() {
    final instance = FundusDatabase._(sqlite3.openInMemory());
    instance._initialize();
    return instance;
  }

  int get userVersion => _database.userVersion;

  bool tableExists(String name) {
    final result = _database.select(
      'SELECT 1 FROM sqlite_master WHERE type IN (\'table\', \'view\') AND name = ?',
      [name],
    );
    return result.isNotEmpty;
  }

  bool columnExists(String table, String column) {
    final safeTable = table.replaceAll(RegExp(r'[^a-zA-Z0-9_]'), '');
    if (safeTable != table) return false;
    return _database
        .select('PRAGMA table_info($safeTable)')
        .any((row) => row['name'] == column);
  }

  /// Runs a statement against the index.
  ///
  /// Meant for migrations, diagnostics and tests — everything the app does
  /// goes through a named method, so that the shape of a query stays
  /// reviewable in one place.
  void rawExecute(String sql, [List<Object?> parameters = const []]) =>
      _database.execute(sql, parameters);

  /// Reads rows from the index. Same caveat as [rawExecute].
  List<Map<String, Object?>> rawQuery(
    String sql, [
    List<Object?> parameters = const [],
  ]) => _database
      .select(sql, parameters)
      .map((row) => Map<String, Object?>.from(row))
      .toList(growable: false);

  T transaction<T>(T Function() action) {
    final nested = _transactionDepth > 0;
    final savepoint = 'fundus_nested_${_savepointCounter++}';
    _database.execute(nested ? 'SAVEPOINT $savepoint' : 'BEGIN IMMEDIATE');
    _transactionDepth++;
    try {
      final result = action();
      _database.execute(nested ? 'RELEASE SAVEPOINT $savepoint' : 'COMMIT');
      return result;
    } catch (_) {
      if (nested) {
        _database.execute('ROLLBACK TO SAVEPOINT $savepoint');
        _database.execute('RELEASE SAVEPOINT $savepoint');
      } else {
        _database.execute('ROLLBACK');
      }
      rethrow;
    } finally {
      _transactionDepth--;
    }
  }

  bool get metadataHistoryInitialized =>
      tableExists('metadata_history_state') &&
      _database
              .select(
                'SELECT initialized FROM metadata_history_state WHERE id = 1',
              )
              .single['initialized'] ==
          1;

  bool get metadataHistoryNeedsExport =>
      metadataHistoryInitialized &&
      _database
          .select(
            'SELECT 1 FROM metadata_history_state WHERE id = 1 AND revision != exported_revision',
          )
          .isNotEmpty;

  void initializeMetadataHistory(MetadataHistory history) {
    if (metadataHistoryInitialized) {
      if (_database
              .select(
                'SELECT policy_json FROM metadata_history_state WHERE id = 1',
              )
              .single['policy_json'] ==
          null) {
        _database.execute(
          'UPDATE metadata_history_state SET policy_json = ?, revision = revision + 1 WHERE id = 1',
          [jsonEncode(history.policy.toJson())],
        );
      }
      return;
    }
    transaction(() {
      for (final batch in history.batches) {
        _insertMetadataBatch(batch);
      }
      _database.execute(
        'UPDATE metadata_history_state SET initialized = 1, revision = 1, exported_revision = 1, policy_json = ? WHERE id = 1',
        [jsonEncode(history.policy.toJson())],
      );
    });
  }

  ({MetadataHistory history, int revision, bool dirty})
  metadataHistorySnapshot() {
    if (!metadataHistoryInitialized) {
      return (history: MetadataHistory(), revision: 0, dirty: false);
    }
    final state = _database
        .select(
          'SELECT revision, exported_revision FROM metadata_history_state WHERE id = 1',
        )
        .single;
    return (
      history: MetadataHistory(
        policy: metadataHistoryPolicy,
        batches: [
          for (final row in _database.select(
            'SELECT batch_json FROM metadata_history_batches ORDER BY sequence',
          ))
            MetadataChangeBatch.fromJson(
              jsonDecode(row['batch_json'] as String),
            ),
        ],
      ),
      revision: state['revision'] as int,
      dirty: state['revision'] != state['exported_revision'],
    );
  }

  void markMetadataHistoryExported(int revision) => _database.execute(
    'UPDATE metadata_history_state SET exported_revision = MAX(exported_revision, ?) WHERE id = 1',
    [revision],
  );

  void replaceMetadataHistory(MetadataHistory history) => transaction(() {
    _database.execute('DELETE FROM metadata_history_batches');
    for (final batch in history.batches) {
      _insertMetadataBatch(batch);
    }
    _database.execute(
      'UPDATE metadata_history_state SET initialized = 1, revision = revision + 1, policy_json = ? WHERE id = 1',
      [jsonEncode(history.policy.toJson())],
    );
  });

  void _insertMetadataBatch(MetadataChangeBatch batch) {
    final encoded = jsonEncode(batch.toJson());
    _database.execute(
      'INSERT INTO metadata_history_batches (batch_id, batch_json, byte_count) VALUES (?, ?, ?) '
      'ON CONFLICT(batch_id) DO UPDATE SET batch_json = excluded.batch_json, byte_count = excluded.byte_count',
      [batch.id, encoded, utf8.encode(encoded).length],
    );
  }

  /// Actual metadata plus its before/after ledger commit atomically. No player
  /// or annotation mutation belongs in [action]. Never spans an await.
  T recordMetadataMutation<T>({
    required String workId,
    required String source,
    required T Function() action,
    void Function()? prepare,
  }) => transaction(() {
    if (!metadataHistoryInitialized) {
      throw StateError('Metadatenverlauf ist nicht verfügbar.');
    }
    prepare?.call();
    final before = metadataFieldStates(workId);
    if (before == null) throw StateError('Werk wurde nicht gefunden.');
    final result = action();
    final after = metadataFieldStates(workId);
    if (after == null) {
      throw StateError('Werk wurde während der Änderung entfernt.');
    }
    final missing = MetadataFieldState(present: false);
    final sensitive =
        before['content_sensitivity']?.value == 'adult_explicit' ||
        after['content_sensitivity']?.value == 'adult_explicit';
    final changes = [
      for (final field in {...before.keys, ...after.keys})
        MetadataFieldChange(
          workId: workId,
          field: field,
          before: before[field] ?? missing,
          after: after[field] ?? missing,
          protected:
              sensitive ||
              _protectedHistoryField(field, before[field], after[field]),
        ),
    ].where((change) => change.changed).toList();
    if (changes.isEmpty) return result;
    final context = MetadataEditBatch.current;
    final id = context?.id ?? FundusId.generate();
    final previous = _database.select(
      'SELECT batch_json FROM metadata_history_batches WHERE batch_id = ?',
      [id],
    );
    MetadataChangeBatch? existing;
    if (previous.isNotEmpty) {
      existing = MetadataChangeBatch.fromJson(
        jsonDecode(previous.single['batch_json'] as String),
      );
    }
    final merged = <String, MetadataFieldChange>{
      for (final change in existing?.changes ?? <MetadataFieldChange>[])
        '${change.workId}\u0000${change.field}': change,
    };
    for (final change in changes) {
      final key = '${change.workId}\u0000${change.field}';
      merged[key] = MetadataFieldChange(
        workId: workId,
        field: change.field,
        before: merged[key]?.before ?? change.before,
        after: change.after,
        protected: change.protected || (merged[key]?.protected ?? false),
      );
    }
    final batch = MetadataChangeBatch(
      id: id,
      source: context?.source ?? source,
      at: context?.at ?? DateTime.now().toUtc(),
      changes: merged.values,
      reversesBatchId: context?.reversesBatchId,
    );
    if (existing != null) {
      _database.execute(
        'DELETE FROM metadata_history_batches WHERE batch_id = ?',
        [id],
      );
    }
    if (batch.changes.isNotEmpty) _insertMetadataBatch(batch);
    // Whole-batch retention, with SQL byte accounting rather than repeatedly
    // encoding a multi-megabyte history during one edit.
    pruneMetadataHistory(
      checkImages: changes.any(
        (change) => change.field == 'cover' || change.field == 'backdrop',
      ),
      requireNewest: true,
    );
    _database.execute(
      'UPDATE metadata_history_state SET revision = revision + 1 WHERE id = 1',
    );
    return result;
  });

  MetadataHistoryPolicy get metadataHistoryPolicy {
    if (!columnExists('metadata_history_state', 'policy_json')) {
      return const MetadataHistoryPolicy();
    }
    final encoded = _database
        .select('SELECT policy_json FROM metadata_history_state WHERE id = 1')
        .single['policy_json'];
    return encoded is String
        ? MetadataHistoryPolicy.fromJson(jsonDecode(encoded))
        : const MetadataHistoryPolicy();
  }

  void setMetadataHistoryPolicy(
    MetadataHistoryPolicy policy,
  ) => transaction(() {
    policy.validate();
    _database.execute(
      'UPDATE metadata_history_state SET policy_json = ?, revision = revision + 1 WHERE id = 1',
      [jsonEncode(policy.toJson())],
    );
    pruneMetadataHistory(checkImages: true);
  });

  ({int droppedBatches, int reclaimableImageBytes})
  previewMetadataHistoryPolicy(MetadataHistoryPolicy policy) {
    policy.validate();
    final rows = _database.select(
      'SELECT batch_json, byte_count FROM metadata_history_batches ORDER BY sequence DESC',
    );
    final active = activeMetadataImagePaths();
    final allImages = <String, MetadataImageVersion>{};
    final keptImages = <String, MetadataImageVersion>{};
    var bytes = utf8.encode(MetadataHistory(policy: policy).encode()).length;
    var kept = 0;
    var dropping = false;
    for (final row in rows) {
      final batch = MetadataChangeBatch.fromJson(
        jsonDecode(row['batch_json'] as String),
      );
      final next = MetadataHistory(batches: [batch]).referencedImages;
      final withThis = {...keptImages};
      _mergeMetadataImageVersions(withThis, next);
      _mergeMetadataImageVersions(allImages, next);
      final historicalBytes = withThis.values
          .where((image) => !active.contains(image.path))
          .fold<int>(0, (sum, image) => sum + image.bytes);
      final size = row['byte_count'] as int;
      if (dropping ||
          kept >= policy.retainBatches ||
          bytes + size + (kept == 0 ? 0 : 1) > policy.byteBudget ||
          historicalBytes > policy.imageBudget) {
        dropping = true;
      } else {
        bytes += size + (kept == 0 ? 0 : 1);
        kept++;
        keptImages.addAll(next);
      }
    }
    return (
      droppedBatches: rows.length - kept,
      reclaimableImageBytes: allImages.values
          .where(
            (image) =>
                !active.contains(image.path) &&
                !keptImages.containsKey(image.path),
          )
          .fold<int>(0, (sum, image) => sum + image.bytes),
    );
  }

  static void _mergeMetadataImageVersions(
    Map<String, MetadataImageVersion> target,
    Map<String, MetadataImageVersion> incoming,
  ) {
    for (final image in incoming.values) {
      if (target[image.path] case final previous?
          when previous.bytes != image.bytes) {
        throw const FormatException('Widersprüchliche Bildversionsbelege.');
      }
      target[image.path] = image;
    }
  }

  /// Paths currently selected by works are never reclaimed by history
  /// retention, even after every old batch referencing them has expired.
  Set<String> activeMetadataImagePaths() {
    if (!tableExists('metadata_image_refs')) return const {};
    return {
      for (final row in _database.select(
        'SELECT managed_path FROM metadata_image_refs WHERE managed_path IS NOT NULL',
      ))
        row['managed_path'] as String,
    };
  }

  ({
    String? path,
    String? generatedPath,
    String? folderPath,
    bool prefersGenerated,
  })
  metadataCoverDescriptor(String workId) {
    final rows = _database.select(
      'SELECT w.generated_cover_path, w.prefer_generated_cover, cover.path AS folder_path '
      'FROM works w LEFT JOIN files cover ON cover.id = w.cover_file_id '
      "AND cover.status = 'available' WHERE w.id = ?",
      [workId],
    );
    if (rows.isEmpty) throw StateError('Werk wurde nicht gefunden.');
    final row = rows.single;
    final generatedPath = row['generated_cover_path'] as String?;
    final folderPath = row['folder_path'] as String?;
    final prefersGenerated = row['prefer_generated_cover'] == 1;
    return (
      path: prefersGenerated ? generatedPath : (folderPath ?? generatedPath),
      generatedPath: generatedPath,
      folderPath: folderPath,
      prefersGenerated: prefersGenerated,
    );
  }

  String? metadataBackdropPath(String workId) {
    final rows = _database.select(
      'SELECT backdrop_path FROM works WHERE id = ?',
      [workId],
    );
    if (rows.isEmpty) throw StateError('Werk wurde nicht gefunden.');
    return rows.single['backdrop_path'] as String?;
  }

  MetadataFieldState? metadataImageProof(
    String workId,
    String role,
    String? selectedPath,
  ) {
    if (!const {'cover', 'backdrop', 'generated'}.contains(role) ||
        !tableExists('metadata_image_refs')) {
      return null;
    }
    final rows = _database.select(
      'SELECT selected_path, managed_path, state_json FROM metadata_image_refs '
      'WHERE work_id = ? AND role = ?',
      [workId, role],
    );
    if (rows.isEmpty ||
        rows.single['selected_path'] != selectedPath ||
        rows.single['state_json'] == null) {
      return null;
    }
    final state = MetadataFieldState.fromJson(
      jsonDecode(rows.single['state_json'] as String),
    );
    final version = MetadataImageVersion.inState(state.value);
    if (version?.path != rows.single['managed_path']) {
      throw const FormatException(
        'Bildversionsbeleg im Index ist widersprüchlich.',
      );
    }
    return state;
  }

  void setMetadataImageProof({
    required String workId,
    required String role,
    required String? selectedPath,
    required MetadataFieldState state,
  }) {
    if (!const {'cover', 'backdrop', 'generated'}.contains(role)) {
      throw ArgumentError.value(role, 'role');
    }
    final version = MetadataImageVersion.inState(state.value);
    if (state.present && version == null) {
      throw const FormatException(
        'Bildbeleg benötigt eine unveränderliche Version.',
      );
    }
    if (!state.present && (state.value != null || selectedPath != null)) {
      throw const FormatException('Fehlendes Bild darf keinen Pfad haben.');
    }
    _database.execute(
      'INSERT INTO metadata_image_refs (work_id, role, selected_path, managed_path, state_json) '
      'VALUES (?, ?, ?, ?, ?) ON CONFLICT(work_id, role) DO UPDATE SET '
      'selected_path = excluded.selected_path, managed_path = excluded.managed_path, '
      'state_json = excluded.state_json',
      [workId, role, selectedPath, version?.path, jsonEncode(state.toJson())],
    );
  }

  void pruneMetadataHistory({
    bool checkImages = false,
    bool requireNewest = false,
  }) {
    final policy = metadataHistoryPolicy;
    final rows = _database.select(
      'SELECT batch_id, byte_count FROM metadata_history_batches ORDER BY sequence DESC',
    );
    var bytes = utf8.encode(MetadataHistory(policy: policy).encode()).length;
    var count = 0;
    final images = <String, MetadataImageVersion>{};
    final active = checkImages ? activeMetadataImagePaths() : const <String>{};
    var pruning = false;
    for (final row in rows) {
      final size = row['byte_count'] as int;
      if (requireNewest && count == 0 && bytes + size > policy.byteBudget) {
        throw const FormatException(
          'Die Änderung überschreitet das Verlaufsbudget.',
        );
      }
      final nextImages = {...images};
      if (checkImages && !pruning) {
        final batch = MetadataChangeBatch.fromJson(
          jsonDecode(
            _database.select(
                  'SELECT batch_json FROM metadata_history_batches WHERE batch_id = ?',
                  [row['batch_id']],
                ).single['batch_json']
                as String,
          ),
        );
        _mergeMetadataImageVersions(
          nextImages,
          MetadataHistory(batches: [batch]).referencedImages,
        );
      }
      final historicalBytes = nextImages.values
          .where((image) => !active.contains(image.path))
          .fold<int>(0, (sum, image) => sum + image.bytes);
      if (requireNewest && count == 0 && historicalBytes > policy.imageBudget) {
        throw const FormatException(
          'Das Bildversionsbudget reicht für die vorige Version nicht aus. Bitte Aufbewahrung erhöhen.',
        );
      }
      if (pruning ||
          count >= policy.retainBatches ||
          bytes + size + (count == 0 ? 0 : 1) > policy.byteBudget ||
          historicalBytes > policy.imageBudget) {
        pruning = true;
        _database.execute(
          'DELETE FROM metadata_history_batches WHERE batch_id = ?',
          [row['batch_id']],
        );
      } else {
        bytes += size + (count == 0 ? 0 : 1);
        count++;
        images.addAll(nextImages);
      }
    }
  }

  bool _protectedHistoryField(
    String field,
    MetadataFieldState? before,
    MetadataFieldState? after,
  ) {
    if (field.startsWith('property:')) {
      return _database.select(
        'SELECT 1 FROM property_definitions WHERE id = ? AND protected = 1',
        [field.substring(9)],
      ).isNotEmpty;
    }
    if (field != 'tags') return false;
    final public = listTags().toSet();
    return [before?.value, after?.value]
        .whereType<List>()
        .expand((values) => values)
        .any((value) => !public.contains(value));
  }

  MetadataUndoPlan previewMetadataUndo(
    String batchId, {
    required Set<String> visibleWorkIds,
    Set<String>? selectedKeys,
    Set<String>? visiblePropertyIds,
    Set<String>? visibleTagNames,
    bool includeProtected = false,
  }) {
    final rows = _database.select(
      'SELECT batch_json FROM metadata_history_batches WHERE batch_id = ?',
      [batchId],
    );
    if (rows.isEmpty) {
      throw StateError('Diese Änderung ist nicht mehr im Verlauf.');
    }
    final batch = MetadataChangeBatch.fromJson(
      jsonDecode(rows.single['batch_json'] as String),
    );
    final current = <String, Map<String, MetadataFieldState>?>{};
    return MetadataUndoPlan.preview(
      batch: batch,
      selected: (change) =>
          visibleWorkIds.contains(change.workId) &&
          (includeProtected || !change.protected) &&
          (change.field != 'tags' ||
              visibleTagNames == null ||
              [change.before.value, change.after.value]
                  .whereType<List>()
                  .expand((values) => values)
                  .every(visibleTagNames.contains)) &&
          (selectedKeys == null || selectedKeys.contains(change.key)) &&
          (!change.field.startsWith('property:') ||
              visiblePropertyIds == null ||
              visiblePropertyIds.contains(change.field.substring(9))),
      current: (workId, field) {
        final fields = current.putIfAbsent(
          workId,
          () => metadataFieldStates(workId),
        );
        return fields == null
            ? null
            : fields[field] ?? MetadataFieldState(present: false);
      },
    );
  }

  MetadataUndoPlan undoMetadataBatch(
    String batchId, {
    required Set<String> visibleWorkIds,
    required Set<String> selectedKeys,
    Map<String, MetadataFieldState>? expectedAfter,
    Set<String>? visiblePropertyIds,
    Set<String>? visibleTagNames,
    bool includeProtected = false,
  }) => MetadataEditBatch.runSynchronous(
    source: 'user:undo',
    reversesBatchId: batchId,
    action: () => transaction(() {
      final plan = previewMetadataUndo(
        batchId,
        visibleWorkIds: visibleWorkIds,
        selectedKeys: selectedKeys,
        visiblePropertyIds: visiblePropertyIds,
        visibleTagNames: visibleTagNames,
        includeProtected: includeProtected,
      );
      if (plan.conflicts.isNotEmpty) throw MetadataUndoConflictException(plan);
      final byWork = <String, Map<String, MetadataFieldState>>{};
      for (final change in plan.applicable) {
        byWork.putIfAbsent(change.workId, () => {})[change.field] =
            change.before;
      }
      for (final work in byWork.entries) {
        recordMetadataMutation(
          workId: work.key,
          source: 'user:undo',
          action: () {
            _restoreMetadataStates(work.key, work.value);
            derivePeopleFromMetadata(workId: work.key);
          },
        );
        if (expectedAfter != null) {
          for (final change in [
            ...plan.applicable,
            ...plan.conflicts.map((conflict) => conflict.change),
          ]) {
            if (!(expectedAfter[change.key]?.sameAs(change.after) ?? false)) {
              throw StateError(
                'Das Änderungspaket wurde seit der Vorschau erweitert. Bitte erneut prüfen.',
              );
            }
          }
        }
      }
      return plan;
    }),
  );

  void _restoreMetadataStates(
    String workId,
    Map<String, MetadataFieldState> fields,
  ) {
    final row = _database.select(
      'SELECT kind, title, metadata_json FROM works WHERE id = ?',
      [workId],
    ).single;
    final metadata = Map<String, Object?>.from(
      jsonDecode(row['metadata_json'] as String) as Map,
    );
    final origins = _metadataOrigins(metadata);
    var kind = row['kind'] as String;
    for (final entry in fields.entries) {
      final field = entry.key;
      final state = entry.value;
      final value = state.value;
      if (field == 'cover' || field == 'backdrop') {
        final version = MetadataImageVersion.inState(value);
        if (state.present && version == null) {
          throw const FormatException(
            'Die frühere Bildversion ist nicht rücknehmbar.',
          );
        }
        final selectedPath = version?.path;
        if (field == 'cover') {
          setGeneratedCoverPath(workId, selectedPath);
          setCoverPreference(workId, generated: true);
          setMetadataImageProof(
            workId: workId,
            role: 'generated',
            selectedPath: selectedPath,
            state: state,
          );
        } else {
          setBackdropPath(workId, selectedPath);
        }
        setMetadataImageProof(
          workId: workId,
          role: field,
          selectedPath: selectedPath,
          state: state,
        );
        continue;
      }
      if (field.startsWith('property:')) {
        if (state.present &&
            (state.source == null ||
                state.originAt == null ||
                state.locked != (state.source == 'user'))) {
          throw const FormatException(
            'Die frühere Eigenschaftsherkunft ist unvollständig.',
          );
        }
        final id = field.substring(9);
        final definition = listPropertyDefinitions()
            .where((definition) => definition.id == id)
            .firstOrNull;
        if (definition == null ||
            definition.valueType == PropertyValueType.rating ||
            (state.present &&
                (value == null ||
                    !WorkPropertyValue.fits(definition.valueType, value)))) {
          throw StateError(
            'Die Eigenschaft wurde entfernt oder ihr Typ wurde geändert.',
          );
        }
        setWorkProperty(
          workId: workId,
          definitionId: id,
          value: state.present ? value : null,
          source: state.source ?? 'user',
        );
        if (state.present && state.originAt != null) {
          _database.execute(
            'UPDATE work_properties SET updated_at = ? WHERE work_id = ? AND definition_id = ?',
            [state.originAt!.millisecondsSinceEpoch, workId, id],
          );
        }
        continue;
      }
      if (state.present && !_validUndoValue(field, value)) {
        throw const FormatException(
          'Der frühere Feldwert passt nicht zum Metadatenfeld.',
        );
      }
      if (field == 'tags') {
        replaceWorkTags(
          workId,
          state.present ? (value as List).cast<String>() : const [],
        );
        continue;
      }
      if (field == 'title' &&
          (!state.present || value is! String || value.trim().isEmpty)) {
        throw const FormatException('Ein Werk benötigt weiterhin einen Titel.');
      }
      if (field == 'kind') {
        if (!state.present || value is! String) {
          throw const FormatException('Medientyp fehlt.');
        }
        kind = value;
      } else if (state.present) {
        metadata[field] = value;
      } else {
        metadata.remove(field);
      }
      if (state.source != null || state.originAt != null || state.locked) {
        final source = WorkMetadataSource.values
            .where((candidate) => candidate.name == state.source)
            .firstOrNull;
        if (source == null ||
            state.originAt == null ||
            state.locked != (source == WorkMetadataSource.user)) {
          throw const FormatException(
            'Die frühere Feldherkunft ist nicht vollständig.',
          );
        }
        origins[field] = WorkMetadataOrigin(
          source: source,
          updatedAt: state.originAt!,
        );
      } else {
        origins.remove(field);
      }
    }
    if (fields.containsKey('authors')) {
      final authors = _metadataStrings(metadata['authors']);
      if (authors.isEmpty) {
        metadata.remove('author');
        origins.remove('author');
      } else {
        metadata['author'] = authors.first;
        if (origins['authors'] case final origin?) {
          origins['author'] = origin;
        } else {
          origins.remove('author');
        }
      }
    }
    metadata['_field_sources'] = _encodeMetadataOrigins(origins);
    final title = metadata['title'] as String? ?? row['title'] as String;
    _database.execute(
      'UPDATE works SET kind = ?, title = ?, sort_title = ?, series_name = ?, series_sequence = ?, metadata_json = ? WHERE id = ?',
      [
        kind,
        title,
        title.toLowerCase(),
        metadata['series'],
        metadata['series_sequence'],
        jsonEncode(metadata),
        workId,
      ],
    );
    final body = [
      for (final field in [
        'authors',
        'alternate_titles',
        'series',
        'narrators',
        'subtitle',
        'description',
      ])
        if (metadata[field] is String)
          metadata[field] as String
        else
          ..._metadataStrings(metadata[field]),
    ].join(' ');
    _database.execute(
      "UPDATE search_index SET title = ?, body = ? WHERE entity_type = 'work' AND entity_id = ?",
      [title, body, workId],
    );
  }

  static bool _validUndoValue(String field, Object? value) => switch (field) {
    'authors' ||
    'narrators' ||
    'alternate_titles' ||
    'genres' ||
    'tags' => value is List && value.every((item) => item is String),
    'series_sequence' => value == null || value is num && value.isFinite,
    'published_year' =>
      value == null || value is int && value >= 0 && value <= 9999,
    'external_ids' =>
      value is Map &&
          value.keys.every((key) => key is String) &&
          value.values.every((item) => item is String),
    'content_sensitivity' =>
      value == null || supportedContentSensitivities.contains(value),
    'kind' =>
      value is String && RegExp(r'^[a-z][a-z0-9_]{0,63}$').hasMatch(value),
    _ => value == null || value is String,
  };

  Map<String, MetadataFieldState>? metadataFieldStates(String workId) {
    final rows = _database.select(
      'SELECT kind, title, series_name, series_sequence, metadata_json, '
      'generated_cover_path, prefer_generated_cover, backdrop_path FROM works WHERE id = ?',
      [workId],
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    final metadata = Map<String, Object?>.from(
      jsonDecode(row['metadata_json'] as String) as Map,
    );
    metadata.putIfAbsent('title', () => row['title']);
    metadata.putIfAbsent('series', () => row['series_name']);
    metadata.putIfAbsent('series_sequence', () => row['series_sequence']);
    metadata['kind'] = row['kind'];
    final origins = _metadataOrigins(metadata);
    final result = <String, MetadataFieldState>{
      for (final entry in metadata.entries)
        if (MetadataFieldChange.isMetadataField(entry.key) &&
            !entry.key.startsWith('property:') &&
            entry.key != 'author' &&
            entry.key != 'authors' &&
            entry.key != 'cover' &&
            entry.key != 'backdrop')
          entry.key: MetadataFieldState(
            present: true,
            value: entry.value,
            source: origins[entry.key]?.source.name,
            originAt: origins[entry.key]?.updatedAt,
            locked: origins[entry.key]?.source == WorkMetadataSource.user,
          ),
      'authors': MetadataFieldState(
        present: true,
        value: _metadataStrings(metadata['authors']).isNotEmpty
            ? _metadataStrings(metadata['authors'])
            : [metadata['author'] as String? ?? 'Unbekannt'],
        source: (origins['authors'] ?? origins['author'])?.source.name,
        originAt: (origins['authors'] ?? origins['author'])?.updatedAt,
        locked:
            (origins['authors'] ?? origins['author'])?.source ==
            WorkMetadataSource.user,
      ),
      'tags': MetadataFieldState(
        present: true,
        value: loadAnnotations(workId).tags,
      ),
      'cover': _metadataImageState(
        workId,
        'cover',
        metadataCoverDescriptor(workId).path,
      ),
      'backdrop': _metadataImageState(
        workId,
        'backdrop',
        row['backdrop_path'] as String?,
      ),
    };
    final definitions = {
      for (final definition in listPropertyDefinitions())
        definition.id: definition,
    };
    for (final entry in loadWorkProperties(workId).entries) {
      if (definitions[entry.key]?.valueType == PropertyValueType.rating) {
        continue;
      }
      result['property:${entry.key}'] = MetadataFieldState(
        present: true,
        value: entry.value.value,
        source: entry.value.source,
        originAt: entry.value.updatedAt,
        locked: entry.value.source == 'user',
      );
    }
    return result;
  }

  MetadataFieldState _metadataImageState(
    String workId,
    String role,
    String? selectedPath,
  ) =>
      metadataImageProof(workId, role, selectedPath) ??
      MetadataFieldState(
        present: selectedPath != null,
        value: selectedPath == null ? null : {'unversioned_path': selectedPath},
      );

  String upsertFile(ScannedFile file) {
    final existing = _database.select(
      'SELECT id, size, file_modified_at FROM files WHERE source_id = ? AND path = ?',
      [localSourceId, file.relativePath],
    );
    final id = existing.isEmpty
        ? FundusId.generate()
        : existing.first['id'] as String;
    final now = DateTime.now().millisecondsSinceEpoch;
    _database.execute(
      '''
      INSERT INTO files (
        id, source_id, path, filename, extension, size, mime_type,
        file_modified_at, indexed_at, status, container, audio_codec,
        codec_profile, audio_channels, sample_rate_hz, video_episode_json, duration_ms
      ) VALUES (?, '$localSourceId', ?, ?, ?, ?, ?, ?, ?, 'available',
                ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(source_id, path) DO UPDATE SET
        filename = excluded.filename,
        extension = excluded.extension,
        size = excluded.size,
        mime_type = excluded.mime_type,
        container = excluded.container,
        audio_codec = excluded.audio_codec,
        codec_profile = excluded.codec_profile,
        audio_channels = excluded.audio_channels,
        sample_rate_hz = excluded.sample_rate_hz,
        video_episode_json = excluded.video_episode_json,
        duration_ms = CASE WHEN excluded.duration_ms IS NOT NULL THEN excluded.duration_ms
          WHEN files.size=excluded.size AND files.file_modified_at=excluded.file_modified_at THEN files.duration_ms END,
        file_modified_at = excluded.file_modified_at,
        indexed_at = excluded.indexed_at,
        status = 'available',
        availability = 'available'
      ''',
      [
        id,
        file.relativePath,
        file.filename,
        file.extension,
        file.size,
        file.mimeType,
        file.modifiedAt.millisecondsSinceEpoch,
        now,
        file.audioMetadata?.container,
        file.audioMetadata?.codec,
        file.audioMetadata?.profile,
        file.audioMetadata?.channels,
        file.audioMetadata?.sampleRateHz,
        file.videoEpisode == null
            ? null
            : jsonEncode(videoEpisodeToJson(file.videoEpisode!)),
        file.videoLength?.inMilliseconds,
      ],
    );
    if (existing.isNotEmpty &&
        (existing.first['size'] != file.size ||
            existing.first['file_modified_at'] !=
                file.modifiedAt.millisecondsSinceEpoch)) {
      _database.execute(
        "DELETE FROM metadata_image_refs WHERE role = 'cover' AND work_id IN ("
        'SELECT id FROM works WHERE cover_file_id = ? AND prefer_generated_cover = 0)',
        [id],
      );
    }
    return id;
  }

  String upsertAudiobookCandidate(
    AudiobookImportCandidate candidate,
    Map<String, String> fileIds, {
    String? preferredWorkId,
  }) {
    var identity = candidate.identity;
    if (preferredWorkId != null &&
        candidate.usesFallbackIdentity &&
        candidate.absMetadata == null) {
      final previous = _database.select(
        'SELECT title, series_name, series_sequence, metadata_json '
        'FROM works WHERE id = ?',
        [preferredWorkId],
      );
      if (previous.isNotEmpty) {
        final row = previous.first;
        final metadata = jsonDecode(row['metadata_json'] as String);
        identity = AbsBookIdentity(
          author: metadata is Map && metadata['author'] is String
              ? metadata['author'] as String
              : identity.author,
          title: row['title'] as String,
          series: row['series_name'] as String?,
          sequence: (row['series_sequence'] as num?)?.toDouble(),
        );
      }
    }
    String? seriesId;
    if (identity.series case final series?) {
      seriesId = _upsertWork(
        kind: 'book_series',
        sourcePath: '${identity.author}/$series',
        title: series,
        metadata: {'author': identity.author},
        source: candidate.metadataSource,
      );
    }
    final workId = _upsertWork(
      kind: candidate.kind,
      sourcePath: candidate.directory,
      title: identity.title,
      parentId: seriesId,
      seriesName: identity.series,
      seriesSequence: identity.sequence,
      metadata: {
        'author': identity.author,
        if (candidate.contentSensitivity != null)
          'content_sensitivity': candidate.contentSensitivity,
        ...?candidate.absMetadata?.toDatabaseMetadata(),
      },
      source: candidate.metadataSource,
      preferredId: preferredWorkId,
    );
    final previousTracks = _database.select(
      '''
      SELECT wf.file_id, wf.position, f.filename
      FROM work_files wf
      JOIN files f ON f.id = wf.file_id
      WHERE wf.work_id = ? AND wf.role = 'content'
      ORDER BY wf.position
      ''',
      [workId],
    );
    _database.execute('UPDATE works SET cover_file_id = NULL WHERE id = ?', [
      workId,
    ]);
    _database.execute('DELETE FROM work_files WHERE work_id = ?', [workId]);
    for (var index = 0; index < candidate.audioFiles.length; index++) {
      final file = candidate.audioFiles[index];
      final fileId = fileIds[file.relativePath];
      if (fileId == null) continue;
      _database.execute(
        'INSERT INTO work_files (work_id, file_id, position, role) VALUES (?, ?, ?, ?)',
        [workId, fileId, index, 'content'],
      );
    }
    _reassociateTrackReferences(
      workId,
      previousTracks,
      candidate.audioFiles,
      fileIds,
    );
    for (var index = 0; index < candidate.coverFiles.length; index++) {
      final file = candidate.coverFiles[index];
      final fileId = fileIds[file.relativePath];
      if (fileId == null) continue;
      _database.execute(
        'INSERT INTO work_files (work_id, file_id, position, role) VALUES (?, ?, ?, ?)',
        [workId, fileId, index, 'cover'],
      );
      if (index == 0) {
        _database.execute('UPDATE works SET cover_file_id = ? WHERE id = ?', [
          fileId,
          workId,
        ]);
      }
    }
    _database.execute(
      "DELETE FROM search_index WHERE entity_type = 'work' AND entity_id = ?",
      [workId],
    );
    _database.execute(
      'INSERT INTO search_index (entity_type, entity_id, title, body, tags) VALUES (?, ?, ?, ?, ?)',
      [
        'work',
        workId,
        identity.title,
        '${identity.author} ${identity.series ?? ''}',
        '',
      ],
    );
    return workId;
  }

  /// Die vorgeschlagene Kennung, sofern sie nicht schon woanders in Gebrauch
  /// ist.
  ///
  /// Wer einen fertigen Werkordner kopiert, kopiert den Sidecar mit — und
  /// damit die Kennung. Sie beiden zu geben hieße, zwei Werke zu einem zu
  /// erklären: der zweite Aufruf fände den ersten Datensatz, zöge ihn auf
  /// seinen Pfad um, und aus zwei Ordnern würde ein Werk. Gehört die Kennung
  /// bereits einem anderen Pfad, bekommt dieses Werk deshalb eine eigene.
  String? _unclaimedWorkId(String? preferredId, String sourcePath) {
    if (preferredId == null) return null;
    final rows = _database.select(
      'SELECT source_path FROM works WHERE id = ? AND source_id = ?',
      [preferredId, localSourceId],
    );
    if (rows.isEmpty) return preferredId;
    return rows.first['source_path'] == sourcePath ? preferredId : null;
  }

  String upsertDocumentCandidate(
    DocumentImportCandidate candidate,
    Map<String, String> fileIds, {
    String? preferredWorkId,
  }) {
    final workId = _upsertWork(
      kind: candidate.kind,
      sourcePath: candidate.directory,
      title: candidate.title,
      metadata: {'author': 'Unbekannt', ...candidate.metadata},
      source:
          candidate.metadataSource == WorkMetadataSource.filename &&
              candidate.metadata.isNotEmpty
          ? WorkMetadataSource.embedded
          : candidate.metadataSource,
      // Hörbücher bekamen ihre Kennung seit jeher aus dem portablen Sidecar
      // zurück, Dokumente und Comics nicht — der Parameter fehlte hier
      // schlicht. Ein neu aufgebauter Katalog vergab ihnen deshalb neue
      // Kennungen, und der Abgleich mit anderen Geräten traf danach ein Werk,
      // das es dort nicht gibt.
      preferredId: _unclaimedWorkId(preferredWorkId, candidate.directory),
    );
    _database.execute('UPDATE works SET cover_file_id = NULL WHERE id = ?', [
      workId,
    ]);
    _database.execute('DELETE FROM work_files WHERE work_id = ?', [workId]);
    final content = candidate.contentFiles;
    for (var index = 0; index < content.length; index++) {
      final fileId = fileIds[content[index].relativePath];
      if (fileId == null) continue;
      _database.execute(
        'INSERT INTO work_files (work_id, file_id, position, role) VALUES (?, ?, ?, ?)',
        [workId, fileId, index, 'content'],
      );
    }
    final subtitles = candidate.subtitleFiles;
    for (var index = 0; index < subtitles.length; index++) {
      final fileId = fileIds[subtitles[index].relativePath];
      if (fileId == null) continue;
      _database.execute(
        'INSERT INTO work_files (work_id, file_id, position, role) VALUES (?, ?, ?, ?)',
        [workId, fileId, index, 'subtitle'],
      );
    }
    final coverId = candidate.coverFile == null
        ? null
        : fileIds[candidate.coverFile!.relativePath];
    if (coverId != null) {
      _database.execute('UPDATE works SET cover_file_id = ? WHERE id = ?', [
        coverId,
        workId,
      ]);
    }
    return workId;
  }

  void _reassociateTrackReferences(
    String workId,
    ResultSet previousTracks,
    List<ScannedFile> currentTracks,
    Map<String, String> fileIds,
  ) {
    for (final previous in previousTracks) {
      final previousId = previous['file_id'] as String;
      final previousName = previous['filename'] as String;
      final previousPosition = previous['position'] as int;
      ScannedFile? replacement;
      for (final track in currentTracks) {
        if (track.filename == previousName) {
          replacement = track;
          break;
        }
      }
      if (replacement == null && previousPosition < currentTracks.length) {
        replacement = currentTracks[previousPosition];
      }
      final replacementId = replacement == null
          ? null
          : fileIds[replacement.relativePath];
      if (replacementId == null || replacementId == previousId) continue;
      _database.execute(
        'UPDATE progress SET file_id = ? WHERE work_id = ? AND file_id = ?',
        [replacementId, workId, previousId],
      );
      _database.execute(
        'UPDATE bookmarks SET file_id = ? WHERE work_id = ? AND file_id = ?',
        [replacementId, workId, previousId],
      );
    }
  }

  void setGeneratedCoverPath(String workId, String? path) {
    _database.execute(
      'UPDATE works SET generated_cover_path = ? WHERE id = ?',
      [path, workId],
    );
  }

  void setCoverPreference(String workId, {required bool generated}) {
    _database.execute(
      'UPDATE works SET prefer_generated_cover = ? WHERE id = ?',
      [generated ? 1 : 0, workId],
    );
  }

  /// What is known about the single files of a work, by file id.
  Map<String, FileDetail> fileDetails(String workId) {
    if (!tableExists('file_details')) return const {};
    final rows = _database.select(
      'SELECT file_id, title, description, published_at '
      'FROM file_details WHERE work_id = ?',
      [workId],
    );
    return {
      for (final row in rows)
        row['file_id'] as String: FileDetail(
          title: row['title'] as String?,
          description: row['description'] as String?,
          // Als UTC gelesen, wie es geschrieben wurde: sonst kommt derselbe
          // Zeitpunkt in einer anderen Zeitzone zurück, als er hineinging.
          publishedAt: row['published_at'] is int
              ? DateTime.fromMillisecondsSinceEpoch(
                  row['published_at'] as int,
                  isUtc: true,
                )
              : null,
        ),
    };
  }

  void setFileDetail({
    required String workId,
    required String fileId,
    String? title,
    String? description,
    DateTime? publishedAt,
  }) {
    _database.execute(
      'INSERT INTO file_details (work_id, file_id, title, description, '
      'published_at) VALUES (?, ?, ?, ?, ?) '
      'ON CONFLICT(work_id, file_id) DO UPDATE SET '
      'title = excluded.title, description = excluded.description, '
      'published_at = excluded.published_at',
      [workId, fileId, title, description, publishedAt?.millisecondsSinceEpoch],
    );
  }

  /// Whether a work is one of somebody's favourites.
  void setFavourite({
    required String workId,
    required bool favourite,
    String? userId,
  }) {
    userId ??= profileId;
    if (!favourite) {
      _database.execute(
        'DELETE FROM favourites WHERE work_id = ? AND user_id = ?',
        [workId, userId],
      );
      return;
    }
    _database.execute(
      'INSERT INTO favourites (work_id, user_id, added_at) VALUES (?, ?, ?) '
      'ON CONFLICT(work_id, user_id) DO NOTHING',
      [workId, userId, DateTime.now().millisecondsSinceEpoch],
    );
  }

  /// The files of a work somebody has marked as done.
  Set<String> finishedFiles(String workId, {String? userId}) {
    userId ??= profileId;
    if (!tableExists('watched_files')) return const {};
    final rows = _database.select(
      'SELECT file_id FROM watched_files '
      'WHERE work_id = ? AND user_id = ? AND finished = 1',
      [workId, userId],
    );
    return {for (final row in rows) row['file_id'] as String};
  }

  /// Marks one file done, or takes the mark back.
  void setFileFinished({
    required String workId,
    required String fileId,
    required bool finished,
    String? userId,
  }) {
    userId ??= profileId;
    if (!finished) {
      _database.execute(
        'DELETE FROM watched_files '
        'WHERE work_id = ? AND file_id = ? AND user_id = ?',
        [workId, fileId, userId],
      );
      return;
    }
    _database.execute(
      'INSERT INTO watched_files (work_id, file_id, user_id, finished, '
      'updated_at) VALUES (?, ?, ?, 1, ?) '
      'ON CONFLICT(work_id, file_id, user_id) DO UPDATE SET '
      'finished = 1, updated_at = excluded.updated_at',
      [workId, fileId, userId, DateTime.now().millisecondsSinceEpoch],
    );
  }

  /// Was ein Werk auf der Platte belegt und wie groß sein Bild ist.
  ///
  /// Beides steht schon in der Dateitabelle; gefragt wird es auf der
  /// Detailseite, wo „2160p · 64,2 GB" die Frage beantwortet, ob man diese
  /// Fassung behalten will.
  /// Wie viel Platz jede Art von Werk belegt.
  ///
  /// Eine Zeile je Art, damit die Wartungsseite sagen kann, wohin die
  /// Terabyte gegangen sind. Gezählt werden nur Inhaltsdateien: Cover und
  /// Beiwerk gehören zum Katalog, nicht zum Bestand.
  List<({String kind, int works, int files, int bytes})> storageByKind() {
    final rows = _database.select('''
      SELECT w.kind AS kind,
             COUNT(DISTINCT w.id) AS works,
             COUNT(f.id) AS files,
             COALESCE(SUM(f.size), 0) AS bytes
      FROM works w
      LEFT JOIN work_files wf ON wf.work_id = w.id AND wf.role = 'content'
      LEFT JOIN files f ON f.id = wf.file_id
      GROUP BY w.kind
      ORDER BY bytes DESC
      ''');
    return [
      for (final row in rows)
        (
          kind: row['kind'] as String,
          works: (row['works'] as num?)?.round() ?? 0,
          files: (row['files'] as num?)?.round() ?? 0,
          bytes: (row['bytes'] as num?)?.round() ?? 0,
        ),
    ];
  }

  /// Was aufzuräumen wäre.
  ///
  /// Verwaist heißt: der Katalog kennt eine Datei, die es nicht mehr gibt,
  /// oder ein Werk, zu dem keine Datei mehr gehört. Beides entsteht im
  /// Betrieb — umbenannt, verschoben, gelöscht — und beides ist harmlos,
  /// solange man es sieht.
  ({int missingFiles, int emptyWorks}) orphanCount() {
    final missing = _database.select(
      "SELECT COUNT(*) AS count FROM files WHERE status = 'missing'",
    );
    final empty = _database.select('''
      SELECT COUNT(*) AS count FROM works w
      WHERE NOT EXISTS (
        SELECT 1 FROM work_files wf
        WHERE wf.work_id = w.id AND wf.role = 'content'
      )
      ''');
    return (
      missingFiles: (missing.first['count'] as num).round(),
      emptyWorks: (empty.first['count'] as num).round(),
    );
  }

  /// Räumt weg, was auf nichts mehr zeigt.
  ///
  /// Erst die Dateien, die als fehlend markiert sind, dann die Werke, die
  /// danach keine Inhaltsdatei mehr haben. Der Stand eines Werks geht mit
  /// ihm — deshalb steht die Zahl vorher da und der Schritt wird gefragt.
  ({int files, int works}) removeOrphans() {
    final files = orphanCount().missingFiles;
    _database.execute("DELETE FROM files WHERE status = 'missing'");
    // Erst danach steht fest, welche Werke leer zurückbleiben.
    final works = orphanCount().emptyWorks;
    _database.execute('''
      DELETE FROM works WHERE id IN (
        SELECT w.id FROM works w
        WHERE NOT EXISTS (
          SELECT 1 FROM work_files wf
          WHERE wf.work_id = w.id AND wf.role = 'content'
        )
      )
      ''');
    return (files: files, works: works);
  }

  /// Verdichtet die Katalogdatei.
  ///
  /// Gelöschte Zeilen geben ihren Platz nicht von selbst zurück; nach einem
  /// großen Aufräumen ist das spürbar. Der Server bleibt dabei erreichbar,
  /// es ist eine Datei, kein Dienst.
  void compact() => _database.execute('VACUUM');

  /// SQLite creates a consistent snapshot, including committed WAL pages.
  /// Never copy an open database file directly.
  void snapshotTo(String path) => _database.execute('VACUUM INTO ?', [path]);

  ({int bytes, int? width, int? height, int files}) workStorage(String workId) {
    final rows = _database.select(
      '''
      SELECT COALESCE(SUM(f.size), 0) AS bytes, MAX(f.width) AS width,
             MAX(f.height) AS height, COUNT(*) AS files
      FROM work_files wf
      JOIN files f ON f.id = wf.file_id
      WHERE wf.work_id = ? AND wf.role = 'content'
      ''',
      [workId],
    );
    if (rows.isEmpty) return (bytes: 0, width: null, height: null, files: 0);
    final row = rows.first;
    return (
      bytes: (row['bytes'] as num?)?.round() ?? 0,
      width: (row['width'] as num?)?.round(),
      height: (row['height'] as num?)?.round(),
      files: (row['files'] as num?)?.round() ?? 0,
    );
  }

  /// Wo in jeder einzelnen Datei eines Werks jemand steht.
  ///
  /// Nur dort geführt, wo Dateien für sich stehen: eine Podcast-Folge hört
  /// man zur Hälfte, hört dazwischen eine andere und kommt zurück. Ein Stand
  /// pro Werk vergisst dabei jedes Mal die andere Folge.
  Map<String, ({double position, double? total, DateTime updatedAt})>
  filePositions(String workId, {String? userId}) {
    userId ??= profileId;
    if (!tableExists('file_progress')) return const {};
    final rows = _database.select(
      'SELECT file_id, position, total, updated_at FROM file_progress '
      'WHERE work_id = ? AND user_id = ?',
      [workId, userId],
    );
    return {
      for (final row in rows)
        row['file_id'] as String: (
          position: (row['position'] as num).toDouble(),
          total: (row['total'] as num?)?.toDouble(),
          updatedAt: DateTime.fromMillisecondsSinceEpoch(
            row['updated_at'] as int,
            isUtc: true,
          ),
        ),
    };
  }

  void saveFilePosition({
    required String workId,
    required String fileId,
    required double position,
    double? total,
    String? userId,
    DateTime? updatedAt,
  }) {
    userId ??= profileId;
    if (!tableExists('file_progress')) return;
    _database.execute(
      'INSERT INTO file_progress (work_id, file_id, user_id, position, '
      'total, updated_at) VALUES (?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(work_id, file_id, user_id) DO UPDATE SET '
      'position = excluded.position, '
      // Eine bekannte Länge geht nicht verloren, nur weil eine spätere
      // Meldung keine mitbringt.
      'total = COALESCE(excluded.total, file_progress.total), '
      'updated_at = excluded.updated_at',
      [
        workId,
        fileId,
        userId,
        position,
        total,
        (updatedAt ?? DateTime.now()).toUtc().millisecondsSinceEpoch,
      ],
    );
  }

  void clearFilePosition({
    required String workId,
    required String fileId,
    String? userId,
  }) {
    userId ??= profileId;
    if (!tableExists('file_progress')) return;
    _database.execute(
      'DELETE FROM file_progress WHERE work_id = ? AND file_id = ? '
      'AND user_id = ?',
      [workId, fileId, userId],
    );
  }

  void setBackdropPath(String workId, String? path) {
    _database.execute('UPDATE works SET backdrop_path = ? WHERE id = ?', [
      path,
      workId,
    ]);
  }

  void updateWorkMetadata({
    required String workId,
    required String title,
    required List<String> authors,
    String? subtitle,
    List<String>? alternateTitles,
    String? series,
    double? seriesSequence,
    List<String> narrators = const [],
    String? language,
    String? description,
    String? publisher,
    int? publishedYear,
    String? contentSensitivity,
    List<String>? genres,
    String? contentStyle,
    Map<String, String>? externalIds,
    WorkMetadataSource source = WorkMetadataSource.user,
    DateTime? updatedAt,
    Map<String, WorkMetadataOrigin> fieldOrigins = const {},
    bool force = false,
  }) {
    final normalizedTitle = title.trim();
    final normalizedAuthors = authors
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .toSet()
        .toList(growable: false);
    if (normalizedTitle.isEmpty || normalizedAuthors.isEmpty) {
      throw ArgumentError('Titel und mindestens ein Autor sind erforderlich.');
    }
    final normalizedSensitivity = contentSensitivity?.trim();
    if (normalizedSensitivity != null &&
        normalizedSensitivity.isNotEmpty &&
        !supportedContentSensitivities.contains(normalizedSensitivity)) {
      throw ArgumentError.value(
        contentSensitivity,
        'contentSensitivity',
        'Erwartet general, mature, adult_explicit oder unknown.',
      );
    }
    final rows = _database.select(
      'SELECT metadata_json FROM works WHERE id = ?',
      [workId],
    );
    if (rows.isEmpty) throw StateError('Werk wurde nicht gefunden.');
    final decoded = jsonDecode(rows.first['metadata_json'] as String);
    final metadata = decoded is Map<String, dynamic>
        ? Map<String, Object?>.from(decoded)
        : <String, Object?>{};
    final origins = _metadataOrigins(metadata);
    final changedAt = updatedAt ?? DateTime.now().toUtc();
    bool accepts(String key) {
      final incoming = fieldOrigins[key]?.source ?? source;
      final current = origins[key]?.source;
      return force ||
          current == null ||
          _metadataPriority(incoming) >= _metadataPriority(current);
    }

    void write(String key, Object? value) {
      if (!accepts(key)) return;
      if (value == null || value is String && value.trim().isEmpty) {
        // An empty field is not a claim on it. Someone who corrects a title
        // and leaves the publisher blank has not decided that this work has
        // no publisher — recording them as its author would lock the field
        // for good and make every later match unable to fill it in.
        metadata.remove(key);
        origins.remove(key);
        return;
      }
      final normalized = value is String ? value.trim() : value;
      if (!fieldOrigins.containsKey(key) &&
          origins[key]?.source == source &&
          jsonEncode(metadata[key]) == jsonEncode(normalized)) {
        return;
      }
      metadata[key] = normalized;
      origins[key] =
          fieldOrigins[key] ??
          WorkMetadataOrigin(source: source, updatedAt: changedAt);
    }

    write('author', normalizedAuthors.first);
    write('authors', normalizedAuthors);
    write('subtitle', subtitle);
    if (alternateTitles != null) {
      write(
        'alternate_titles',
        alternateTitles
            .map((value) => value.trim())
            .where(
              (value) => value.isNotEmpty && value.trim() != normalizedTitle,
            )
            .toSet()
            .toList(growable: false),
      );
    }
    write(
      'narrators',
      narrators
          .map((value) => value.trim())
          .where((value) => value.isNotEmpty)
          .toSet()
          .toList(growable: false),
    );
    write('language', language);
    write('description', description);
    // Where a match came from, so a later run can go back to the same place
    // — an RSS feed for a podcast, an id at a service. Merged rather than
    // replaced: two providers know different things about the same work.
    if (externalIds != null && externalIds.isNotEmpty) {
      final existing = metadata['external_ids'];
      write('external_ids', {
        if (existing is Map)
          for (final entry in existing.entries)
            '${entry.key}': '${entry.value}',
        ...externalIds,
      });
    }
    write('publisher', publisher);
    write('published_year', publishedYear);
    // Older callers do not pass this optional field. Preserve an existing
    // classification until a dedicated policy editor explicitly changes it.
    if (normalizedSensitivity != null) {
      write('content_sensitivity', normalizedSensitivity);
    }
    if (genres != null) {
      write(
        'genres',
        genres
            .map((value) => value.trim())
            .where((value) => value.isNotEmpty)
            .toSet()
            .toList(growable: false),
      );
    }
    if (contentStyle != null) write('content_style', contentStyle);
    write('title', normalizedTitle);
    write('series', series);
    write('series_sequence', seriesSequence);
    metadata['_field_sources'] = _encodeMetadataOrigins(origins);
    final storedTitle = metadata['title'] as String? ?? normalizedTitle;
    final storedSeries = metadata['series'] as String?;
    final storedSequence = (metadata['series_sequence'] as num?)?.toDouble();
    _database.execute(
      '''
      UPDATE works SET title = ?, sort_title = ?, series_name = ?,
        series_sequence = ?, metadata_json = ?
      WHERE id = ?
      ''',
      [
        storedTitle,
        storedTitle.toLowerCase(),
        storedSeries,
        storedSequence,
        jsonEncode(metadata),
        workId,
      ],
    );
    final searchBody = [
      ..._metadataStrings(metadata['authors']),
      ..._metadataStrings(metadata['alternate_titles']),
      ?storedSeries,
      ..._metadataStrings(metadata['narrators']),
      ?metadata['subtitle'] as String?,
      ?metadata['description'] as String?,
    ].join(' ');
    final searchRows = _database.select(
      'SELECT 1 FROM search_index WHERE entity_type = ? AND entity_id = ?',
      ['work', workId],
    );
    if (searchRows.isEmpty) {
      _database.execute(
        'INSERT INTO search_index (entity_type, entity_id, title, body, tags) '
        'VALUES (?, ?, ?, ?, ?)',
        ['work', workId, storedTitle, searchBody, ''],
      );
    } else {
      _database.execute(
        'UPDATE search_index SET title = ?, body = ? '
        'WHERE entity_type = ? AND entity_id = ?',
        [storedTitle, searchBody, 'work', workId],
      );
    }
  }

  /// Applies only the fields a person selected in an external-metadata
  /// conflict. Unlike [updateWorkMetadata], omitted values are untouched.
  void applyImportedMetadataFields({
    required String workId,
    required Map<String, Object?> fields,
    required WorkMetadataSource source,
  }) {
    const allowed = {
      'title',
      'author',
      'authors',
      'subtitle',
      'alternate_titles',
      'series',
      'series_sequence',
      'narrators',
      'language',
      'description',
      'publisher',
      'published_year',
      'genres',
      'publication_status',
      'external_ids',
    };
    final rows = _database.select(
      'SELECT title, metadata_json FROM works WHERE id = ?',
      [workId],
    );
    if (rows.isEmpty) throw StateError('Werk wurde nicht gefunden.');
    final decoded = jsonDecode(rows.first['metadata_json'] as String);
    final metadata = decoded is Map
        ? Map<String, Object?>.from(decoded)
        : <String, Object?>{};
    final origins = _metadataOrigins(metadata);
    final changedAt = DateTime.now().toUtc();
    for (final entry in fields.entries) {
      if (!allowed.contains(entry.key) || _emptyMetadataValue(entry.value)) {
        continue;
      }
      if (entry.key == 'external_ids') {
        // Ids add up: one an import does not know is not wrong, and one
        // somebody set by hand is kept.
        final incoming = entry.value;
        if (incoming is! Map) continue;
        final existing = metadata['external_ids'];
        metadata['external_ids'] = {
          for (final id in incoming.entries)
            if (id.key is String && id.value is String) id.key: id.value,
          if (existing is Map)
            for (final id in existing.entries)
              if (id.key is String && id.value is String) id.key: id.value,
        };
      } else {
        metadata[entry.key] = entry.value;
      }
      origins[entry.key] = WorkMetadataOrigin(
        source: source,
        updatedAt: changedAt,
      );
      if (entry.key == 'authors' && entry.value is Iterable) {
        final authors = (entry.value as Iterable)
            .whereType<String>()
            .where((value) => value.trim().isNotEmpty)
            .toList(growable: false);
        if (authors.isNotEmpty) {
          metadata['author'] = authors.first;
          origins['author'] = WorkMetadataOrigin(
            source: source,
            updatedAt: changedAt,
          );
        }
      }
    }
    metadata['_field_sources'] = _encodeMetadataOrigins(origins);
    final title = metadata['title'] as String? ?? rows.first['title'] as String;
    final series = metadata['series'] as String?;
    final sequence = (metadata['series_sequence'] as num?)?.toDouble();
    _database.execute(
      '''
      UPDATE works SET title = ?, sort_title = ?, series_name = ?,
        series_sequence = ?, metadata_json = ? WHERE id = ?
      ''',
      [
        title,
        title.toLowerCase(),
        series,
        sequence,
        jsonEncode(metadata),
        workId,
      ],
    );
    final body = [
      ..._metadataStrings(metadata['authors']),
      ..._metadataStrings(metadata['alternate_titles']),
      ?series,
      ..._metadataStrings(metadata['narrators']),
      ?metadata['subtitle'] as String?,
      ?metadata['description'] as String?,
    ].join(' ');
    _database.execute(
      'UPDATE search_index SET title = ?, body = ? '
      'WHERE entity_type = ? AND entity_id = ?',
      [title, body, 'work', workId],
    );
  }

  static bool _emptyMetadataValue(Object? value) =>
      value == null ||
      value is String && value.trim().isEmpty ||
      value is Iterable && value.isEmpty;

  void setWorkStatuses({
    required String workId,
    String? publicationStatus,
    String? personalStatus,
  }) {
    final rows = _database.select(
      'SELECT metadata_json FROM works WHERE id = ?',
      [workId],
    );
    if (rows.isEmpty) throw StateError('Werk wurde nicht gefunden.');
    final decoded = jsonDecode(rows.first['metadata_json'] as String);
    final metadata = decoded is Map
        ? Map<String, Object?>.from(decoded)
        : <String, Object?>{};
    if (publicationStatus != null) {
      metadata['publication_status'] = publicationStatus;
    }
    if (personalStatus != null) metadata['personal_status'] = personalStatus;
    _database.execute('UPDATE works SET metadata_json = ? WHERE id = ?', [
      jsonEncode(metadata),
      workId,
    ]);
  }

  /// Changes the user-facing media classification without rescanning files.
  /// This is intentionally separate from metadata provider updates so a
  /// manual choice (for example Serie -> Anime-Serie) is not overwritten by
  /// the next online metadata refresh.
  void updateWorkKind({
    required String workId,
    required String kind,
    String? contentStyle,
    String? contentSensitivity,
  }) {
    const supported = {
      'movie',
      'tv',
      'video',
      'audiobook',
      'webnovel',
      'manga',
      'book',
      'document',
      'image',
      'podcast',
    };
    if (!supported.contains(kind)) {
      throw ArgumentError.value(kind, 'kind', 'Nicht unterstützter Medientyp.');
    }
    final normalizedSensitivity = contentSensitivity?.trim();
    if (normalizedSensitivity != null &&
        normalizedSensitivity.isNotEmpty &&
        !supportedContentSensitivities.contains(normalizedSensitivity)) {
      throw ArgumentError.value(
        contentSensitivity,
        'contentSensitivity',
        'Erwartet general, mature, adult_explicit oder unknown.',
      );
    }
    final rows = _database.select(
      'SELECT metadata_json FROM works WHERE id = ?',
      [workId],
    );
    if (rows.isEmpty) throw StateError('Werk wurde nicht gefunden.');
    final metadata = jsonDecode(rows.first['metadata_json'] as String) as Map;
    if (contentStyle == null) {
      metadata.remove('content_style');
    } else {
      metadata['content_style'] = contentStyle;
    }
    if (normalizedSensitivity == null || normalizedSensitivity.isEmpty) {
      metadata.remove('content_sensitivity');
    } else {
      metadata['content_sensitivity'] = normalizedSensitivity;
    }
    _database.execute(
      'UPDATE works SET kind = ?, metadata_json = ? WHERE id = ?',
      [kind, jsonEncode(metadata), workId],
    );
  }

  /// One work, read the same way the list reads it.
  ///
  /// Opening a work used to refresh the whole catalogue to move one progress
  /// bar. With twelve thousand works on a network share that is several
  /// seconds of reading database pages, every single time — which is what
  /// „es dauert ewig, bis es losgeht" actually was.
  LibraryWorkSummary? workSummary(String workId) =>
      _selectWorks(includeMissing: true, workId: workId).firstOrNull;

  /// Journal labels need no artwork, progress, tag or file joins.
  Map<String, String> workTitles(List<String> ids) {
    final titles = <String, String>{};
    for (var offset = 0; offset < ids.length; offset += 400) {
      final batch = ids.skip(offset).take(400).toList();
      final placeholders = List.filled(batch.length, '?').join(',');
      for (final row in _database.select(
        'SELECT id, title FROM works WHERE id IN ($placeholders)',
        batch,
      )) {
        titles[row['id'] as String] = row['title'] as String;
      }
    }
    return titles;
  }

  List<LibraryWorkSummary> listWorks({bool includeMissing = false}) =>
      _selectWorks(includeMissing: includeMissing);

  List<LibraryWorkSummary> _selectWorks({
    required bool includeMissing,
    String? workId,
  }) {
    final rows = _database.select(
      '''
      SELECT w.id, w.kind, w.title, w.series_name, w.series_sequence, w.added_at,
             w.source_path,
             w.metadata_json, w.status, w.source_id, w.availability,
             COUNT(content.id) AS file_count,
             CASE WHEN w.prefer_generated_cover = 1
                  THEN w.generated_cover_path
                  ELSE COALESCE(cover.path, w.generated_cover_path)
             END AS cover_path,
             cover.path AS folder_cover_path,
             (SELECT 1 FROM favourites f
               WHERE f.work_id = w.id AND f.user_id = fundus_user())
               AS is_favourite,
             w.backdrop_path AS backdrop_path,
             progress.numeric_value AS progress_position,
             progress.position_kind AS progress_kind,
             progress.position_key AS progress_key,
             progress.position_label AS progress_label,
             progress.position_schema_version AS progress_schema_version,
             progress.chapter_id AS progress_chapter_id,
             progress.element_id AS progress_element_id,
             progress.scroll_offset AS progress_scroll_offset,
             progress.file_id AS progress_file_id,
             progress.total AS progress_total,
             progress.finished AS progress_finished,
             progress.updated_at AS progress_updated_at,
             progress_file.position AS progress_track_index,
             (SELECT json_group_array(t.name)
                FROM work_tags wt JOIN tags t ON t.id = wt.tag_id
               WHERE wt.work_id = w.id) AS tags_json
      FROM works w
      LEFT JOIN work_files wf ON wf.work_id = w.id AND wf.role = 'content'
      LEFT JOIN files content ON content.id = wf.file_id
        AND content.status = 'available'
        AND substr(content.filename, 1, 2) <> '._'
      LEFT JOIN files cover ON cover.id = w.cover_file_id
        AND cover.status = 'available'
      LEFT JOIN progress ON progress.work_id = w.id
        AND progress.user_id = fundus_user()
      LEFT JOIN work_files progress_file ON progress_file.work_id = w.id
        AND progress_file.file_id = progress.file_id
        AND progress_file.role = 'content'
      WHERE w.kind != 'book_series'
        ${includeMissing ? '' : "AND w.status = 'available'"}
        ${workId == null ? '' : 'AND w.id = ?'}
      GROUP BY w.id
      ORDER BY COALESCE(w.series_name, w.title) COLLATE NOCASE,
               w.series_sequence, w.title COLLATE NOCASE
    ''',
      [?workId],
    );
    return rows
        .map((row) {
          final metadata =
              jsonDecode(row['metadata_json'] as String)
                  as Map<String, dynamic>;
          final author = metadata['author'] as String? ?? 'Unbekannt';
          final authors = _metadataStrings(metadata['authors']);
          return LibraryWorkSummary(
            id: row['id'] as String,
            kind: row['kind'] as String,
            title: row['title'] as String,
            author: author,
            authors: authors.isEmpty ? [author] : authors,
            series: row['series_name'] as String?,
            seriesSequence: (row['series_sequence'] as num?)?.toDouble(),
            fileCount: row['file_count'] as int,
            addedAt: DateTime.fromMillisecondsSinceEpoch(
              row['added_at'] as int,
            ),
            sourcePath: row['source_path'] as String? ?? '',
            favourite: row['is_favourite'] != null,
            coverPath: row['cover_path'] as String?,
            hasFolderCover: row['folder_cover_path'] != null,
            backdropPath: row['backdrop_path'] as String?,
            language: metadata['language'] as String?,
            subtitle: metadata['subtitle'] as String?,
            alternateTitles: _metadataStrings(metadata['alternate_titles']),
            description: metadata['description'] as String?,
            narrators: _metadataStrings(metadata['narrators']),
            genres: _metadataStrings(metadata['genres']),
            publisher: metadata['publisher'] as String?,
            publishedYear: (metadata['published_year'] as num?)?.round(),
            isbn: metadata['isbn'] as String?,
            asin: metadata['asin'] as String?,
            explicit: metadata['explicit'] as bool?,
            contentSensitivity: metadata['content_sensitivity'] is String
                ? metadata['content_sensitivity'] as String
                : null,
            contentStyle: metadata['content_style'] is String
                ? metadata['content_style'] as String
                : null,
            publicationStatus: metadata['publication_status'] is String
                ? metadata['publication_status'] as String
                : 'unknown',
            personalStatus: metadata['personal_status'] is String
                ? metadata['personal_status'] as String
                : 'unseen',
            externalIds: metadata['external_ids'] is Map
                ? {
                    for (final entry
                        in (metadata['external_ids'] as Map).entries)
                      '${entry.key}': '${entry.value}',
                  }
                : const {},
            abridged: metadata['abridged'] as bool?,
            progressPosition: row['progress_kind'] == 'time'
                ? _seconds(row['progress_position'])
                : null,
            progressDuration: row['progress_kind'] == 'time'
                ? _seconds(row['progress_total'])
                : null,
            mediaProgress: row['progress_kind'] is String
                ? MediaPosition.fromJson({
                    'kind': row['progress_kind'] as String,
                    'schema_version': row['progress_schema_version'] as int?,
                    'numeric_value': row['progress_position'] as num?,
                    'key': row['progress_key'] as String?,
                    'label': row['progress_label'] as String?,
                    'total': row['progress_total'] as num?,
                    'file_id': row['progress_file_id'] as String?,
                    'chapter_id': row['progress_chapter_id'] as String?,
                    'element_id': row['progress_element_id'] as String?,
                    'scroll_offset': row['progress_scroll_offset'] as num?,
                  })
                : null,
            progressTrackIndex: row['progress_track_index'] as int?,
            progressFinished: (row['progress_finished'] as int?) == 1,
            status: row['status'] as String,
            metadataOrigins: _metadataOrigins(metadata),
            tags: _metadataStrings(jsonDecode(row['tags_json'] as String)),
            lastListenedAt: row['progress_updated_at'] is int
                ? DateTime.fromMillisecondsSinceEpoch(
                    row['progress_updated_at'] as int,
                  )
                : null,
            offline:
                row['status'] == 'offline' ||
                row['availability'] == 'offline_copy',
            sourceId: row['source_id'] as String,
            availability: row['availability'] as String,
          );
        })
        .toList(growable: false);
  }

  static List<String> _metadataStrings(Object? value) => value is List
      ? value.whereType<String>().toList(growable: false)
      : const [];

  static int _metadataPriority(WorkMetadataSource source) => switch (source) {
    WorkMetadataSource.filename => 1,
    WorkMetadataSource.embedded => 2,
    WorkMetadataSource.sidecar => 3,
    WorkMetadataSource.abs => 3,
    WorkMetadataSource.fero => 3,
    WorkMetadataSource.nfo => 3,
    WorkMetadataSource.calibre => 3,
    WorkMetadataSource.plex => 3,
    WorkMetadataSource.online => 4,
    WorkMetadataSource.user => 5,
  };

  static Map<String, WorkMetadataOrigin> _metadataOrigins(
    Map<String, Object?> metadata,
  ) {
    final raw = metadata['_field_sources'];
    if (raw is! Map) return {};
    final result = <String, WorkMetadataOrigin>{};
    for (final entry in raw.entries) {
      if (entry.key is! String || entry.value is! Map) continue;
      final value = entry.value as Map;
      final source = WorkMetadataSource.values
          .where((candidate) => candidate.name == value['source'])
          .firstOrNull;
      final updatedAt = DateTime.tryParse(
        value['updated_at']?.toString() ?? '',
      );
      if (source != null && updatedAt != null) {
        result[entry.key as String] = WorkMetadataOrigin(
          source: source,
          updatedAt: updatedAt.toUtc(),
        );
      }
    }
    return result;
  }

  static Map<String, Object?> _encodeMetadataOrigins(
    Map<String, WorkMetadataOrigin> origins,
  ) => {
    for (final entry in origins.entries)
      entry.key: {
        'source': entry.value.source.name,
        'updated_at': entry.value.updatedAt.toUtc().toIso8601String(),
      },
  };

  static Duration? _seconds(Object? value) {
    if (value is! num || !value.isFinite || value < 0) return null;
    return Duration(
      microseconds: (value * Duration.microsecondsPerSecond).round(),
    );
  }

  List<
    ({
      String fileId,
      String path,
      String sourceId,
      String? offlinePath,
      String title,
      int position,
      int? durationMs,
      AudioTechnicalMetadata? audioMetadata,
      VideoEpisodeIdentity? episode,
      int sizeBytes,
      String contentRevision,
    })
  >
  playbackTracks(String workId) {
    final rows = _database.select(
      '''
      SELECT f.id, f.path, f.filename, wf.position, f.duration_ms,
             f.size, f.file_modified_at, f.content_hash,
             json_extract(w.metadata_json, '\$._remote_file_revisions') AS remote_revisions,
             f.source_id, f.offline_path, f.availability,
             f.container, f.audio_codec, f.codec_profile,
             f.audio_channels, f.sample_rate_hz,
             ${columnExists('files', 'video_episode_json') ? 'f.video_episode_json' : 'NULL'} AS video_episode_json
      FROM work_files wf
      JOIN files f ON f.id = wf.file_id
      JOIN works w ON w.id = wf.work_id
      WHERE wf.work_id = ? AND wf.role = 'content' AND f.status = 'available'
        AND substr(f.filename, 1, 2) <> '._'
        AND $_notTheCover
      ORDER BY wf.position, f.filename COLLATE NOCASE
      ''',
      [workId],
    );
    final remoteRevisions = rows.isEmpty
        ? const <String, Object?>{}
        : _decodeRemoteRevisions(rows.first['remote_revisions']);
    return rows
        .map(
          (row) => (
            fileId: row['id'] as String,
            path: row['path'] as String,
            sourceId: row['source_id'] as String? ?? localSourceId,
            offlinePath: row['offline_path'] as String?,
            title: row['filename'] as String,
            position: row['position'] as int,
            durationMs: row['duration_ms'] as int?,
            audioMetadata:
                row['container'] == null || row['audio_codec'] == null
                ? null
                : AudioTechnicalMetadata(
                    container: row['container'] as String,
                    codec: row['audio_codec'] as String,
                    profile: row['codec_profile'] as String?,
                    channels: row['audio_channels'] as int?,
                    sampleRateHz: row['sample_rate_hz'] as int?,
                  ),
            episode: _decodeVideoEpisode(row['video_episode_json']),
            sizeBytes: (row['size'] as num).toInt(),
            contentRevision: row['source_id'] != localSourceId
                ? remoteRevisions[row['id']] as String? ?? ''
                : '${row['file_modified_at']}:${row['content_hash'] ?? ''}',
          ),
        )
        .toList(growable: false);
  }

  static Map<String, Object?> _decodeRemoteRevisions(Object? raw) {
    if (raw is! String) return const {};
    final value = jsonDecode(raw);
    return value is Map ? Map<String, Object?>.from(value) : const {};
  }

  /// Snapshots indexed content for subscriptions, without reading media bytes.
  List<ContentUpdateFile> contentUpdateFiles(Set<String> workIds) {
    if (workIds.isEmpty) return const [];
    final ids = workIds.toList();
    final result = <ContentUpdateFile>[];
    // Stay below SQLite's bind limit and use work_files' primary index.
    for (var offset = 0; offset < ids.length; offset += 400) {
      final chunk = ids.skip(offset).take(400).toList();
      final rows = _database.select('''
        SELECT w.id AS work_id, w.source_id, w.source_path,
               ${columnExists('files', 'publication_manifest_json') ? 'f.publication_manifest_json' : 'NULL'} AS publication_manifest_json,
               json_extract(w.metadata_json, '\$._remote_file_revisions') AS remote_revisions,
               f.id, f.path, f.filename, f.size, f.file_modified_at, f.content_hash
        FROM work_files wf
        JOIN works w ON w.id = wf.work_id
        JOIN files f ON f.id = wf.file_id
        WHERE wf.work_id IN (${List.filled(chunk.length, '?').join(',')})
          AND wf.role = 'content' AND f.status = 'available'
          AND substr(f.filename, 1, 2) <> '._' AND $_notTheCover
        ORDER BY wf.work_id, wf.position, f.filename
      ''', chunk);
      final revisionsByWork = <String, Map<String, Object?>>{};
      for (final row in rows) {
        final path = row['path'] as String;
        final source = row['source_path'] as String;
        final remote = row['source_id'] != localSourceId;
        final revisions = remote
            ? revisionsByWork.putIfAbsent(
                row['work_id'] as String,
                () => _decodeRemoteRevisions(row['remote_revisions']),
              )
            : const <String, Object?>{};
        final revision = remote
            ? '${row['size']}:${revisions[row['id']] ?? ''}'
            : '${row['size']}:${row['file_modified_at']}:${row['content_hash'] ?? ''}';
        final manifest = _decodePublicationManifest(
          row['publication_manifest_json'],
        );
        result.add(
          ContentUpdateFile(
            workId: row['work_id'] as String,
            key: remote
                ? row['id'] as String
                : path.startsWith('$source/')
                ? path.substring(source.length + 1)
                : path == source
                ? row['filename'] as String
                : path,
            fileId: row['id'] as String,
            title: row['filename'] as String,
            revision: revision,
            units: manifest?.fileRevision == revision && manifest!.supported
                ? manifest.units
                : null,
          ),
        );
      }
    }
    return result;
  }

  ({
    String sourceId,
    String path,
    int sizeBytes,
    int modifiedAt,
    String revision,
  })?
  publicationFile(String fileId) {
    final rows = _database.select(
      '''
      SELECT f.source_id, f.path, f.size, f.file_modified_at, f.content_hash,
        json_extract(w.metadata_json, '\$._remote_file_revisions') AS remote_revisions
      FROM files f JOIN work_files wf ON wf.file_id = f.id
      JOIN works w ON w.id = wf.work_id
      WHERE f.id = ? AND f.status = 'available' AND wf.role = 'content'
      LIMIT 1
    ''',
      [fileId],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    final remote = row['source_id'] != localSourceId;
    final revision = remote
        ? _decodeRemoteRevisions(row['remote_revisions'])[fileId] ?? ''
        : '${row['file_modified_at']}:${row['content_hash'] ?? ''}';
    return (
      sourceId: row['source_id'] as String,
      path: row['path'] as String,
      sizeBytes: (row['size'] as num).toInt(),
      modifiedAt: row['file_modified_at'] as int,
      revision: '${row['size']}:$revision',
    );
  }

  PublicationManifest? publicationManifest(String fileId) {
    if (!columnExists('files', 'publication_manifest_json')) return null;
    final rows = _database.select(
      'SELECT publication_manifest_json FROM files WHERE id = ?',
      [fileId],
    );
    return rows.isEmpty
        ? null
        : _decodePublicationManifest(rows.first['publication_manifest_json']);
  }

  static PublicationManifest? _decodePublicationManifest(Object? value) {
    if (value is! String || value.length > PublicationManifest.maxBytes) {
      return null;
    }
    try {
      return PublicationManifest.fromJson(jsonDecode(value));
    } on FormatException {
      // A derived structural cache can be rebuilt; never expose its contents
      // as trusted chapter metadata after an invalid or future encoding.
      return null;
    }
  }

  void savePublicationManifest(String fileId, PublicationManifest manifest) {
    if (!columnExists('files', 'publication_manifest_json')) return;
    _database.execute(
      'UPDATE files SET publication_manifest_json = ? WHERE id = ?',
      [jsonEncode(manifest.toJson()), fileId],
    );
  }

  /// Writes down one stretch of listening, watching or reading.
  void recordPlayEvent({
    required String workId,
    required DateTime startedAt,
    required DateTime endedAt,
    required int secondsPlayed,
    required String deviceId,
    String? userId,
  }) {
    userId ??= profileId;
    if (!tableExists('play_events') || secondsPlayed <= 0) return;
    _database.execute(
      'INSERT INTO play_events (id, work_id, started_at, ended_at, '
      'seconds_played, device_id, user_id) '
      'SELECT ?, ?, ?, ?, ?, ?, ? WHERE EXISTS '
      '(SELECT 1 FROM works WHERE id = ?)',
      [
        FundusId.generate(),
        workId,
        startedAt.millisecondsSinceEpoch,
        endedAt.millisecondsSinceEpoch,
        secondsPlayed,
        deviceId,
        userId,
        workId,
      ],
    );
  }

  /// Adds up the play events between [from] and [until].
  UsageSummary usageSummary({
    required DateTime from,
    required DateTime until,
    Set<String> excludedWorkIds = const {},
    int topCount = 10,
    String? userId,
  }) {
    userId ??= profileId;
    if (!tableExists('play_events')) {
      return UsageSummary(from: from, until: until);
    }
    final rows = _database.select(
      '''
      SELECT e.work_id, e.started_at, e.seconds_played, w.title, w.kind
      FROM play_events e JOIN works w ON w.id = e.work_id
      WHERE e.user_id = ? AND e.started_at >= ? AND e.started_at < ?
      ''',
      [userId, from.millisecondsSinceEpoch, until.millisecondsSinceEpoch],
    );
    var total = 0;
    final byKind = <String, int>{};
    final byMonth = <int, int>{};
    final byWork = <String, ({String title, String kind, int seconds})>{};
    final days = <DateTime>{};
    for (final row in rows) {
      final workId = row['work_id'] as String;
      if (excludedWorkIds.contains(workId)) continue;
      final seconds = (row['seconds_played'] as num).toInt();
      final started = DateTime.fromMillisecondsSinceEpoch(
        row['started_at'] as int,
      );
      final kind = row['kind'] as String? ?? '';
      total += seconds;
      byKind[kind] = (byKind[kind] ?? 0) + seconds;
      byMonth[started.month] = (byMonth[started.month] ?? 0) + seconds;
      final previous = byWork[workId];
      byWork[workId] = (
        title: row['title'] as String? ?? '',
        kind: kind,
        seconds: (previous?.seconds ?? 0) + seconds,
      );
      days.add(DateTime(started.year, started.month, started.day));
    }
    final top = byWork.entries.toList()
      ..sort((a, b) => b.value.seconds.compareTo(a.value.seconds));
    final finished = _database.select(
      'SELECT work_id FROM progress WHERE user_id = ? AND finished = 1 '
      'AND updated_at >= ? AND updated_at < ?',
      [userId, from.millisecondsSinceEpoch, until.millisecondsSinceEpoch],
    );
    return UsageSummary(
      from: from,
      until: until,
      totalSeconds: total,
      secondsByKind: byKind,
      secondsByMonth: byMonth,
      topWorks: [
        for (final entry in top.take(topCount))
          (
            workId: entry.key,
            title: entry.value.title,
            kind: entry.value.kind,
            seconds: entry.value.seconds,
          ),
      ],
      activeDays: days,
      finishedWorks: finished
          .where((row) => !excludedWorkIds.contains(row['work_id']))
          .length,
    );
  }

  /// The subtitle files of a work, wherever their bytes are.
  List<
    ({
      String fileId,
      String path,
      String filename,
      String sourceId,
      String? offlinePath,
      String availability,
      int sizeBytes,
      String contentRevision,
    })
  >
  subtitleFiles(String workId) {
    final rows = _database.select(
      '''
      SELECT f.id, f.path, f.filename, f.size, f.source_id, f.offline_path,
             f.availability, f.file_modified_at, f.content_hash,
             json_extract(w.metadata_json, '\$._remote_file_revisions') AS remote_revisions
      FROM work_files wf
      JOIN files f ON f.id = wf.file_id
      JOIN works w ON w.id = wf.work_id
      WHERE wf.work_id = ? AND wf.role = 'subtitle' AND f.status = 'available'
        AND substr(f.filename, 1, 2) <> '._'
      ORDER BY wf.position, f.filename COLLATE NOCASE
      ''',
      [workId],
    );
    final remoteRevisions = rows.isEmpty
        ? const <String, Object?>{}
        : _decodeRemoteRevisions(rows.first['remote_revisions']);
    return [
      for (final row in rows)
        (
          fileId: row['id'] as String,
          path: row['path'] as String,
          filename: row['filename'] as String,
          sourceId: row['source_id'] as String? ?? localSourceId,
          offlinePath: row['offline_path'] as String?,
          availability: row['availability'] as String? ?? 'available',
          sizeBytes: (row['size'] as num).toInt(),
          contentRevision: row['source_id'] != localSourceId
              ? remoteRevisions[row['id']] as String? ?? ''
              : '${row['file_modified_at']}:${row['content_hash'] ?? ''}',
        ),
    ];
  }

  /// The work a subtitle file belongs to.
  String? workIdForSubtitle(String fileId) {
    final rows = _database.select(
      "SELECT work_id FROM work_files WHERE file_id = ? AND role = 'subtitle' "
      'LIMIT 1',
      [fileId],
    );
    return rows.isEmpty ? null : rows.first['work_id'] as String;
  }

  /// Finds the owning work without scanning every work's track list.
  String? workIdForFile(String fileId) {
    final rows = _database.select(
      'SELECT work_id FROM work_files WHERE file_id = ? AND role = \'content\' '
      'LIMIT 1',
      [fileId],
    );
    return rows.isEmpty ? null : rows.first['work_id'] as String;
  }

  static VideoEpisodeIdentity? _decodeVideoEpisode(Object? value) {
    if (value is! String || value.isEmpty) return null;
    try {
      return videoEpisodeFromJson(jsonDecode(value));
    } on FormatException {
      return null;
    }
  }

  LibraryPlaybackProgress? loadProgress(String workId) {
    final rows = _database.select(
      'SELECT * FROM progress WHERE work_id = ? AND user_id = ?',
      [workId, profileId],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    final latestRevision = _database.select(
      'SELECT snapshot_json FROM progress_revisions '
      'WHERE work_id = ? AND user_id = ? AND revision = ? LIMIT 1',
      [workId, profileId, row['revision']],
    );
    var checkpoint = false;
    var deviceName = '';
    if (latestRevision.isNotEmpty) {
      try {
        final snapshot =
            jsonDecode(latestRevision.first['snapshot_json'] as String) as Map;
        checkpoint = snapshot['checkpoint'] == true;
        deviceName = snapshot['device_name'] is String
            ? snapshot['device_name'] as String
            : '';
      } on Object {
        checkpoint = false;
      }
    }
    return LibraryPlaybackProgress(
      workId: workId,
      fileId: row['file_id'] as String?,
      position: MediaPosition.fromJson({
        'kind': row['position_kind'] as String,
        'schema_version': row['position_schema_version'] as int?,
        'numeric_value': row['numeric_value'] as num?,
        'key': row['position_key'] as String?,
        'label': row['position_label'] as String?,
        'total': row['total'] as num?,
        'file_id': row['file_id'] as String?,
        'chapter_id': row['chapter_id'] as String?,
        'element_id': row['element_id'] as String?,
        'scroll_offset': row['scroll_offset'] as num?,
      }),
      finished: (row['finished'] as int) == 1,
      revision: row['revision'] as int,
      updatedAt: DateTime.fromMillisecondsSinceEpoch(row['updated_at'] as int),
      deviceId: row['device_id'] as String,
      deviceName: deviceName,
      operationId: row['operation_id'] as String,
      checkpoint: checkpoint,
    );
  }

  /// Writes down a position this device did not take.
  ///
  /// One per work and user: the newest unanswered question replaces an older
  /// one, because being asked about three stale positions from last month is
  /// not being asked a question, it is being made to do bookkeeping.
  void recordProgressChoice(LibraryProgressChoice choice, {String? userId}) {
    userId ??= profileId;
    _database.execute(
      '''
      INSERT INTO progress_choices (
        work_id, user_id, position_json, file_id, finished, device_id,
        device_name, updated_at, recorded_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(work_id, user_id) DO UPDATE SET
        position_json = excluded.position_json,
        file_id = excluded.file_id,
        finished = excluded.finished,
        device_id = excluded.device_id,
        device_name = excluded.device_name,
        updated_at = excluded.updated_at,
        recorded_at = excluded.recorded_at
      ''',
      [
        choice.workId,
        userId,
        jsonEncode(choice.position.toJson()),
        choice.fileId,
        choice.finished ? 1 : 0,
        choice.deviceId,
        choice.deviceName,
        choice.updatedAt.toUtc().millisecondsSinceEpoch,
        choice.recordedAt.toUtc().millisecondsSinceEpoch,
      ],
    );
  }

  /// The open question for this work, if there is one.
  LibraryProgressChoice? progressChoice(String workId, {String? userId}) {
    userId ??= profileId;
    final rows = _database.select(
      'SELECT * FROM progress_choices WHERE work_id = ? AND user_id = ?',
      [workId, userId],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    try {
      return LibraryProgressChoice(
        workId: workId,
        userId: userId,
        position: MediaPosition.fromJson(
          jsonDecode(row['position_json'] as String) as Map<String, Object?>,
        ),
        fileId: row['file_id'] as String?,
        finished: (row['finished'] as int) == 1,
        deviceId: row['device_id'] as String,
        deviceName: row['device_name'] as String? ?? '',
        updatedAt: DateTime.fromMillisecondsSinceEpoch(
          row['updated_at'] as int,
          isUtc: true,
        ),
        recordedAt: DateTime.fromMillisecondsSinceEpoch(
          row['recorded_at'] as int,
          isUtc: true,
        ),
      );
    } on Object {
      // An unreadable row is a question nobody can answer; it is dropped
      // rather than kept as a dialog that cannot be dismissed.
      clearProgressChoice(workId, userId: userId);
      return null;
    }
  }

  /// Welche Werke seit [since] einen neuen Stand bekommen haben.
  ///
  /// Eine Bibliothek hat zehntausend Werke und ein paar Dutzend Stände. Wer
  /// wissen will, was sich geändert hat, fragt deshalb einmal danach statt
  /// zehntausendmal nach einem einzelnen Werk — das ist der Unterschied
  /// zwischen „das Regal ist gleich aktuell" und anderthalb Minuten Warten.
  List<({String workId, DateTime updatedAt})> progressChangedSince(
    DateTime? since, {
    String? userId,
    int limit = 500,
  }) {
    userId ??= profileId;
    final rows = _database.select(
      'SELECT work_id, updated_at FROM progress '
      'WHERE user_id = ? AND updated_at > ? '
      'ORDER BY updated_at ASC, work_id LIMIT ?',
      [userId, since?.toUtc().millisecondsSinceEpoch ?? 0, limit],
    );
    return [
      for (final row in rows)
        (
          workId: row['work_id'] as String,
          updatedAt: DateTime.fromMillisecondsSinceEpoch(
            row['updated_at'] as int,
            isUtc: true,
          ),
        ),
    ];
  }

  Stream<void> get annotationUpdates => _database.updates
      .where((e) => e.tableName == 'annotation_changes')
      .map((_) {});

  Stream<void> get personalChanges => _database.updates
      .where(
        (event) =>
            event.tableName == 'progress_revisions' ||
            event.tableName == 'annotation_changes',
      )
      .map((_) {});

  /// Only the peer's own unprotected, indexed offline media.
  int offlineMediaBytes(String source) =>
      _database
              .select(
                '''
      SELECT COALESCE(SUM(size),0) AS bytes FROM files f
      WHERE offline_path IS NOT NULL AND size>0 AND EXISTS (
        SELECT 1 FROM work_files a JOIN works w ON w.id=a.work_id
        WHERE a.file_id=f.id AND w.source_id=? AND
        COALESCE(json_extract(w.metadata_json,'\$.content_sensitivity'),'')!='adult_explicit')''',
                [source],
              )
              .single['bytes']
          as int;

  String personalHead({required bool protected}) {
    int latest(String table, String key) {
      if (!tableExists(table)) return 0;
      final rows = _database.select(
        '''SELECT r.$key AS n FROM $table r
      JOIN works w ON w.id=r.work_id WHERE r.user_id=fundus_user() AND w.source_id='local'
      AND (? OR COALESCE(json_extract(w.metadata_json,'\$.content_sensitivity'),'')!='adult_explicit')
      ORDER BY r.$key DESC LIMIT 1''',
        [protected ? 1 : 0],
      );
      return rows.isEmpty ? 0 : rows.single['n'] as int;
    }

    return "${latest('progress_revisions', 'id')}:${latest('annotation_changes', 'revision')}";
  }

  // Local readers also need mirrored works. Server pages must restrict the
  // result before applying LIMIT, including their cursor and more flag.
  String _pageVisibility(bool? includeProtected) {
    if (includeProtected == null) return '';
    final filter = includeProtected
        ? ''
        : "AND COALESCE(json_extract(w.metadata_json,'\$.content_sensitivity'),'')!='adult_explicit'";
    return "AND EXISTS (SELECT 1 FROM works w WHERE w.id=r.work_id AND w.source_id='local' $filter)";
  }

  List<({int cursor, String workId})> annotationPage(
    int after, {
    int limit = 26,
    bool? includeProtected,
  }) {
    if (!tableExists('annotation_changes')) return [];
    return [
      for (final r in _database.select(
        'SELECT revision,work_id FROM annotation_changes r WHERE user_id=fundus_user() AND revision>? '
        '${_pageVisibility(includeProtected)} ORDER BY revision LIMIT ?',
        [after, limit],
      ))
        (cursor: r['revision'] as int, workId: r['work_id'] as String),
    ];
  }

  /// The revision row ID is monotonic even for offline writes that arrive
  /// with old timestamps. Pruning always retains each work's latest revision.
  List<({int cursor, String workId, DateTime updatedAt})> progressPage(
    int after, {
    int limit = 25,
    bool? includeProtected,
  }) {
    final rows = _database.select(
      '''
      SELECT r.id AS cursor, p.work_id, p.updated_at FROM progress_revisions r
      JOIN progress p ON p.work_id=r.work_id AND p.user_id=r.user_id AND p.revision=r.revision
      WHERE r.user_id=fundus_user() AND r.id>? ${_pageVisibility(includeProtected)} ORDER BY r.id LIMIT ?
    ''',
      [after, limit],
    );
    return [
      for (final row in rows)
        (
          cursor: row['cursor'] as int,
          workId: row['work_id'] as String,
          updatedAt: DateTime.fromMillisecondsSinceEpoch(
            row['updated_at'] as int,
            isUtc: true,
          ),
        ),
    ];
  }

  /// Welche Werke überhaupt etwas haben, das sich abgleichen ließe.
  ///
  /// Ein Werk, das nie jemand geöffnet und nie jemand beschriftet hat, hat
  /// keinen Stand, keine Notiz, kein Lesezeichen und kein Schlagwort — es
  /// abzugleichen ist eine Anfrage, deren Antwort feststeht. Bei zehntausend
  /// Werken sind das zehntausend Anfragen für nichts, und genau daran ist der
  /// erste Abgleich nach dem Koppeln erstickt.
  /// Compare exactly the personal records covered by the peer protocol.
  /// Only digests leave the database worker, never private note contents.
  Map<String, int> votesByWork() {
    if (!tableExists('ratings')) return {};
    return {
      for (final row in _database.select(
        'SELECT work_id,SUM(value) AS score FROM ratings WHERE user_id=? GROUP BY work_id',
        [profileId],
      ))
        row['work_id'] as String: row['score'] as int,
    };
  }

  Map<String, List<String>> missingContentFiles() {
    final result = <String, List<String>>{};
    for (final row in _database.select('''
      SELECT wf.work_id,f.filename FROM work_files wf
      JOIN files f ON f.id=wf.file_id WHERE wf.role='content' AND f.status='missing'
      ''')) {
      (result[row['work_id'] as String] ??= []).add(row['filename'] as String);
    }
    return result;
  }

  /// Portable semantic markers, independent of each database's row ids and
  /// local receipt metadata. Never expose these before visibility filtering.
  Map<String, ({String? position, String? marks})> syncSignatures() {
    final positions = <String, String>{};
    final marks = <String, List<String>>{};
    String digest(Object value) => sha256
        .convert(utf8.encode(jsonEncode(value)))
        .toString()
        .substring(0, 32);
    for (final row in _database.select('''SELECT work_id,file_id,position_kind,
      position_schema_version,numeric_value,position_key,chapter_id,element_id,scroll_offset,finished
      FROM progress WHERE user_id=fundus_user()''')) {
      positions[row['work_id'] as String] = digest(row.values.toList());
    }
    for (final entry in const {
      'bookmarks': 'id,file_id,position_key,label,note,quote,color',
      'notes': 'id,markdown',
      'ratings': 'file_id,value,updated_at',
      'rating_deletions': 'file_key,updated_at',
      // A deletion on both sides agrees even if different edits preceded it.
      // Keep the original fingerprint locally for peers that still have a copy.
      'deleted_marks': 'mark_id',
    }.entries) {
      if (!tableExists(entry.key)) continue;
      for (final row in _database.select(
        'SELECT work_id,${entry.value} FROM ${entry.key} WHERE user_id=fundus_user()',
      )) {
        if (row['work_id'] case final String id) {
          (marks[id] ??= []).add(jsonEncode([entry.key, ...row.values]));
        }
      }
    }
    return {
      for (final id in {...positions.keys, ...marks.keys})
        id: (
          position: positions[id],
          marks: marks[id] == null ? null : digest(marks[id]!..sort()),
        ),
    };
  }

  Map<String, String> syncDigests() {
    final items = <String, List<String>>{};
    for (final table in [
      'progress',
      'bookmarks',
      'notes',
      'ratings',
      'rating_deletions',
      'deleted_marks',
    ]) {
      if (!tableExists(table)) continue;
      for (final row in _database.select(
        'SELECT * FROM $table WHERE user_id=?',
        [profileId],
      )) {
        if (row['work_id'] case final String id) {
          (items[id] ??= []).add(jsonEncode([table, ...row.values]));
        }
      }
    }
    return {
      for (final e in items.entries)
        e.key: sha256
            .convert(utf8.encode(jsonEncode(e.value..sort())))
            .toString(),
    };
  }

  Set<String> worksInSources(Set<String> ids, Set<String> sources) {
    if (ids.isEmpty || sources.isEmpty) return {};
    final result = <String>{};
    final candidates = ids.toList();
    for (var i = 0; i < candidates.length; i += 400) {
      final batch = candidates.skip(i).take(400).toList();
      final placeholders = List.filled(batch.length, '?').join(',');
      for (final row in _database.select(
        'SELECT id,source_id FROM works WHERE id IN ($placeholders)',
        batch,
      )) {
        if (sources.contains(row['source_id'])) result.add(row['id'] as String);
      }
    }
    return result;
  }

  Set<String> annotationWorkIds() => {
    for (final row in _database.select(
      'SELECT work_id FROM notes WHERE user_id=fundus_user() '
      'UNION SELECT work_id FROM bookmarks WHERE user_id=fundus_user()',
    ))
      if (row['work_id'] case final String id) id,
  };

  Set<String> worksWorthSyncing({String? userId}) {
    userId ??= profileId;
    final found = <String>{};
    void collect(String sql, [List<Object?> values = const []]) {
      for (final row in _database.select(sql, values)) {
        final workId = row['work_id'];
        if (workId is String) found.add(workId);
      }
    }

    collect('SELECT DISTINCT work_id FROM progress WHERE user_id = ?', [
      userId,
    ]);
    collect(
      'SELECT DISTINCT work_id FROM notes WHERE work_id IS NOT NULL '
      'AND user_id = ?',
      [userId],
    );
    collect('SELECT DISTINCT work_id FROM bookmarks WHERE user_id = ?', [
      userId,
    ]);
    collect('SELECT DISTINCT work_id FROM work_tags');
    for (final table in ['ratings', 'rating_deletions', 'deleted_marks']) {
      if (tableExists(table)) {
        collect('SELECT DISTINCT work_id FROM $table WHERE user_id = ?', [
          userId,
        ]);
      }
    }
    if (tableExists('highlights')) {
      collect('SELECT DISTINCT work_id FROM highlights WHERE user_id = ?', [
        userId,
      ]);
    }
    if (tableExists('watched_files')) {
      collect('SELECT DISTINCT work_id FROM watched_files WHERE user_id = ?', [
        userId,
      ]);
    }
    return found;
  }

  /// Every work that has an open question, for the one place that lists them.
  List<String> worksWithProgressChoices({String? userId}) {
    userId ??= profileId;
    final rows = _database.select(
      'SELECT work_id FROM progress_choices WHERE user_id = ? '
      'ORDER BY recorded_at DESC',
      [userId],
    );
    return [for (final row in rows) row['work_id'] as String];
  }

  void clearProgressChoice(String workId, {String? userId}) {
    userId ??= profileId;
    _database.execute(
      'DELETE FROM progress_choices WHERE work_id = ? AND user_id = ?',
      [workId, userId],
    );
  }

  /// The kind of one work, without loading the rest of it.
  String? workKind(String workId) {
    final rows = _database.select('SELECT kind FROM works WHERE id = ?', [
      workId,
    ]);
    return rows.isEmpty ? null : rows.first['kind'] as String?;
  }

  /// The progress history of a work, newest first.
  List<LibraryPlaybackRevision> listProgressRevisions(
    String workId, {
    int? limit,
  }) {
    final rows = _database.select(
      '''
      SELECT revision, operation_id, snapshot_json, created_at
      FROM progress_revisions
      WHERE work_id = ? AND user_id = fundus_user() AND json_valid(snapshot_json)
      ORDER BY revision DESC
      LIMIT ?
      ''',
      [workId, limit ?? -1],
    );
    return [for (final row in rows) _progressRevisionFromRow(workId, row)];
  }

  /// Intentional stop points, newest first, limited per device.
  ///
  /// Selected in SQL: the work screen asks on every build, and decoding the
  /// whole history in Dart for three rows per device was the slow part.
  List<LibraryPlaybackRevision> listCheckpointRevisions(
    String workId, {
    int perDevice = 3,
  }) {
    final rows = _database.select(
      r'''
      SELECT revision, operation_id, snapshot_json, created_at FROM (
        SELECT revision, operation_id, snapshot_json, created_at,
          ROW_NUMBER() OVER (
            PARTITION BY json_extract(snapshot_json, '$.device_id')
            ORDER BY revision DESC
          ) AS device_rank
        FROM progress_revisions
        WHERE work_id = ? AND user_id = fundus_user()
          AND CASE WHEN json_valid(snapshot_json)
            THEN json_extract(snapshot_json, '$.checkpoint') = 1
            ELSE 0 END
      )
      WHERE device_rank <= ?
      ORDER BY revision DESC
      ''',
      [workId, perDevice],
    );
    return [for (final row in rows) _progressRevisionFromRow(workId, row)];
  }

  LibraryPlaybackProgress restoreProgressRevision({
    required String workId,
    required int revision,
    required String deviceId,
    String deviceName = '',
    required String operationId,
  }) {
    final rows = _database.select(
      '''
      SELECT revision, operation_id, snapshot_json, created_at
      FROM progress_revisions
      WHERE work_id = ? AND user_id = fundus_user() AND revision = ?
        AND json_valid(snapshot_json)
      ''',
      [workId, revision],
    );
    final selected = rows.isEmpty
        ? null
        : _progressRevisionFromRow(workId, rows.first);
    if (selected == null || selected.fileId == null) {
      throw StateError('Fortschrittsrevision ist nicht wiederherstellbar.');
    }
    return saveMediaProgress(
      workId: workId,
      fileId: selected.fileId!,
      position: selected.position,
      finished: selected.finished,
      deviceId: deviceId,
      deviceName: deviceName,
      operationId: operationId,
    );
  }

  LibraryPlaybackRevision _progressRevisionFromRow(String workId, Row row) {
    final snapshot = jsonDecode(row['snapshot_json'] as String) as Map;
    final position = MediaPosition.fromJson(
      (snapshot['position'] as Map).cast<String, Object?>(),
    );
    return LibraryPlaybackRevision(
      workId: workId,
      fileId: position.fileId,
      position: position,
      finished: snapshot['finished'] == true,
      revision: row['revision'] as int,
      createdAt: DateTime.fromMillisecondsSinceEpoch(row['created_at'] as int),
      deviceId: snapshot['device_id'] is String
          ? snapshot['device_id'] as String
          : 'unknown',
      deviceName: snapshot['device_name'] is String
          ? snapshot['device_name'] as String
          : '',
      operationId: row['operation_id'] as String,
      checkpoint: snapshot['checkpoint'] == true,
    );
  }

  LibraryPlaybackProgress saveProgress({
    required String workId,
    required String fileId,
    required Duration position,
    Duration? duration,
    required bool finished,
    required String deviceId,
    String deviceName = '',
    required String operationId,
    bool checkpoint = false,
  }) => saveMediaProgress(
    workId: workId,
    fileId: fileId,
    position: MediaPosition(
      kind: MediaPositionKind.time,
      numericValue: position.inMilliseconds / 1000,
      total: duration == null ? null : duration.inMilliseconds / 1000,
      fileId: fileId,
    ),
    finished: finished,
    deviceId: deviceId,
    deviceName: deviceName,
    operationId: operationId,
    checkpoint: checkpoint,
  );

  LibraryPlaybackProgress saveMediaProgress({
    required String workId,
    required String fileId,
    required MediaPosition position,
    required bool finished,
    required String deviceId,
    String deviceName = '',
    required String operationId,
    DateTime? updatedAt,
    bool checkpoint = false,
    int? expectedRevision,
  }) {
    return transaction(() {
      final processed = _database.select(
        'SELECT 1 FROM progress_revisions WHERE operation_id = ? '
        'UNION ALL SELECT 1 FROM progress_operations WHERE operation_id = ? '
        'LIMIT 1',
        [operationId, operationId],
      );
      if (processed.isNotEmpty) {
        return loadProgress(workId) ??
            (throw StateError(
              'Verarbeitete Fortschrittsoperation ohne Zustand.',
            ));
      }
      final stored = loadProgress(workId);
      if (expectedRevision != null &&
          expectedRevision != (stored?.revision ?? 0)) {
        throw const ProgressChanged();
      }
      final revision = (stored?.revision ?? 0) + 1;
      // Wann jemand zuletzt an diesem Werk war, ist eine Eigenschaft des
      // Standes, nicht des Schreibvorgangs. Kommt er von einem anderen Gerät,
      // zählt dessen Zeitpunkt — sonst steht auf jedem Gerät eine andere
      // Reihenfolge unter „Zuletzt gesehen". Eine Uhr, die in der Zukunft
      // geht, wird auf jetzt zurückgeholt: sonst klebt ein Werk für immer
      // oben.
      final clock = DateTime.now().millisecondsSinceEpoch;
      final claimed = updatedAt?.millisecondsSinceEpoch;
      final now = claimed == null || claimed > clock ? clock : claimed;
      // How long the whole thing is does not change between two saves, and a
      // player that has not been told yet must not be able to unsay it: a
      // save without a total used to wipe the stored one, which left the work
      // with a position, no length, and therefore no way to say how far along
      // it is. It then vanished from "Fortsetzen" while still counting as
      // recently played.
      final total =
          position.total ??
          (stored?.position.fileId == fileId ? stored?.position.total : null);
      final mediaPosition = MediaPosition(
        kind: position.kind,
        schemaVersion: position.schemaVersion,
        numericValue: position.numericValue,
        key: position.key,
        total: total,
        fileId: fileId,
        chapterId: position.chapterId,
        elementId: position.elementId,
        scrollOffset: position.scrollOffset,
        label: position.label,
      );
      final snapshot = jsonEncode({
        'work_id': workId,
        'position': mediaPosition.toJson(),
        'finished': finished,
        'device_id': deviceId,
        'device_name': deviceName,
        'checkpoint': checkpoint,
      });
      _database.execute(
        '''
        INSERT INTO progress (
          work_id, user_id, file_id, position_kind, position_schema_version,
          numeric_value, position_key, position_label, chapter_id, element_id,
          scroll_offset, total, finished, revision,
          updated_at, device_id, operation_id
        ) VALUES (?, fundus_user(), ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(work_id, user_id) DO UPDATE SET
          file_id = excluded.file_id,
          position_kind = excluded.position_kind,
          position_schema_version = excluded.position_schema_version,
          numeric_value = excluded.numeric_value,
          position_key = excluded.position_key,
          position_label = excluded.position_label,
          chapter_id = excluded.chapter_id,
          element_id = excluded.element_id,
          scroll_offset = excluded.scroll_offset,
          total = excluded.total,
          finished = excluded.finished,
          revision = excluded.revision,
          updated_at = excluded.updated_at,
          device_id = excluded.device_id,
          operation_id = excluded.operation_id
        ''',
        [
          workId,
          fileId,
          mediaPosition.kind.name,
          mediaPosition.schemaVersion,
          mediaPosition.numericValue,
          mediaPosition.key,
          mediaPosition.label,
          mediaPosition.chapterId,
          mediaPosition.elementId,
          mediaPosition.scrollOffset,
          mediaPosition.total,
          finished ? 1 : 0,
          revision,
          now,
          deviceId,
          operationId,
        ],
      );
      _database.execute(
        '''
        INSERT INTO progress_revisions (
          work_id, user_id, revision, operation_id, snapshot_json, created_at
        ) VALUES (?, fundus_user(), ?, ?, ?, ?)
        ''',
        [workId, revision, operationId, snapshot, now],
      );
      _pruneProgressRevisions(workId: workId, now: clock);
      return loadProgress(workId)!;
    });
  }

  /// Drops the progress rows nobody will ask for again.
  ///
  /// Kept per work: the newest row of every device, its newest
  /// [progressCheckpointsKeptPerDevice] stop points, and the newest
  /// [progressAutosavesKept] autosaves. The ids of dropped rows stay known
  /// for [progressOperationMemory]; [rememberSince] limits that to rows
  /// created after it.
  void _pruneProgressRevisions({
    String? workId,
    String? userId,
    required int now,
    int? rememberSince,
  }) {
    userId ??= profileId;
    final rows = _database.select(
      '''
      WITH facts AS (
        SELECT id, work_id, user_id, revision,
          CASE WHEN json_valid(snapshot_json)
            THEN json_extract(snapshot_json, '\$.device_id') END AS device,
          CASE WHEN json_valid(snapshot_json)
            THEN (CASE WHEN json_extract(snapshot_json, '\$.checkpoint') = 1
              THEN 1 ELSE 0 END)
            ELSE 0 END AS checkpoint
        FROM progress_revisions
        ${workId == null ? '' : 'WHERE work_id = ? AND user_id = ?'}
      ), ranked AS (
        SELECT id, checkpoint,
          ROW_NUMBER() OVER (
            PARTITION BY work_id, user_id, device ORDER BY revision DESC
          ) AS device_rank,
          ROW_NUMBER() OVER (
            PARTITION BY work_id, user_id, device, checkpoint
            ORDER BY revision DESC
          ) AS device_kind_rank,
          ROW_NUMBER() OVER (
            PARTITION BY work_id, user_id, checkpoint ORDER BY revision DESC
          ) AS kind_rank
        FROM facts
      )
      SELECT id FROM ranked
      WHERE device_rank > 1
        AND NOT (checkpoint = 1 AND device_kind_rank <= ?)
        AND NOT (checkpoint = 0 AND kind_rank <= ?)
      ''',
      [
        if (workId != null) ...[workId, userId],
        progressCheckpointsKeptPerDevice,
        progressAutosavesKept,
      ],
    );
    final ids = [for (final row in rows) row['id'] as int];
    const chunkSize = 500;
    for (var start = 0; start < ids.length; start += chunkSize) {
      final end = start + chunkSize < ids.length
          ? start + chunkSize
          : ids.length;
      final chunk = ids.sublist(start, end);
      final marks = List.filled(chunk.length, '?').join(', ');
      _database.execute(
        'INSERT OR IGNORE INTO progress_operations (operation_id, seen_at) '
        'SELECT operation_id, ? FROM progress_revisions '
        'WHERE id IN ($marks) AND operation_id IS NOT NULL '
        'AND created_at >= ?',
        [now, ...chunk, rememberSince ?? 0],
      );
      _database.execute(
        'DELETE FROM progress_revisions WHERE id IN ($marks)',
        chunk,
      );
    }
    _database.execute('DELETE FROM progress_operations WHERE seen_at < ?', [
      now - progressOperationMemory.inMilliseconds,
    ]);
  }

  PlaybackSession savePlaybackSession(
    PlaybackSession session, {
    String? userId,
    String deviceId = 'desktop-local',
    int? expectedRevision,
  }) {
    userId ??= profileId;
    session.validate();
    return transaction(() {
      final previous = _database.select(
        'SELECT revision, user_id FROM playback_sessions WHERE id = ?',
        [session.id],
      );
      if (previous.isNotEmpty && previous.first['user_id'] != userId) {
        throw StateError('Sitzung gehört einem anderen Profil.');
      }
      final revision = previous.isEmpty
          ? 1
          : (previous.first['revision'] as int) + 1;
      final currentRevision = previous.isEmpty
          ? 0
          : previous.first['revision'] as int;
      if (expectedRevision != null && expectedRevision != currentRevision) {
        throw PlaybackSessionRevisionConflict(loadPlaybackSession(session.id)!);
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      _database.execute(
        '''
        INSERT INTO playback_sessions (
          id, playlist_id, playlist_revision, current_index,
          current_position_json, shuffle_order_json, repeat_mode,
          user_id, device_id, revision, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
          playlist_id = excluded.playlist_id,
          playlist_revision = excluded.playlist_revision,
          current_index = excluded.current_index,
          current_position_json = excluded.current_position_json,
          shuffle_order_json = excluded.shuffle_order_json,
          repeat_mode = excluded.repeat_mode,
          user_id = excluded.user_id,
          device_id = excluded.device_id,
          revision = excluded.revision,
          updated_at = excluded.updated_at
        ''',
        [
          session.id,
          session.playlistId,
          session.playlistRevision,
          session.currentIndex,
          jsonEncode(session.currentPosition.toJson()),
          jsonEncode(session.shuffleOrder),
          session.repeatMode.name,
          userId,
          deviceId,
          revision,
          now,
        ],
      );
      _database.execute(
        'DELETE FROM playback_session_items WHERE session_id = ?',
        [session.id],
      );
      for (final item in session.items) {
        _database.execute(
          '''
          INSERT INTO playback_session_items (
            session_id, work_id, file_ids_json, position
          ) VALUES (?, ?, ?, ?)
          ''',
          [session.id, item.workId, jsonEncode(item.fileIds), item.position],
        );
      }
      return loadPlaybackSession(session.id)!;
    });
  }

  PlaybackSession? loadPlaybackSession(String sessionId) {
    final rows = _database.select(
      'SELECT * FROM playback_sessions WHERE id = ? AND user_id=fundus_user()',
      [sessionId],
    );
    if (rows.isEmpty) return null;
    return _playbackSessionFromRow(rows.first);
  }

  PlaybackSession? latestPlaybackSession({String? userId}) {
    userId ??= profileId;
    final rows = _database.select(
      '''
      SELECT * FROM playback_sessions
      WHERE user_id = ?
      ORDER BY updated_at DESC
      LIMIT 1
      ''',
      [userId],
    );
    if (rows.isEmpty) return null;
    return _playbackSessionFromRow(rows.first);
  }

  PlaybackSession _playbackSessionFromRow(Row row) {
    final sessionId = row['id'] as String;
    final itemRows = _database.select(
      '''
      SELECT work_id, file_ids_json, position
      FROM playback_session_items
      WHERE session_id = ?
      ORDER BY position
      ''',
      [sessionId],
    );
    final positionJson = jsonDecode(row['current_position_json'] as String);
    final shuffleJson = jsonDecode(row['shuffle_order_json'] as String);
    final repeatName = row['repeat_mode'] as String;
    final session = PlaybackSession(
      id: sessionId,
      playlistId: row['playlist_id'] as String?,
      playlistRevision: row['playlist_revision'] as int?,
      items: [
        for (final item in itemRows)
          PlaybackSessionItem(
            workId: item['work_id'] as String,
            fileIds: (jsonDecode(item['file_ids_json'] as String) as List)
                .cast<String>(),
            position: item['position'] as int,
          ),
      ],
      currentIndex: row['current_index'] as int,
      currentPosition: MediaPosition.fromJson(
        (positionJson as Map).cast<String, Object?>(),
      ),
      repeatMode: RepeatMode.values.firstWhere(
        (mode) => mode.name == repeatName,
        orElse: () => RepeatMode.none,
      ),
      shuffleOrder: (shuffleJson as List).cast<int>(),
      revision: row['revision'] as int,
      updatedAt: DateTime.fromMillisecondsSinceEpoch(row['updated_at'] as int),
    );
    session.validate();
    return session;
  }

  List<LibraryPlaylist> listPlaylists() {
    final rows = _database.select(
      'SELECT * FROM playlists ORDER BY name COLLATE NOCASE, updated_at DESC',
    );
    return rows.map(_playlistFromRow).toList(growable: false);
  }

  LibraryPlaylist? loadPlaylist(String playlistId) {
    final rows = _database.select('SELECT * FROM playlists WHERE id = ?', [
      playlistId,
    ]);
    return rows.isEmpty ? null : _playlistFromRow(rows.first);
  }

  LibraryPlaylist savePlaylist({
    String? playlistId,
    required String name,
    List<String> workIds = const [],
    List<PlaylistEntry>? entries,
    LibraryPlaylistKind kind = LibraryPlaylistKind.manual,
    String? mediaType,
  }) {
    final lines =
        entries ?? [for (final workId in workIds) PlaylistEntry(workId)];
    final normalizedName = name.trim();
    if (normalizedName.isEmpty) {
      throw ArgumentError.value(name, 'name', 'Playlistname ist leer.');
    }
    final normalizedMediaType = mediaType?.trim();
    final id = playlistId ?? FundusId.generate();
    return transaction(() {
      final previous = _database.select(
        'SELECT revision, created_at FROM playlists WHERE id = ?',
        [id],
      );
      final now = DateTime.now().millisecondsSinceEpoch;
      final revision = previous.isEmpty
          ? 1
          : (previous.first['revision'] as int) + 1;
      final createdAt = previous.isEmpty
          ? now
          : previous.first['created_at'] as int;
      _database.execute(
        '''
        INSERT INTO playlists (
          id, name, kind, media_type, revision, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
          name = excluded.name,
          kind = excluded.kind,
          media_type = excluded.media_type,
          revision = excluded.revision,
          updated_at = excluded.updated_at
        ''',
        [
          id,
          normalizedName,
          kind.name,
          normalizedMediaType == null || normalizedMediaType.isEmpty
              ? null
              : normalizedMediaType,
          revision,
          createdAt,
          now,
        ],
      );
      _database.execute('DELETE FROM playlist_items WHERE playlist_id = ?', [
        id,
      ]);
      for (var position = 0; position < lines.length; position++) {
        _database.execute(
          '''
          INSERT INTO playlist_items (id, playlist_id, work_id, file_id, position)
          VALUES (?, ?, ?, ?, ?)
          ''',
          [
            FundusId.generate(),
            id,
            lines[position].workId,
            lines[position].fileId,
            position,
          ],
        );
      }
      return loadPlaylist(id)!;
    });
  }

  /// Übernimmt eine Liste so, wie sie woanders steht.
  ///
  /// Der Unterschied zu [savePlaylist] ist die Fassungsnummer: die wird hier
  /// nicht weitergezählt, sondern übernommen. Sonst zählten zwei Geräte sich
  /// gegenseitig hoch, ohne dass jemand etwas geändert hätte, und jede Runde
  /// sähe aus wie eine Änderung.
  void adoptPlaylist(LibraryPlaylist playlist) {
    transaction(() {
      _database.execute(
        '''
        INSERT INTO playlists (
          id, name, kind, media_type, revision, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
          name = excluded.name,
          kind = excluded.kind,
          media_type = excluded.media_type,
          revision = excluded.revision,
          updated_at = excluded.updated_at
        ''',
        [
          playlist.id,
          playlist.name,
          playlist.kind.name,
          playlist.mediaType,
          playlist.revision,
          playlist.createdAt.millisecondsSinceEpoch,
          playlist.updatedAt.millisecondsSinceEpoch,
        ],
      );
      _database.execute('DELETE FROM playlist_items WHERE playlist_id = ?', [
        playlist.id,
      ]);
      for (var position = 0; position < playlist.entries.length; position++) {
        _database.execute(
          '''
          INSERT INTO playlist_items (id, playlist_id, work_id, file_id, position)
          VALUES (?, ?, ?, ?, ?)
          ''',
          [
            FundusId.generate(),
            playlist.id,
            playlist.entries[position].workId,
            playlist.entries[position].fileId,
            position,
          ],
        );
      }
    });
  }

  void deletePlaylist(String playlistId) {
    _database.execute('DELETE FROM playlists WHERE id = ?', [playlistId]);
  }

  LibraryPlaylist _playlistFromRow(Row row) {
    final id = row['id'] as String;
    final items = _database.select(
      '''
      SELECT work_id, file_id FROM playlist_items
      WHERE playlist_id = ?
      ORDER BY position
      ''',
      [id],
    );
    final kindName = row['kind'] as String;
    return LibraryPlaylist(
      id: id,
      name: row['name'] as String,
      kind: LibraryPlaylistKind.values.firstWhere(
        (kind) => kind.name == kindName,
        orElse: () => LibraryPlaylistKind.manual,
      ),
      mediaType: row['media_type'] as String?,
      entries: [
        for (final item in items)
          PlaylistEntry(
            item['work_id'] as String,
            fileId: item['file_id'] as String?,
          ),
      ],
      revision: row['revision'] as int,
      createdAt: DateTime.fromMillisecondsSinceEpoch(row['created_at'] as int),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(row['updated_at'] as int),
    );
  }

  bool isLocalFilePath(String path) => _database.select(
    'SELECT 1 FROM files WHERE source_id = ? AND path = ? LIMIT 1',
    [localSourceId, path],
  ).isNotEmpty;

  String? workSourcePath(String workId) {
    final rows = _database.select(
      'SELECT source_path FROM works WHERE id = ?',
      [workId],
    );
    return rows.isEmpty ? null : rows.first['source_path'] as String;
  }

  bool hasSourceWorks(String id) => _database.select(
    'SELECT 1 FROM works WHERE source_id=? LIMIT 1',
    [id],
  ).isNotEmpty;

  List<String> missingRemoteCovers(String sourceId) => [
    for (final row in _database.select(
      "SELECT id FROM works WHERE source_id = ? "
      r"AND json_extract(metadata_json, '$.remote_has_cover') = 1 "
      "AND generated_cover_path IS NULL AND status = 'available'",
      [sourceId],
    ))
      row['id'] as String,
  ];

  bool remoteCoverStateUnknown(String sourceId) => _database.select(
    r"SELECT 1 FROM works WHERE source_id = ? AND status = 'available' AND json_type(metadata_json, '$.remote_has_cover') IS NULL LIMIT 1",
    [sourceId],
  ).isNotEmpty;

  String? workLanguage(String workId) {
    final rows = _database.select(
      'SELECT metadata_json FROM works WHERE id = ?',
      [workId],
    );
    if (rows.isEmpty) return null;
    final metadata =
        jsonDecode(rows.first['metadata_json'] as String)
            as Map<String, dynamic>;
    return metadata['language'] as String?;
  }

  void setWorkLanguage(
    String workId,
    String? language, {
    required WorkMetadataSource source,
    DateTime? updatedAt,
  }) {
    final rows = _database.select(
      'SELECT metadata_json FROM works WHERE id = ?',
      [workId],
    );
    if (rows.isEmpty) return;
    final metadata =
        jsonDecode(rows.first['metadata_json'] as String)
            as Map<String, dynamic>;
    final origins = _metadataOrigins(metadata);
    final current = origins['language']?.source;
    if (current != null &&
        _metadataPriority(current) > _metadataPriority(source)) {
      return;
    }
    final normalized = language?.trim();
    if (normalized == null || normalized.isEmpty) {
      metadata.remove('language');
    } else {
      metadata['language'] = normalized;
    }
    origins['language'] = WorkMetadataOrigin(
      source: source,
      updatedAt: (updatedAt ?? DateTime.now()).toUtc(),
    );
    metadata['_field_sources'] = _encodeMetadataOrigins(origins);
    _database.execute('UPDATE works SET metadata_json = ? WHERE id = ?', [
      jsonEncode(metadata),
      workId,
    ]);
  }

  /// Die Schlagwörter dieser Bibliothek.
  ///
  /// [includeProtected] entscheidet, ob die geschützten dabei sind. Der
  /// Standard ist „nein", und das ist Absicht: bis hierher gab es diese Frage
  /// gar nicht, und wer die Liste irgendwo hinschreibt, ohne sie zu stellen,
  /// verrät bei geschlossenem Schloss genau das, was verborgen sein soll. Die
  /// Filterleiste kam bislang nur deshalb ohne aus, weil sie ihre Wörter aus
  /// den sichtbaren Werken ableitet — ein Zufall, keine Zusicherung.
  ///
  /// Geschützt ist ein Wort auf zwei Weisen: ausdrücklich gekennzeichnet, oder
  /// weil es ausschließlich an geschützten Werken vorkommt. Das zweite ist das
  /// Netz unter dem ersten — kennzeichnen muss man daran denken, und bei einer
  /// gewachsenen Sammlung denkt niemand an alles.
  List<String> listTags({bool includeProtected = false}) {
    final rows = _database.select(
      includeProtected
          ? 'SELECT name FROM tags ORDER BY name COLLATE NOCASE'
          : '''
            SELECT t.name FROM tags t
            WHERE t.protected = 0
              AND EXISTS (
                SELECT 1 FROM work_tags wt
                JOIN works w ON w.id = wt.work_id
                WHERE wt.tag_id = t.id
                  AND COALESCE(
                    json_extract(w.metadata_json, '\$.content_sensitivity'),
                    ''
                  ) != 'adult_explicit'
              )
            ORDER BY t.name COLLATE NOCASE
            ''',
    );
    return rows.map((row) => row['name'] as String).toList(growable: false);
  }

  /// Kennzeichnet ein Schlagwort als geschützt, oder nimmt das zurück.
  void setTagProtected(String name, {required bool protected}) {
    _database.execute('UPDATE tags SET protected = ? WHERE name = ?', [
      protected ? 1 : 0,
      name.trim(),
    ]);
  }

  /// Ob dieses Schlagwort geschützt ist — ausdrücklich oder abgeleitet.
  bool isTagProtected(String name) {
    final rows = _database.select('SELECT protected FROM tags WHERE name = ?', [
      name.trim(),
    ]);
    if (rows.isEmpty) return false;
    if ((rows.first['protected'] as int? ?? 0) != 0) return true;
    return !listTags().contains(name.trim());
  }

  /// Die Eigenschaften, die es für eine Medienart gibt.
  ///
  /// Ohne [mediaKind] alle. Definitionen ohne Medienart gelten überall — sie
  /// stehen deshalb auch in der Antwort für eine bestimmte Art.
  List<WorkPropertyDefinition> listPropertyDefinitions({
    String? mediaKind,
    bool includeProtected = true,
  }) {
    final rows = _database.select(
      '''
      SELECT id, media_kind, name, value_type, options_json, protected, position
      FROM property_definitions
      WHERE (? IS NULL OR media_kind = ? OR media_kind = '')
        AND (? = 1 OR protected = 0)
      ORDER BY position, name COLLATE NOCASE
      ''',
      [mediaKind, mediaKind, includeProtected ? 1 : 0],
    );
    return [for (final row in rows) _propertyDefinition(row)];
  }

  WorkPropertyDefinition _propertyDefinition(Map<String, Object?> row) {
    final options = row['options_json'];
    return WorkPropertyDefinition(
      id: row['id'] as String,
      mediaKind: row['media_kind'] as String,
      name: row['name'] as String,
      // Eine unbekannte Art kommt aus einer neueren Fassung. Sie als Text zu
      // lesen zeigt wenigstens, was dasteht, statt die Zeile zu verschlucken.
      valueType:
          PropertyValueType.byName(row['value_type'] as String? ?? '') ??
          PropertyValueType.text,
      options: options is String
          ? [
              for (final entry in (jsonDecode(options) as List? ?? const []))
                '$entry',
            ]
          : const [],
      protected: (row['protected'] as int? ?? 0) != 0,
      position: row['position'] as int? ?? 0,
    );
  }

  /// Legt eine Eigenschaft an oder ändert sie.
  ///
  /// Der Name ist je Medienart eindeutig; wer denselben zweimal anlegt, ändert
  /// den ersten, statt einen Zwilling zu bekommen.
  WorkPropertyDefinition savePropertyDefinition({
    required String mediaKind,
    required String name,
    required PropertyValueType valueType,
    List<String> options = const [],
    bool protected = false,
    int position = 0,
    String? id,
  }) {
    final normalized = name.trim();
    if (normalized.isEmpty) {
      throw ArgumentError('Eine Eigenschaft braucht einen Namen.');
    }
    final existing = id != null
        ? _database.select('SELECT id FROM property_definitions WHERE id = ?', [
            id,
          ])
        : _database.select(
            'SELECT id FROM property_definitions '
            'WHERE media_kind = ? AND name = ?',
            [mediaKind, normalized],
          );
    final targetId = existing.isNotEmpty
        ? existing.first['id'] as String
        : id ?? FundusId.generate();
    _database.execute(
      '''
      INSERT INTO property_definitions
        (id, media_kind, name, value_type, options_json, protected, position)
      VALUES (?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET
        media_kind = excluded.media_kind,
        name = excluded.name,
        value_type = excluded.value_type,
        options_json = excluded.options_json,
        protected = excluded.protected,
        position = excluded.position
      ''',
      [
        targetId,
        mediaKind,
        normalized,
        valueType.name,
        jsonEncode(options),
        protected ? 1 : 0,
        position,
      ],
    );
    return WorkPropertyDefinition(
      id: targetId,
      mediaKind: mediaKind,
      name: normalized,
      valueType: valueType,
      options: options,
      protected: protected,
      position: position,
    );
  }

  /// Nimmt eine Eigenschaft samt aller ihrer Werte zurück.
  void deletePropertyDefinition(String id) {
    // Die Werte gehen über die Fremdschlüsselregel mit: eine Eigenschaft ohne
    // Definition wäre eine Zeile, die niemand mehr lesen kann.
    _database.execute('DELETE FROM property_definitions WHERE id = ?', [id]);
  }

  /// Was dieses Werk zu seinen Eigenschaften sagt.
  Map<String, WorkPropertyValue> loadWorkProperties(String workId) {
    final rows = _database.select(
      'SELECT definition_id, value_json, source, updated_at '
      'FROM work_properties WHERE work_id = ?',
      [workId],
    );
    return {
      for (final row in rows)
        if (WorkPropertyValue.decode(row['value_json'] as String)
            case final value?)
          row['definition_id'] as String: WorkPropertyValue(
            definitionId: row['definition_id'] as String,
            value: value,
            source: row['source'] as String? ?? 'user',
            updatedAt: DateTime.fromMillisecondsSinceEpoch(
              row['updated_at'] as int? ?? 0,
            ),
          ),
    };
  }

  /// Schreibt einen Wert, oder nimmt ihn weg, wenn er `null` ist.
  ///
  /// Geprüft wird gegen den Typ der Definition. Eine Datenbank, in der eine
  /// Bewertung als Zeichenkette steht, macht jede spätere Sortierung zu einem
  /// Sonderfall — und gemerkt wird es erst dort.
  void setWorkProperty({
    required String workId,
    required String definitionId,
    required Object? value,
    String source = 'user',
  }) {
    if (value == null) {
      _database.execute(
        'DELETE FROM work_properties WHERE work_id = ? AND definition_id = ?',
        [workId, definitionId],
      );
      return;
    }
    final rows = _database.select(
      'SELECT value_type FROM property_definitions WHERE id = ?',
      [definitionId],
    );
    if (rows.isEmpty) {
      throw ArgumentError('Diese Eigenschaft gibt es nicht: $definitionId');
    }
    final type =
        PropertyValueType.byName(rows.first['value_type'] as String? ?? '') ??
        PropertyValueType.text;
    if (!WorkPropertyValue.fits(type, value)) {
      throw ArgumentError('Der Wert passt nicht zu „${type.label}": $value');
    }
    final existing = _database.select(
      'SELECT value_json, source FROM work_properties WHERE work_id = ? AND definition_id = ?',
      [workId, definitionId],
    );
    if (existing.isNotEmpty &&
        existing.single['source'] == source &&
        existing.single['value_json'] == jsonEncode(value)) {
      return;
    }
    _database.execute(
      '''
      INSERT INTO work_properties
        (work_id, definition_id, value_json, source, updated_at)
      VALUES (?, ?, ?, ?, ?)
      ON CONFLICT(work_id, definition_id) DO UPDATE SET
        value_json = excluded.value_json,
        source = excluded.source,
        updated_at = excluded.updated_at
      ''',
      [
        workId,
        definitionId,
        jsonEncode(value),
        source,
        DateTime.now().millisecondsSinceEpoch,
      ],
    );
  }

  WorkAnnotations loadAnnotations(String workId) {
    final tagRows = _database.select(
      '''
      SELECT t.name
      FROM work_tags wt
      JOIN tags t ON t.id = wt.tag_id
      WHERE wt.work_id = ?
      ORDER BY t.name COLLATE NOCASE
      ''',
      [workId],
    );
    final noteRows = _database.select(
      '''
      SELECT id, markdown, updated_at
      FROM notes
      WHERE work_id = ? AND user_id = fundus_user()
      ORDER BY updated_at DESC, rowid DESC
      ''',
      [workId],
    );
    final bookmarkRows = _database.select(
      '''
      SELECT id, file_id, position_kind, numeric_value, position_key,
             position_label, label, note, color, quote, created_at
      FROM bookmarks
      WHERE work_id = ? AND user_id = fundus_user()
      ORDER BY numeric_value, created_at
      ''',
      [workId],
    );
    final ratingRows = tableExists('ratings')
        ? _database.select(
            'SELECT id, file_id, user_id, value, updated_at FROM ratings '
            "WHERE work_id = ? AND user_id = fundus_user() ORDER BY updated_at DESC",
            [workId],
          )
        : const <Row>[];
    return WorkAnnotations(
      deletedMarks: {
        if (tableExists('deleted_marks'))
          for (final row in _database.select(
            'SELECT mark_id,version FROM deleted_marks WHERE work_id=? AND user_id=fundus_user()',
            [workId],
          ))
            row['mark_id'] as String: row['version'] as String,
      },
      tags: tagRows.map((row) => row['name'] as String).toList(growable: false),
      note: noteRows.isEmpty ? '' : noteRows.first['markdown'] as String,
      notes: noteRows
          .map(
            (row) => LibraryNote(
              id: row['id'] as String,
              markdown: row['markdown'] as String,
              createdAt: DateTime.fromMillisecondsSinceEpoch(
                row['updated_at'] as int,
              ),
            ),
          )
          .toList(growable: false),
      bookmarks: bookmarkRows
          .where((row) => (row['quote'] as String?)?.trim().isEmpty ?? true)
          .map((row) {
            final fileId = row['file_id'] as String?;
            final storedKey = row['position_key'] as String?;
            MediaPosition? mediaPosition;
            if (storedKey != null && storedKey.startsWith('{')) {
              try {
                mediaPosition = MediaPosition.fromJson(
                  (jsonDecode(storedKey) as Map).cast<String, Object?>(),
                ).withFileId(fileId);
              } catch (_) {
                // Fall back to the legacy columns below.
              }
            }
            final kindName = row['position_kind'] as String? ?? 'time';
            final kind = MediaPositionKind.values
                .where((candidate) => candidate.name == kindName)
                .firstOrNull;
            mediaPosition ??= MediaPosition(
              kind: kind ?? MediaPositionKind.time,
              numericValue: (row['numeric_value'] as num?)?.toDouble() ?? 0,
              key: storedKey?.startsWith('{') ?? false ? null : storedKey,
              fileId: fileId,
              label: row['position_label'] as String?,
            );
            return LibraryBookmark(
              id: row['id'] as String,
              workId: workId,
              fileId: fileId,
              mediaPosition: mediaPosition,
              label: row['label'] as String?,
              note: row['note'] as String?,
              createdAt: DateTime.fromMillisecondsSinceEpoch(
                row['created_at'] as int,
              ),
            );
          })
          .toList(growable: false),
      highlights: bookmarkRows
          .where((row) => (row['quote'] as String?)?.trim().isNotEmpty ?? false)
          .map((row) {
            final fileId = row['file_id'] as String?;
            final storedKey = row['position_key'] as String?;
            MediaPosition mediaPosition;
            try {
              mediaPosition = MediaPosition.fromJson(
                (jsonDecode(storedKey!) as Map).cast<String, Object?>(),
              ).withFileId(fileId);
            } catch (_) {
              mediaPosition = MediaPosition(
                kind: MediaPositionKind.epubCfi,
                numericValue: (row['numeric_value'] as num?)?.toDouble() ?? 0,
                fileId: fileId,
                key: storedKey,
                label: row['position_label'] as String?,
              );
            }
            return LibraryHighlight(
              id: row['id'] as String,
              workId: workId,
              fileId: fileId,
              mediaPosition: mediaPosition,
              quote: (row['quote'] as String).trim(),
              color: row['color'] as String? ?? '#FFF176',
              note: row['note'] as String?,
              createdAt: DateTime.fromMillisecondsSinceEpoch(
                row['created_at'] as int,
              ),
            );
          })
          .toList(growable: false),
      deletedRatings: {
        if (tableExists('rating_deletions'))
          for (final row in _database.select(
            "SELECT file_key,updated_at FROM rating_deletions WHERE work_id=? AND user_id=fundus_user()",
            [workId],
          ))
            row['file_key'] as String: DateTime.fromMillisecondsSinceEpoch(
              row['updated_at'] as int,
              isUtc: true,
            ),
      },
      ratings: ratingRows
          .map(
            (row) => LibraryRating(
              id: row['id'] as String,
              workId: workId,
              fileId: row['file_id'] as String?,
              userId: row['user_id'] as String? ?? profileId,
              value: row['value'] as int,
              updatedAt: DateTime.fromMillisecondsSinceEpoch(
                row['updated_at'] as int,
              ),
            ),
          )
          .toList(growable: false),
    );
  }

  LibraryRating? setRating({
    required String workId,
    String? fileId,
    required int value,
    String? userId,
    DateTime? updatedAt,
  }) {
    final owner = userId ?? profileId;
    if (value != -1 && value != 1) {
      throw ArgumentError.value(value, 'value', 'Erwartet -1 oder 1.');
    }
    return transaction(() {
      final previous = _voteTime(workId, fileId, owner);
      final now = updatedAt?.millisecondsSinceEpoch ?? _nextVoteTime(previous);
      if (now < previous) return null;
      _database.execute(
        'DELETE FROM rating_deletions WHERE work_id=? AND file_key=? AND user_id=?',
        [workId, fileId ?? '', owner],
      );
      final id = FundusId.generate();
      _database.execute(
        '''
      INSERT INTO ratings (id, work_id, file_id, user_id, value, updated_at)
      VALUES (?, ?, ?, ?, ?, ?)
      ON CONFLICT DO UPDATE SET
        value = excluded.value, updated_at = excluded.updated_at
      ''',
        [id, workId, fileId, owner, value, now],
      );
      final rows = _database.select(
        'SELECT id, file_id, user_id, value, updated_at FROM ratings '
        'WHERE work_id = ? AND file_id IS ? AND user_id = ?',
        [workId, fileId, owner],
      );
      if (rows.isEmpty) return null;
      final row = rows.first;
      return LibraryRating(
        id: row['id'] as String,
        workId: workId,
        fileId: row['file_id'] as String?,
        userId: row['user_id'] as String? ?? owner,
        value: row['value'] as int,
        updatedAt: DateTime.fromMillisecondsSinceEpoch(
          row['updated_at'] as int,
        ),
      );
    });
  }

  int _voteTime(String workId, String? fileId, String userId) =>
      _database
              .select(
                '''
    SELECT MAX(updated_at) AS latest FROM (
      SELECT updated_at FROM ratings WHERE work_id=? AND file_id IS ? AND user_id=?
      UNION ALL SELECT updated_at FROM rating_deletions WHERE work_id=? AND file_key=? AND user_id=?
    )
  ''',
                [workId, fileId, userId, workId, fileId ?? '', userId],
              )
              .single['latest']
          as int? ??
      0;

  int _nextVoteTime(int previous) {
    final now = DateTime.now().millisecondsSinceEpoch;
    return now > previous ? now : previous + 1;
  }

  void deleteRating({
    required String workId,
    String? fileId,
    String? userId,
    DateTime? updatedAt,
  }) {
    final owner = userId ?? profileId;
    transaction(() {
      final previous = _voteTime(workId, fileId, owner);
      final now = updatedAt?.millisecondsSinceEpoch ?? _nextVoteTime(previous);
      if (now < previous) return;
      _database.execute(
        'DELETE FROM ratings WHERE work_id = ? AND file_id IS ? AND user_id = ?',
        [workId, fileId, owner],
      );
      _database.execute(
        'INSERT OR REPLACE INTO rating_deletions(work_id,file_key,user_id,updated_at) VALUES(?,?,?,?)',
        [workId, fileId ?? '', owner, now],
      );
    });
  }

  void replaceWorkTags(String workId, Iterable<String> names) {
    final normalized =
        {
            for (final name in names)
              if (name.trim().isNotEmpty) name.trim(),
          }.toList(growable: false)
          ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    transaction(() {
      _database.execute('DELETE FROM work_tags WHERE work_id = ?', [workId]);
      for (final name in normalized) {
        final existing = _database.select(
          'SELECT id FROM tags WHERE name = ? COLLATE NOCASE',
          [name],
        );
        final tagId = existing.isEmpty
            ? FundusId.generate()
            : existing.first['id'] as String;
        if (existing.isEmpty) {
          _database.execute('INSERT INTO tags (id, name) VALUES (?, ?)', [
            tagId,
            name,
          ]);
        }
        _database.execute(
          'INSERT INTO work_tags (work_id, tag_id) VALUES (?, ?)',
          [workId, tagId],
        );
      }
    });
  }

  void saveWorkNote(
    String workId,
    String markdown, {
    DateTime? updatedAt,
    String? id,
  }) {
    if (id != null && !FundusId.isSafe(id)) {
      throw const FormatException('Ungültige Notizkennung.');
    }
    final now = (updatedAt ?? DateTime.now()).millisecondsSinceEpoch;
    _database.execute(
      '''
      INSERT OR IGNORE INTO notes (id, work_id, user_id, markdown, revision, updated_at)
      VALUES (?, ?, fundus_user(), ?, 1, ?)
      ''',
      [id ?? FundusId.generate(), workId, markdown, now],
    );
  }

  LibraryBookmark addBookmark({
    required String workId,
    required String fileId,
    required Duration position,
    String? label,
    String? note,
    String? id,
    DateTime? createdAt,
  }) => addMediaBookmark(
    workId: workId,
    fileId: fileId,
    mediaPosition: MediaPosition(
      kind: MediaPositionKind.time,
      numericValue: position.inMilliseconds / 1000,
      fileId: fileId,
    ),
    label: label,
    note: note,
    id: id,
    createdAt: createdAt,
  );

  LibraryBookmark addMediaBookmark({
    required String workId,
    required String fileId,
    required MediaPosition mediaPosition,
    String? label,
    String? note,
    String? id,
    DateTime? createdAt,
  }) {
    var bookmarkId = id ?? FundusId.generate();
    if (id != null) {
      final existing = _database.select(
        'SELECT work_id,user_id FROM bookmarks WHERE id = ?',
        [id],
      );
      if (existing.isNotEmpty &&
          (existing.first['work_id'] != workId ||
              existing.first['user_id'] != profileId)) {
        bookmarkId = FundusId.generate();
      }
    }
    final bookmark = LibraryBookmark(
      id: bookmarkId,
      workId: workId,
      fileId: fileId,
      mediaPosition: mediaPosition,
      label: label?.trim().isEmpty ?? true ? null : label!.trim(),
      note: note?.trim().isEmpty ?? true ? null : note!.trim(),
      createdAt: createdAt ?? DateTime.now(),
    );
    _database.execute(
      '''
      INSERT INTO bookmarks (
        id, work_id, file_id, user_id, position_kind, numeric_value,
        position_key, position_label, label, note, created_at
      ) VALUES (?, ?, ?, fundus_user(), ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET
        file_id = excluded.file_id,
        position_kind = excluded.position_kind,
        numeric_value = excluded.numeric_value,
        position_key = excluded.position_key,
        position_label = excluded.position_label,
        label = excluded.label,
        note = excluded.note
      ''',
      [
        bookmark.id,
        bookmark.workId,
        bookmark.fileId,
        bookmark.mediaPosition.kind.name,
        bookmark.mediaPosition.numericValue,
        jsonEncode(bookmark.mediaPosition.toJson()),
        bookmark.mediaPosition.label ?? bookmark.mediaPosition.displayValue,
        bookmark.label,
        bookmark.note,
        bookmark.createdAt.millisecondsSinceEpoch,
      ],
    );
    return bookmark;
  }

  List<({String id, String text, DateTime deletedAt})> recoverableMarks(
    String workId,
  ) {
    if (!tableExists('deleted_marks')) return [];
    final marks = <({String id, String text, DateTime deletedAt})>[];
    for (final row in _database.select(
      'SELECT mark_id,snapshot,deleted_at FROM deleted_marks '
      'WHERE work_id=? AND user_id=fundus_user() AND snapshot IS NOT NULL ORDER BY deleted_at DESC',
      [workId],
    )) {
      final data = jsonDecode(row['snapshot'] as String) as Map;
      marks.add((
        id: row['mark_id'] as String,
        text: (data['label'] ?? data['quote'] ?? data['note'] ?? 'Lesezeichen')
            .toString(),
        deletedAt: DateTime.fromMillisecondsSinceEpoch(
          row['deleted_at'] as int,
        ),
      ));
    }
    return marks;
  }

  /// Restore under a new ID so the old deletion remains valid offline.
  String recoverMark(String workId, String id) => transaction(() {
    final row = _database.select(
      'SELECT snapshot FROM deleted_marks WHERE work_id=? '
      'AND mark_id=? AND user_id=fundus_user() AND snapshot IS NOT NULL',
      [workId, id],
    ).single;
    final data = jsonDecode(row['snapshot'] as String) as Map;
    final position = MediaPosition.fromJson(
      jsonDecode(data['position_key'] as String) as Map<String, dynamic>,
    );
    final file = data['file_id'] as String;
    if (_database.select(
      "SELECT 1 FROM work_files WHERE work_id=? AND file_id=? AND role='content'",
      [workId, file],
    ).isEmpty) {
      throw StateError('Die zugehörige Datei fehlt.');
    }
    final result = data['quote'] == null
        ? addMediaBookmark(
            workId: workId,
            fileId: file,
            mediaPosition: position,
            note: data['note'] as String?,
            label: data['label'] as String?,
          ).id
        : addTextHighlight(
            workId: workId,
            fileId: file,
            mediaPosition: position,
            note: data['note'] as String?,
            quote: data['quote'] as String,
            color: data['color'] as String? ?? '#FFF176',
          ).id;
    _database.execute(
      'UPDATE deleted_marks SET snapshot=NULL WHERE work_id=? AND mark_id=? AND user_id=fundus_user()',
      [workId, id],
    );
    return result;
  });

  bool resolveMarkConflict(
    MarkConflict conflict, {
    required bool keep,
  }) => transaction(() {
    final c = conflict;
    final here = loadAnnotations(c.workId);
    if ((c.localDeleted ? here.deletedMarks[c.id] : here.versionOf(c.id)) !=
        c.localVersion) {
      return false;
    }
    if (!c.localDeleted) {
      if (!c.remoteDeleted && !keep) return false;
      if (keep) {
        // Preserve the local version under a fresh identity. The next sync
        // imports the peer's version or its tombstone at the original ID.
        _database.execute(
          'UPDATE bookmarks SET id=? WHERE work_id=? AND id=? AND user_id=fundus_user()',
          [FundusId.generate(), c.workId, c.id],
        );
        return true;
      }
      return applyMarkDeletion(c.workId, c.id, expected: c.localVersion);
    }
    if (c.remoteDeleted) return false;
    if (keep) {
      final file = c.bookmark?.fileId ?? c.highlight?.fileId;
      if (file == null ||
          _database.select(
            "SELECT 1 FROM work_files WHERE work_id=? AND file_id=? AND role='content'",
            [c.workId, file],
          ).isEmpty) {
        return false;
      }
      if (c.bookmark case final b?) {
        addMediaBookmark(
          workId: c.workId,
          fileId: file,
          mediaPosition: b.mediaPosition,
          label: b.label,
          note: b.note,
          createdAt: b.createdAt,
        );
      } else if (c.highlight case final h?) {
        addTextHighlight(
          workId: c.workId,
          fileId: file,
          mediaPosition: h.mediaPosition,
          quote: h.quote,
          color: h.color,
          note: h.note,
          createdAt: h.createdAt,
        );
      } else {
        return false;
      }
    }
    // Only authorize deletion of the remote version the user just saw.
    _database.execute(
      'UPDATE deleted_marks SET version=? WHERE work_id=? AND mark_id=? AND user_id=fundus_user()',
      [c.remoteVersion, c.workId, c.id],
    );
    return true;
  });

  bool applyMarkDeletion(
    String workId,
    String id, {
    String? expected,
    bool? highlight,
  }) => transaction(() {
    final current = loadAnnotations(workId);
    final actual = current.versionOf(id);
    if (expected != null && actual != null && actual != expected) return false;
    if (current.deletedMarks.containsKey(id)) {
      return current.deletedMarks[id] == (expected ?? current.deletedMarks[id]);
    }
    if (actual == null && expected == null) return false;
    final row = _database.select(
      'SELECT file_id,position_key,label,quote,color,note FROM bookmarks '
      'WHERE id=? AND work_id=? AND user_id=fundus_user()',
      [id, workId],
    ).firstOrNull;
    if (highlight != null && (row?['quote'] != null) != highlight) return false;
    _database.execute(
      'INSERT INTO deleted_marks(work_id,user_id,mark_id,version,deleted_at,snapshot) '
      'VALUES(?,fundus_user(),?,?,?,?)',
      [
        workId,
        id,
        actual ?? expected,
        DateTime.now().toUtc().millisecondsSinceEpoch,
        row == null ? null : jsonEncode(Map<String, Object?>.from(row)),
      ],
    );
    _database.execute(
      'DELETE FROM bookmarks WHERE work_id=? AND user_id=fundus_user() AND id=?',
      [workId, id],
    );
    return true;
  });

  bool canInsertMark(String id) => _database.select(
    'SELECT 1 FROM bookmarks WHERE id=? UNION ALL SELECT 1 FROM deleted_marks WHERE mark_id=? LIMIT 1',
    [id, id],
  ).isEmpty;

  void deleteBookmark(String workId, String bookmarkId) {
    applyMarkDeletion(workId, bookmarkId, highlight: false);
  }

  LibraryHighlight addTextHighlight({
    String? id,
    required String workId,
    required String fileId,
    required MediaPosition mediaPosition,
    required String quote,
    String color = '#FFF176',
    String? note,
    DateTime? createdAt,
  }) {
    final highlight = LibraryHighlight(
      id: id ?? FundusId.generate(),
      workId: workId,
      fileId: fileId,
      mediaPosition: mediaPosition,
      quote: quote.trim(),
      color: color,
      note: note?.trim().isEmpty ?? true ? null : note!.trim(),
      createdAt: createdAt ?? DateTime.now(),
    );
    _database.execute(
      '''
      INSERT INTO bookmarks (
        id, work_id, file_id, user_id, position_kind, numeric_value,
        position_key, position_label, note, color, quote, created_at
      ) VALUES (?, ?, ?, fundus_user(), ?, ?, ?, ?, ?, ?, ?, ?)
      ''',
      [
        highlight.id,
        highlight.workId,
        highlight.fileId,
        highlight.mediaPosition.kind.name,
        highlight.mediaPosition.numericValue,
        jsonEncode(highlight.mediaPosition.toJson()),
        highlight.mediaPosition.label ?? highlight.mediaPosition.displayValue,
        highlight.note,
        highlight.color,
        highlight.quote,
        highlight.createdAt.millisecondsSinceEpoch,
      ],
    );
    return highlight;
  }

  void deleteHighlight(String workId, String highlightId) {
    applyMarkDeletion(workId, highlightId, highlight: true);
  }

  /// Size and modification time of every file this vault has indexed.
  ///
  /// A scan compares against this to decide what it has to open at all.
  Map<String, ({int size, int modifiedAt})> indexedFileStamps() {
    final rows = _database.select(
      "SELECT path, size, file_modified_at FROM files "
      "WHERE source_id = ? AND status = 'available'",
      [localSourceId],
    );
    return {
      for (final row in rows)
        row['path'] as String: (
          size: (row['size'] as num).toInt(),
          modifiedAt: (row['file_modified_at'] as num).toInt(),
        ),
    };
  }

  /// The file ids this vault holds, by relative path.
  Map<String, String> indexedFileIds() {
    final rows = _database.select(
      'SELECT path, id FROM files WHERE source_id = ?',
      [localSourceId],
    );
    return {for (final row in rows) row['path'] as String: row['id'] as String};
  }

  /// Marks everything this vault holds and the walk did not meet as missing.
  ///
  /// [below] scopes the judgement: a check that only walked `Serien` has seen
  /// nothing about `Filme` and must not claim those files are gone.
  void markUnseenFilesMissing(
    Set<String> seenPaths, {
    String? below,
    List<String> spare = const [],
  }) {
    // Only this vault's own rows are affected — a mirrored peer catalogue is
    // not evidence about the local disk.
    final scope = below == null || below.isEmpty
        ? null
        : below.endsWith('/')
        ? below
        : '$below/';
    _database.execute('CREATE TEMP TABLE IF NOT EXISTS seen_paths (path TEXT)');
    _database.execute('DELETE FROM seen_paths');
    final insert = _database.prepare(
      'INSERT INTO seen_paths (path) VALUES (?)',
    );
    try {
      for (final path in seenPaths) {
        insert.execute([path]);
      }
    } finally {
      insert.close();
    }
    // Files below a folder that would not open are left exactly as they are:
    // not seeing something is not the same as it being gone.
    final spared = [
      for (final folder in spare)
        if (folder.isNotEmpty) folder.endsWith('/') ? folder : '$folder/',
    ];
    _database.execute(
      "UPDATE files SET status = 'missing', availability = 'unreachable' "
      'WHERE source_id = ? '
      '${scope == null ? '' : 'AND path LIKE ? '}'
      '${spared.map((_) => 'AND path NOT LIKE ? ').join()}'
      'AND path NOT IN (SELECT path FROM seen_paths)',
      [
        localSourceId,
        if (scope != null) '$scope%',
        for (final folder in spared) '$folder%',
      ],
    );
    _database.execute(
      "UPDATE files SET status = 'available', availability = 'available' "
      'WHERE source_id = ? AND path IN (SELECT path FROM seen_paths)',
      [localSourceId],
    );
    _database.execute('DELETE FROM seen_paths');
  }

  String? findMovedAudiobookWorkId(AudiobookImportCandidate candidate) {
    final destination = _database.select(
      'SELECT id FROM works WHERE source_id = ? AND source_path = ?',
      [localSourceId, candidate.directory],
    );
    if (destination.isNotEmpty) return null;
    final expected = _fileSignature(candidate.audioFiles);
    final staleWorks = _database.select(
      '''
      SELECT w.id
      FROM works w
      WHERE w.kind = ? AND w.source_path != ?
        AND NOT EXISTS (
          SELECT 1 FROM work_files wf
          JOIN files f ON f.id = wf.file_id
          WHERE wf.work_id = w.id AND wf.role = 'content'
            AND f.status = 'available'
        )
    ''',
      [candidate.kind, candidate.directory],
    );
    final matches = <String>[];
    for (final row in staleWorks) {
      final workId = row['id'] as String;
      final files = _database.select(
        '''
        SELECT f.filename, f.size
        FROM work_files wf
        JOIN files f ON f.id = wf.file_id
        WHERE wf.work_id = ? AND wf.role = 'content'
      ''',
        [workId],
      );
      final actual = <String, int>{};
      for (final file in files) {
        final key = '${file['filename']}\u0000${file['size']}';
        actual[key] = (actual[key] ?? 0) + 1;
      }
      if (_sameSignature(expected, actual)) matches.add(workId);
    }
    return matches.length == 1 ? matches.single : null;
  }

  void markWorksWithoutAvailableContentMissing() {
    _database.execute('''
      UPDATE works SET status = 'missing'
      WHERE kind != 'book_series' AND NOT EXISTS (
        SELECT 1 FROM work_files wf
        JOIN files f ON f.id = wf.file_id
        WHERE wf.work_id = works.id AND wf.role = 'content'
          AND f.status = 'available'
      )
    ''');
  }

  void deleteMissingWork(String workId) {
    transaction(() {
      final rows = _database.select('SELECT status FROM works WHERE id = ?', [
        workId,
      ]);
      if (rows.isEmpty) return;
      if (rows.single['status'] != 'missing') {
        throw StateError('Nur fehlende Werke können bereinigt werden.');
      }
      _database.execute('DELETE FROM works WHERE id = ?', [workId]);
      _database.execute('''
        DELETE FROM files
        WHERE status = 'missing' AND NOT EXISTS (
          SELECT 1 FROM work_files WHERE work_files.file_id = files.id
        )
      ''');
    });
  }

  static Map<String, int> _fileSignature(Iterable<ScannedFile> files) {
    final signature = <String, int>{};
    for (final file in files) {
      final key = '${file.filename}\u0000${file.size}';
      signature[key] = (signature[key] ?? 0) + 1;
    }
    return signature;
  }

  static bool _sameSignature(Map<String, int> left, Map<String, int> right) {
    if (left.isEmpty || left.length != right.length) return false;
    for (final entry in left.entries) {
      if (right[entry.key] != entry.value) return false;
    }
    return true;
  }

  String _upsertWork({
    required String kind,
    required String sourcePath,
    required String title,
    required Map<String, Object?> metadata,
    String? parentId,
    String? seriesName,
    double? seriesSequence,
    String? preferredId,
    WorkMetadataSource source = WorkMetadataSource.filename,
  }) {
    final existing = _database.select(
      'SELECT id FROM works WHERE source_id = ? AND source_path = ?',
      [localSourceId, sourcePath],
    );
    final preferred = preferredId == null
        ? null
        : _database.select('SELECT id FROM works WHERE id = ?', [preferredId]);
    final targetId = preferred?.isNotEmpty ?? false
        ? preferredId
        : existing.isEmpty
        ? null
        : existing.first['id'] as String;
    final mergedMetadata = <String, Object?>{};
    if (targetId != null) {
      final previous = _database.select(
        'SELECT title, series_name, series_sequence, metadata_json '
        'FROM works WHERE id = ?',
        [targetId],
      );
      if (previous.isNotEmpty) {
        final decoded = jsonDecode(previous.first['metadata_json'] as String);
        if (decoded is Map<String, dynamic>) mergedMetadata.addAll(decoded);
        mergedMetadata.putIfAbsent('title', () => previous.first['title']);
        mergedMetadata.putIfAbsent(
          'series',
          () => previous.first['series_name'],
        );
        mergedMetadata.putIfAbsent(
          'series_sequence',
          () => previous.first['series_sequence'],
        );
      }
    }
    final origins = _metadataOrigins(mergedMetadata);
    final changedAt = DateTime.now().toUtc();
    final incoming = <String, Object?>{
      ...metadata,
      'title': title,
      'series': ?seriesName,
      'series_sequence': ?seriesSequence,
    };
    for (final entry in incoming.entries) {
      final current = origins[entry.key]?.source;
      if (current != null &&
          _metadataPriority(current) > _metadataPriority(source)) {
        continue;
      }
      if (current == source &&
          jsonEncode(mergedMetadata[entry.key]) == jsonEncode(entry.value)) {
        continue;
      }
      mergedMetadata[entry.key] = entry.value;
      origins[entry.key] = WorkMetadataOrigin(
        source: source,
        updatedAt: changedAt,
      );
    }
    mergedMetadata['_field_sources'] = _encodeMetadataOrigins(origins);
    final resolvedTitle = mergedMetadata['title'] as String? ?? title;
    final resolvedSeries = mergedMetadata['series'] as String?;
    final resolvedSequence = (mergedMetadata['series_sequence'] as num?)
        ?.toDouble();
    if (preferred?.isNotEmpty ?? false) {
      if (existing.isNotEmpty && existing.first['id'] != preferredId) {
        _mergeWorkIntoPreferred(existing.first['id'] as String, preferredId!);
      }
      _database.execute(
        '''
        UPDATE works SET kind = ?, source_path = ?, parent_id = ?, title = ?,
          sort_title = ?, series_name = ?, series_sequence = ?, metadata_json = ?,
          status = 'available'
        WHERE id = ?
        ''',
        [
          kind,
          sourcePath,
          parentId,
          resolvedTitle,
          resolvedTitle.toLowerCase(),
          resolvedSeries,
          resolvedSequence,
          jsonEncode(mergedMetadata),
          preferredId,
        ],
      );
      return preferredId!;
    }
    final id = existing.isEmpty
        ? preferredId ?? FundusId.generate()
        : existing.first['id'] as String;
    _database.execute(
      '''
      INSERT INTO works (
        id, source_id, kind, source_path, parent_id, title, sort_title,
        series_name, series_sequence, metadata_json, added_at, status
      ) VALUES (?, '$localSourceId', ?, ?, ?, ?, ?, ?, ?, ?, ?, 'available')
      ON CONFLICT(source_id, source_path) DO UPDATE SET
        kind = excluded.kind,
        parent_id = excluded.parent_id,
        title = excluded.title,
        sort_title = excluded.sort_title,
        series_name = excluded.series_name,
        series_sequence = excluded.series_sequence,
        metadata_json = excluded.metadata_json,
        status = 'available',
        availability = 'available'
      ''',
      [
        id,
        kind,
        sourcePath,
        parentId,
        resolvedTitle,
        resolvedTitle.toLowerCase(),
        resolvedSeries,
        resolvedSequence,
        jsonEncode(mergedMetadata),
        DateTime.now().millisecondsSinceEpoch,
      ],
    );
    return id;
  }

  void _mergeWorkIntoPreferred(String obsoleteId, String preferredId) {
    if (obsoleteId == preferredId) return;
    // Keep the most recent position for each person when two IDs collapse.
    _database.execute(
      '''
      DELETE FROM progress AS old WHERE work_id=? AND EXISTS (
        SELECT 1 FROM progress AS incoming WHERE incoming.work_id=?
        AND incoming.user_id=old.user_id AND incoming.updated_at>old.updated_at)
      ''',
      [preferredId, obsoleteId],
    );
    _database.execute(
      'UPDATE OR IGNORE progress SET work_id=? WHERE work_id=?',
      [preferredId, obsoleteId],
    );

    _copyWorkLinks('work_tags', ['work_id', 'tag_id'], obsoleteId, preferredId);
    _copyWorkLinks(
      'work_files',
      ['work_id', 'file_id', 'position', 'role', 'target_profile'],
      obsoleteId,
      preferredId,
    );
    _copyWorkLinks(
      'work_people',
      ['work_id', 'person_id', 'role', 'position'],
      obsoleteId,
      preferredId,
    );
    _copyWorkLinks(
      'collection_works',
      ['collection_id', 'work_id', 'position'],
      obsoleteId,
      preferredId,
    );
    _copyWorkLinks(
      'work_properties',
      ['work_id', 'definition_id', 'value_json', 'source', 'updated_at'],
      obsoleteId,
      preferredId,
    );
    for (final table in const [
      'notes',
      'bookmarks',
      'play_events',
      'playlist_items',
      'playback_session_items',
    ]) {
      _database.execute('UPDATE $table SET work_id = ? WHERE work_id = ?', [
        preferredId,
        obsoleteId,
      ]);
    }
    _database.execute('UPDATE works SET parent_id = ? WHERE parent_id = ?', [
      preferredId,
      obsoleteId,
    ]);
    _database.execute(
      "DELETE FROM search_index WHERE entity_type = 'work' AND entity_id = ?",
      [obsoleteId],
    );
    _database.execute('DELETE FROM works WHERE id = ?', [obsoleteId]);
  }

  void _copyWorkLinks(
    String table,
    List<String> columns,
    String obsoleteId,
    String preferredId,
  ) {
    final selectColumns = columns
        .map((column) => column == 'work_id' ? '?' : column)
        .join(', ');
    _database.execute(
      'INSERT OR IGNORE INTO $table (${columns.join(', ')}) '
      'SELECT $selectColumns FROM $table WHERE work_id = ?',
      [preferredId, obsoleteId],
    );
    _database.execute('DELETE FROM $table WHERE work_id = ?', [obsoleteId]);
  }

  // --- Sources -------------------------------------------------------------

  List<LibrarySource> listSources() => _database
      .select(
        'SELECT * FROM sources ORDER BY kind, display_name COLLATE NOCASE',
      )
      .map(_sourceFromRow)
      .toList(growable: false);

  LibrarySource? loadSource(String id) {
    final rows = _database.select('SELECT * FROM sources WHERE id = ?', [id]);
    return rows.isEmpty ? null : _sourceFromRow(rows.first);
  }

  void upsertSource(LibrarySource source) {
    _database.execute(
      '''
      INSERT INTO sources (
        id, kind, display_name, library_id, vault_path, base_url, cert_pin,
        sync_cursor, status, last_seen_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET
        kind = excluded.kind,
        display_name = excluded.display_name,
        library_id = excluded.library_id,
        vault_path = excluded.vault_path,
        base_url = excluded.base_url,
        cert_pin = excluded.cert_pin,
        sync_cursor = excluded.sync_cursor,
        status = excluded.status,
        last_seen_at = excluded.last_seen_at
      ''',
      [
        source.id,
        source.kind.name,
        source.displayName,
        source.libraryId,
        source.vaultPath,
        source.baseUrl,
        source.certificatePin,
        source.syncCursor,
        source.status.name,
        source.lastSeenAt?.millisecondsSinceEpoch,
      ],
    );
  }

  /// Writes a peer's catalogue into this vault's own tables.
  ///
  /// The point of mirroring rather than keeping a second, remote-shaped model
  /// is that everything above the database stops caring where a work came
  /// from: one list, one work screen, one progress table. Origin becomes a
  /// column — `availability` — instead of a branch through the app.
  ///
  /// The ids are the peer's. They were minted in the vault's sidecars, so
  /// both sides already agree what `w-3f9…` is, and reading positions line up
  /// without a translation table.
  RemoteMirrorReport mirrorRemoteCatalogue({
    required String sourceId,
    required List<RemoteWorkRecord> works,
    Set<String>? keepIds,
  }) {
    if (sourceId == localSourceId) {
      throw ArgumentError.value(
        sourceId,
        'sourceId',
        'Der lokale Bestand wird gescannt, nicht gespiegelt.',
      );
    }
    if (sourceId.trim().isEmpty) {
      throw ArgumentError.value(sourceId, 'sourceId', 'Darf nicht leer sein.');
    }
    for (final work in works) {
      if (work.id.trim().isEmpty) {
        throw ArgumentError.value(work.id, 'work.id', 'Darf nicht leer sein.');
      }
      for (final file in work.files.expand(
        (file) => [file, ...file.subtitles],
      )) {
        if (file.id.trim().isEmpty) {
          throw ArgumentError.value(
            file.id,
            'file.id',
            'Darf nicht leer sein.',
          );
        }
      }
    }
    // Do this before BEGIN so a collision cannot leave a partially mirrored
    // catalogue behind. An existing row from the same source is the normal
    // update path; every other source needs the future stable-identity
    // migration and must not be overwritten by an upsert today.
    final seen = <String>{};
    for (final work in works) {
      if (!seen.add(work.id)) continue;
      final rows = _database.select(
        'SELECT source_id FROM works WHERE id = ?',
        [work.id],
      );
      if (rows.isNotEmpty) {
        final existingSourceId = rows.first['source_id'] as String;
        if (existingSourceId != sourceId) {
          throw RemoteWorkIdCollision(
            workId: work.id,
            existingSourceId: existingSourceId,
            incomingSourceId: sourceId,
          );
        }
      }
      for (final file in work.files.expand(
        (file) => [file, ...file.subtitles],
      )) {
        final fileRows = _database.select(
          'SELECT source_id FROM files WHERE id = ?',
          [file.id],
        );
        if (fileRows.isEmpty) continue;
        final existingFileSourceId = fileRows.first['source_id'] as String;
        if (existingFileSourceId != sourceId) {
          throw RemoteFileIdCollision(
            fileId: file.id,
            existingSourceId: existingFileSourceId,
            incomingSourceId: sourceId,
          );
        }
      }
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    var written = 0;
    _database.execute('BEGIN');
    try {
      for (final work in works) {
        _writeRemoteWork(sourceId, work, now);
        written++;
      }
      // Normally what arrived is the whole catalogue, so anything else is
      // gone. A delta says otherwise: it carries only what changed, and
      // names separately what still exists.
      final keep = keepIds ?? {for (final work in works) work.id};
      final existing = _database
          .select('SELECT id FROM works WHERE source_id = ?', [sourceId])
          .map((row) => row['id'] as String)
          .toList();
      final gone = existing.where((id) => !keep.contains(id)).toList();
      for (final id in gone) {
        // Marked missing, not deleted. `progress` and the annotation tables
        // cascade from `works`, so removing the row would take the reading
        // position with it — and a work is missing from a mirror for all
        // sorts of reasons that are none of the reader's doing: a renamed
        // folder, a scan halfway through, a drive not plugged in yet. It
        // drops out of the listing either way, and comes back with its place
        // in it intact.
        _database.execute("UPDATE works SET status = 'missing' WHERE id = ?", [
          id,
        ]);
        _database.execute(
          "DELETE FROM search_index WHERE entity_type = 'work' AND entity_id = ?",
          [id],
        );
      }
      _database.execute('COMMIT');
      return RemoteMirrorReport(written: written, removed: gone.length);
    } on Object {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  void _writeRemoteWork(String sourceId, RemoteWorkRecord work, int now) {
    final metadata = <String, Object?>{
      ...work.metadata,
      // An opaque remote change token is not a media content checksum.
      '_remote_file_revisions': {
        for (final file in work.files) ...{
          file.id: file.contentRevision,
          for (final subtitle in file.subtitles)
            subtitle.id: subtitle.contentRevision,
        },
      },
      'remote_has_cover': work.hasCover,
      'title': work.title,
      if (work.author != null) 'author': work.author,
      if (work.subtitle != null) 'subtitle': work.subtitle,
      if (work.series != null) 'series': work.series,
      if (work.seriesSequence != null) 'series_sequence': work.seriesSequence,
    };
    _database.execute(
      '''
      INSERT INTO works (
        id, source_id, kind, source_path, title, sort_title, series_name,
        series_sequence, metadata_json, availability, added_at, status
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'remote', ?, 'available')
      ON CONFLICT(id) DO UPDATE SET
        source_id = excluded.source_id,
        kind = excluded.kind,
        title = excluded.title,
        sort_title = excluded.sort_title,
        series_name = excluded.series_name,
        series_sequence = excluded.series_sequence,
        metadata_json = excluded.metadata_json,
        availability = 'remote',
        status = 'available'
      ''',
      [
        work.id,
        sourceId,
        work.kind,
        'peer/${work.id}',
        work.title,
        work.title.toLowerCase(),
        work.series,
        work.seriesSequence,
        jsonEncode(metadata),
        now,
      ],
    );

    _database.execute('DELETE FROM work_files WHERE work_id = ?', [work.id]);
    void writeFile(RemoteFileRecord file) => _database.execute(
      '''
      INSERT INTO files (
        id, source_id, path, filename, extension, size, mime_type,
        duration_ms, availability, file_modified_at, indexed_at, status
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'remote', ?, ?, 'available')
      ON CONFLICT(id) DO UPDATE SET
        source_id = excluded.source_id,
        path = excluded.path,
        filename = excluded.filename,
        extension = excluded.extension,
        size = excluded.size,
        mime_type = excluded.mime_type,
        duration_ms = excluded.duration_ms,
        availability = 'remote',
        indexed_at = excluded.indexed_at,
        status = 'available'
      ''',
      [
        file.id,
        sourceId,
        // The extension belongs in the path: a reader decides by it
        // whether a file is a comic, and `peer/3f9a` looks like nothing.
        'peer/${file.id}${file.extension}',
        file.filename,
        file.extension,
        file.sizeBytes,
        file.mimeType,
        file.durationMs,
        0,
        now,
      ],
    );
    var subtitlePosition = 0;
    for (final file in work.files) {
      writeFile(file);
      _database.execute(
        'INSERT INTO work_files (work_id, file_id, position, role) '
        "VALUES (?, ?, ?, 'content')",
        [work.id, file.id, file.position],
      );
      for (final subtitle in file.subtitles) {
        writeFile(subtitle);
        _database.execute(
          'INSERT OR IGNORE INTO work_files (work_id, file_id, position, role) '
          "VALUES (?, ?, ?, 'subtitle')",
          [work.id, subtitle.id, subtitlePosition++],
        );
      }
    }

    _database.execute(
      "DELETE FROM search_index WHERE entity_type = 'work' AND entity_id = ?",
      [work.id],
    );
    _database.execute(
      'INSERT INTO search_index (entity_type, entity_id, title, body, tags) '
      'VALUES (?, ?, ?, ?, ?)',
      [
        'work',
        work.id,
        work.title,
        '${work.author ?? ''} ${work.series ?? ''}',
        work.tags.join(' '),
      ],
    );
  }

  /// Records that a remote file now also exists on this device.
  ///
  /// The copy is what the player and the readers open from then on: a file
  /// with an offline copy stops being a network question. Both facts are
  /// kept — where the bytes are here, and which source they belong to —
  /// because a download that is deleted has to fall back to being remote
  /// rather than disappear.
  void setOfflineCopy({required String fileId, required String path}) {
    _database.execute(
      "UPDATE files SET availability = 'offline_copy', offline_path = ? "
      'WHERE id = ?',
      [path, fileId],
    );
    _refreshWorkAvailability(fileId);
  }

  /// Gives a file back to the network. Called when a copy is deleted or is
  /// found to be gone.
  void clearOfflineCopy(String fileId) {
    _database.execute(
      "UPDATE files SET availability = 'remote', offline_path = NULL "
      'WHERE id = ? AND availability = ?',
      [fileId, 'offline_copy'],
    );
    _refreshWorkAvailability(fileId);
  }

  /// A work counts as secured when every one of its content files is.
  ///
  /// Half a series downloaded is not an offline series: the mark has to mean
  /// "this will play on the train", and one missing episode makes it a lie.
  void _refreshWorkAvailability(String fileId) {
    final works = _database.select(
      'SELECT DISTINCT work_id FROM work_files '
      "WHERE file_id = ? AND role = 'content'",
      [fileId],
    );
    for (final row in works) {
      final workId = row['work_id'] as String;
      final counts = _database.select(
        'SELECT COUNT(*) AS total, '
        "SUM(CASE WHEN f.availability = 'offline_copy' THEN 1 ELSE 0 END) "
        'AS secured '
        'FROM work_files wf JOIN files f ON f.id = wf.file_id '
        "WHERE wf.work_id = ? AND wf.role = 'content'",
        [workId],
      );
      if (counts.isEmpty) continue;
      final total = (counts.first['total'] as num?)?.toInt() ?? 0;
      final secured = (counts.first['secured'] as num?)?.toInt() ?? 0;
      if (total == 0) continue;
      final source = _database.select(
        'SELECT source_id FROM works WHERE id = ?',
        [workId],
      );
      final isLocal =
          source.isNotEmpty && source.first['source_id'] == localSourceId;
      _database.execute('UPDATE works SET availability = ? WHERE id = ?', [
        secured == total
            ? 'offline_copy'
            : isLocal
            ? 'available'
            : 'remote',
        workId,
      ]);
    }
  }

  /// Die Rollen, die diese Bibliothek kennt.
  List<PersonRole> listPersonRoles() {
    if (!tableExists('person_roles')) return const [];
    final rows = _database.select(
      'SELECT id, name, aliases_json, position FROM person_roles '
      'ORDER BY position, name COLLATE NOCASE',
    );
    return [
      for (final row in rows)
        PersonRole(
          id: row['id'] as String,
          name: row['name'] as String,
          aliases: [
            for (final alias
                in (jsonDecode(row['aliases_json'] as String) as List? ??
                    const []))
              '$alias'.toLowerCase(),
          ],
          position: row['position'] as int? ?? 0,
        ),
    ];
  }

  /// Legt eine Rolle an oder ändert sie.
  ///
  /// Der Name ist eindeutig. Wer eine vorhandene Rolle unter dem Namen einer
  /// anderen speichert, führt sie zusammen — das ist gewollt: zwei Rollen, die
  /// dasselbe meinen, sind der Normalfall, wenn zwei Anbieter sie verschieden
  /// nennen.
  PersonRole savePersonRole({
    required String name,
    List<String> aliases = const [],
    int position = 0,
    String? id,
  }) {
    final normalized = name.trim();
    if (normalized.isEmpty) {
      throw ArgumentError('Eine Rolle braucht einen Namen.');
    }
    final cleaned = [
      for (final alias in aliases)
        if (alias.trim().isNotEmpty) alias.trim().toLowerCase(),
    ];
    final byName = _database.select(
      'SELECT id FROM person_roles WHERE name = ? COLLATE NOCASE',
      [normalized],
    );
    final targetId = byName.isNotEmpty
        ? byName.first['id'] as String
        : id ?? FundusId.generate();
    // Ein Umbenennen auf einen vorhandenen Namen ließe zwei Zeilen zurück —
    // die alte muss weg, sonst stünde die Rolle doppelt da.
    if (id != null && id != targetId) {
      _database.execute('DELETE FROM person_roles WHERE id = ?', [id]);
    }
    _database.execute(
      'INSERT INTO person_roles (id, name, aliases_json, position) '
      'VALUES (?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET name = excluded.name, '
      'aliases_json = excluded.aliases_json, position = excluded.position',
      [targetId, normalized, jsonEncode(cleaned), position],
    );
    return PersonRole(
      id: targetId,
      name: normalized,
      aliases: cleaned,
      position: position,
    );
  }

  void deletePersonRole(String id) {
    // Die Besetzung bleibt: was an den Werken steht, ist die Angabe des
    // Anbieters. Ohne passende Rolle erscheint sie wieder unter ihrer eigenen
    // Bezeichnung, statt zu verschwinden.
    _database.execute('DELETE FROM person_roles WHERE id = ?', [id]);
  }

  /// Wer an einem Werk beteiligt ist, in der Reihenfolge, in der es die
  /// Quelle gesagt hat.
  List<({String name, String role, String? imagePath})> peopleOf(
    String workId,
  ) {
    if (!tableExists('people') || !tableExists('work_people')) return const [];
    final hasImage = columnExists('people', 'image_path');
    final rows = _database.select(
      '''
      SELECT p.display_name AS name, wp.role AS role,
             ${hasImage ? 'p.image_path' : 'NULL'} AS image_path
      FROM work_people wp
      JOIN people p ON p.id = wp.person_id
      WHERE wp.work_id = ?
      ORDER BY wp.position
      ''',
      [workId],
    );
    return [
      for (final row in rows)
        (
          name: row['name'] as String,
          role: row['role'] as String,
          imagePath: row['image_path'] as String?,
        ),
    ];
  }

  /// Schreibt die Beteiligten eines Werks neu.
  ///
  /// Personen werden über ihren Namen zusammengeführt: eine Personentabelle
  /// mit eigenen Kennungen bräuchte jemanden, der zuordnet, und ein Name aus
  /// einer Quelle ist sofort etwas wert. Ein Bild, das schon da ist, bleibt —
  /// eine Quelle, die keines liefert, soll keines wegnehmen.
  void replaceWorkPeople(
    String workId,
    List<({String name, String role, String? imagePath})> people,
  ) {
    if (!tableExists('people') || !tableExists('work_people')) return;
    final hasImage = columnExists('people', 'image_path');
    transaction(() {
      _database.execute('DELETE FROM work_people WHERE work_id = ?', [workId]);
      var position = 0;
      for (final person in people) {
        final name = person.name.trim();
        if (name.isEmpty) continue;
        final existing = _database.select(
          'SELECT id FROM people WHERE display_name = ? COLLATE NOCASE',
          [name],
        );
        final personId = existing.isEmpty
            ? FundusId.generate()
            : existing.first['id'] as String;
        if (existing.isEmpty) {
          _database.execute(
            'INSERT INTO people (id, display_name, sort_name) VALUES (?, ?, ?)',
            [personId, name, name.toLowerCase()],
          );
        }
        if (hasImage && person.imagePath != null) {
          _database.execute('UPDATE people SET image_path = ? WHERE id = ?', [
            person.imagePath,
            personId,
          ]);
        }
        final hasSource = columnExists('work_people', 'source');
        _database.execute(
          hasSource
              ? 'INSERT INTO work_people (work_id, person_id, role, position, '
                    'source) VALUES (?, ?, ?, ?, ?) '
                    'ON CONFLICT(work_id, person_id, role) DO UPDATE SET '
                    'position = excluded.position, source = excluded.source'
              : 'INSERT INTO work_people (work_id, person_id, role, position) '
                    'VALUES (?, ?, ?, ?) '
                    'ON CONFLICT(work_id, person_id, role) DO UPDATE SET '
                    'position = excluded.position',
          [workId, personId, person.role, position, if (hasSource) 'provider'],
        );
        position++;
      }
    });
  }

  /// Macht aus den Namen in den Metadaten echte Personen.
  ///
  /// Urheber und Sprecher standen nur als Zeichenketten in `metadata_json`.
  /// Die Werkseite half sich damit, sie ersatzweise anzuzeigen — eine Person
  /// war das aber nicht: kein Bild, keine Rolle, keine eigene Seite.
  ///
  /// Eine Besetzung vom Abgleich bleibt unangetastet. Sie ist genauer, und was
  /// aus einem Dateinamen abgeleitet ist, soll sie nicht überschreiben.
  /// Umgekehrt schon: kommt später eine echte Besetzung, ersetzt sie das hier
  /// Abgeleitete.
  ///
  /// Gibt zurück, für wie viele Werke etwas angelegt wurde.
  int derivePeopleFromMetadata({String? workId}) {
    if (!tableExists('people') || !tableExists('work_people')) return 0;
    if (!columnExists('work_people', 'source')) return 0;
    final works = _database.select(
      workId == null
          ? 'SELECT id, kind, metadata_json FROM works'
          : 'SELECT id, kind, metadata_json FROM works WHERE id = ?',
      workId == null ? const [] : [workId],
    );
    var touched = 0;
    transaction(() {
      for (final row in works) {
        final id = row['id'] as String;
        // Wer eine Besetzung vom Abgleich hat, behält sie.
        final fromProvider = _database.select(
          "SELECT 1 FROM work_people WHERE work_id = ? AND source = 'provider' "
          'LIMIT 1',
          [id],
        );
        if (fromProvider.isNotEmpty) continue;

        final metadata = _decodeMetadata(row['metadata_json']);
        final kind = row['kind'] as String? ?? '';
        final creatorRole = switch (kind) {
          'album' || 'track' || 'music' => 'Künstler',
          'movie' || 'tv' || 'series' || 'anime' => 'Urheber',
          _ => 'Autor',
        };
        final derived = <({String name, String role})>[
          for (final name in _namesFrom(
            metadata['authors'],
            metadata['author'],
          ))
            (name: name, role: creatorRole),
          for (final name in _namesFrom(metadata['narrators'], null))
            (name: name, role: 'Sprecher'),
        ];
        if (derived.isEmpty) continue;

        _database.execute(
          "DELETE FROM work_people WHERE work_id = ? AND source = 'metadata'",
          [id],
        );
        var position = 0;
        for (final person in derived) {
          final personId = _personIdFor(person.name);
          _database.execute(
            'INSERT INTO work_people (work_id, person_id, role, position, '
            'source) VALUES (?, ?, ?, ?, ?) '
            'ON CONFLICT(work_id, person_id, role) DO UPDATE SET '
            'position = excluded.position, source = excluded.source',
            [id, personId, person.role, position, 'metadata'],
          );
          position++;
        }
        touched++;
      }
    });
    return touched;
  }

  Map<String, Object?> _decodeMetadata(Object? value) {
    if (value is! String || value.isEmpty) return const {};
    try {
      final decoded = jsonDecode(value);
      return decoded is Map ? Map<String, Object?>.from(decoded) : const {};
    } on FormatException {
      return const {};
    }
  }

  static Map<String, String> _stringMap(Object? value) {
    if (value is! String || value.isEmpty) return const {};
    try {
      final decoded = jsonDecode(value);
      if (decoded is! Map) return const {};
      return {
        for (final entry in decoded.entries)
          if (entry.key is String && entry.value is String)
            entry.key as String: entry.value as String,
      };
    } on FormatException {
      return const {};
    }
  }

  /// Die Namen aus einer Liste, hilfsweise aus einem einzelnen Feld.
  ///
  /// „Unbekannt" ist kein Mensch — der Import setzt es, wo nichts dasteht, und
  /// eine Personenseite dafür wäre eine Seite über nichts.
  static List<String> _namesFrom(Object? list, Object? single) {
    final found = <String>[];
    void add(Object? value) {
      if (value is! String) return;
      final name = value.trim();
      if (name.isEmpty || name.toLowerCase() == 'unbekannt') return;
      if (!found.contains(name)) found.add(name);
    }

    if (list is List) {
      for (final entry in list) {
        add(entry);
      }
    }
    if (found.isEmpty) add(single);
    return found;
  }

  /// Die Person zu diesem Namen, angelegt falls es sie noch nicht gibt.
  String _personIdFor(String name) {
    final existing = _database.select(
      'SELECT id FROM people WHERE display_name = ? COLLATE NOCASE',
      [name],
    );
    if (existing.isNotEmpty) return existing.first['id'] as String;
    final id = FundusId.generate();
    _database.execute(
      'INSERT INTO people (id, display_name, sort_name) VALUES (?, ?, ?)',
      [id, name, name.toLowerCase()],
    );
    return id;
  }

  /// Das Bild einer Person, wo eines da ist.
  String? personImage(String name) {
    if (!tableExists('people') || !columnExists('people', 'image_path')) {
      return null;
    }
    final rows = _database.select(
      'SELECT image_path FROM people WHERE display_name = ? COLLATE NOCASE',
      [name.trim()],
    );
    return rows.isEmpty ? null : rows.first['image_path'] as String?;
  }

  PersonProfile? personProfile(String name) {
    if (!tableExists('people')) return null;
    final rows = _database.select(
      'SELECT id, display_name, image_path, notes, external_ids_json '
      'FROM people WHERE display_name = ? COLLATE NOCASE',
      [name.trim()],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    return PersonProfile(
      id: row['id'] as String,
      displayName: row['display_name'] as String,
      imagePath: row['image_path'] as String?,
      notes: row['notes'] as String? ?? '',
      externalIds: _stringMap(row['external_ids_json']),
    );
  }

  void savePersonProfile({
    required String currentName,
    required String displayName,
    required String notes,
    required Map<String, String> externalIds,
  }) {
    if (!tableExists('people')) return;
    final current = currentName.trim();
    final next = displayName.trim();
    if (current.isEmpty || next.isEmpty) throw ArgumentError('displayName');
    final rows = _database.select(
      'SELECT id FROM people WHERE display_name = ? COLLATE NOCASE',
      [current],
    );
    if (rows.isEmpty) return;
    final duplicate = _database.select(
      'SELECT id FROM people WHERE display_name = ? COLLATE NOCASE AND id <> ?',
      [next, rows.first['id']],
    );
    if (duplicate.isNotEmpty) {
      throw StateError('Diese Person existiert bereits.');
    }
    _database.execute(
      'UPDATE people SET display_name = ?, sort_name = ?, notes = ?, '
      'external_ids_json = ? WHERE id = ?',
      [
        next,
        next.toLowerCase(),
        notes.trim(),
        jsonEncode(externalIds),
        rows.first['id'],
      ],
    );
  }

  /// Merkt sich das Bild einer Person, auch wenn sie noch an keinem Werk
  /// hängt.
  void setPersonImage(String name, String path) {
    if (!tableExists('people') || !columnExists('people', 'image_path')) return;
    final trimmed = name.trim();
    if (trimmed.isEmpty) return;
    final existing = _database.select(
      'SELECT id FROM people WHERE display_name = ? COLLATE NOCASE',
      [trimmed],
    );
    if (existing.isEmpty) {
      _database.execute(
        '''
        INSERT INTO people (id, display_name, sort_name, image_path)
        VALUES (?, ?, ?, ?)
        ''',
        [FundusId.generate(), trimmed, trimmed.toLowerCase(), path],
      );
      return;
    }
    _database.execute('UPDATE people SET image_path = ? WHERE id = ?', [
      path,
      existing.first['id'] as String,
    ]);
  }

  /// Die Bedingung, die das Cover aus dem Inhalt heraushält.
  ///
  /// Ein Ordner mit einem Band und seinem Bild ist ein Werk mit einer Datei,
  /// nicht mit zweien — das Bild ist, wie das Werk aussieht, nicht was es
  /// ist. Neben dem EPUB stand deshalb ein JPG.
  ///
  /// Drei Ausnahmen. Eine Galerie besteht aus Bildern, dort *ist* das Cover
  /// eine Seite. Ein Rollenspielprodukt besteht wirklich aus seinen Karten
  /// und Handouts, und wo alles dazugehört, gehört auch das Titelbild dazu.
  /// Und ein Werk, das nur aus seinem Bild besteht, behält es: nichts
  /// anzuzeigen wäre schlechter als das Falsche.
  static const _keepsEveryFile =
      "('image', 'photo', 'ttrpg_product', 'document', 'archive')";

  /// One lightweight projection per page. Content search doesn't need
  /// technical metadata, episode parsing, cover lookups or subtitle matching.
  List<({String workId, String fileId, String title, String? path})>
  searchFiles(List<String> ids) {
    if (ids.isEmpty) return [];
    final rows = _database.select('''
      SELECT wf.work_id,f.id,f.filename, f.path,f.source_id,f.offline_path
      FROM work_files wf CROSS JOIN files f ON f.id=wf.file_id
      CROSS JOIN works w ON w.id=wf.work_id
      WHERE wf.work_id IN (${List.filled(ids.length, '?').join(',')})
        AND wf.role='content' AND f.status='available'
        AND substr(f.filename,1,2)<>'._' AND $_notTheCover
      ORDER BY wf.work_id,wf.position,f.filename COLLATE NOCASE
    ''', ids);
    return [
      for (final r in rows)
        (
          workId: r['work_id'] as String,
          fileId: r['id'] as String,
          title: r['filename'] as String,
          path:
              r['offline_path'] as String? ??
              (r['source_id'] == localSourceId ? r['path'] as String : null),
        ),
    ];
  }

  static const _notTheCover =
      """
      (w.kind IN $_keepsEveryFile
       OR f.id <> COALESCE(w.cover_file_id, '')
       OR (SELECT COUNT(*) FROM work_files x
           WHERE x.work_id = wf.work_id AND x.role = 'content') = 1)
      """;

  /// Every content file of a work, with where its bytes are.
  List<
    ({
      String fileId,
      String filename,
      String? offlinePath,
      String availability,
      int sizeBytes,
    })
  >
  contentFiles(String workId) => _database
      .select(
        'SELECT f.id, f.filename, f.offline_path, f.availability, f.size '
        'FROM work_files wf JOIN files f ON f.id = wf.file_id '
        'JOIN works w ON w.id = wf.work_id '
        "WHERE wf.work_id = ? AND wf.role = 'content' "
        'AND $_notTheCover '
        'ORDER BY wf.position',
        [workId],
      )
      .map(
        (row) => (
          fileId: row['id'] as String,
          filename: row['filename'] as String,
          offlinePath: row['offline_path'] as String?,
          availability: row['availability'] as String,
          sizeBytes: (row['size'] as int?) ?? 0,
        ),
      )
      .toList(growable: false);

  /// One bounded inventory query, rather than one network-DB query per work.
  List<({String fileId, String? offlinePath, int sizeBytes})> offlineInventory(
    Set<String> reservedIds,
  ) {
    final rows =
        <String, ({String fileId, String? offlinePath, int sizeBytes})>{};
    void collect(String where, List<Object?> parameters) {
      for (final row in _database.select(
        'SELECT id, offline_path, size FROM files WHERE $where',
        parameters,
      )) {
        final id = row['id'] as String;
        rows[id] = (
          fileId: id,
          offlinePath: row['offline_path'] as String?,
          sizeBytes: row['size'] as int,
        );
      }
    }

    collect('offline_path IS NOT NULL', []);
    final ids = reservedIds.toList();
    for (var offset = 0; offset < ids.length; offset += 400) {
      final chunk = ids.skip(offset).take(400).toList();
      collect('id IN (${List.filled(chunk.length, '?').join(',')})', chunk);
    }
    return rows.values.toList(growable: false);
  }

  /// Removes a mirrored source and its works.
  ///
  /// The local vault is never a candidate: its works are files on this disk,
  /// and „forget the source" would mean forgetting the library itself.
  void dropSource(String sourceId) {
    if (sourceId == localSourceId) {
      throw ArgumentError.value(
        sourceId,
        'sourceId',
        'Der eigene Bestand lässt sich nicht vergessen.',
      );
    }
    final works = _database
        .select('SELECT id FROM works WHERE source_id = ?', [sourceId])
        .map((row) => row['id'] as String)
        .toList();
    _database.execute('BEGIN');
    try {
      for (final id in works) {
        _database.execute(
          "DELETE FROM search_index WHERE entity_type = 'work' AND entity_id = ?",
          [id],
        );
      }
      // The rows hang off the source by foreign key, so this takes the works,
      // their files and everything that referenced them.
      _database.execute('DELETE FROM sources WHERE id = ?', [sourceId]);
      _database.execute('COMMIT');
    } on Object {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  /// Moves every indexed row of one peer source into another peer source.
  ///
  /// This repairs mobile shell vaults that accumulated multiple source ids
  /// for the same remote library after a server rename or reinstall. Work and
  /// file ids stay unchanged, so progress, annotations, playlist membership,
  /// and offline paths keep pointing at the same rows.
  void mergePeerSource({
    required String fromSourceId,
    required String intoSourceId,
  }) {
    if (fromSourceId == intoSourceId) return;
    if (fromSourceId == localSourceId || intoSourceId == localSourceId) {
      throw ArgumentError(
        'Die lokale Quelle darf nicht zusammengeführt werden.',
      );
    }
    final sources = _database.select(
      'SELECT id, kind FROM sources WHERE id IN (?, ?)',
      [fromSourceId, intoSourceId],
    );
    if (sources.length != 2 ||
        sources.any((row) => row['kind'] as String != 'peer')) {
      throw StateError(
        'Es können nur zwei vorhandene Peer-Quellen zusammengeführt werden.',
      );
    }
    final workPathConflict = _database.select(
      'SELECT 1 FROM works old JOIN works kept '
      'ON kept.source_id = ? AND kept.source_path = old.source_path '
      'AND kept.id != old.id WHERE old.source_id = ? LIMIT 1',
      [intoSourceId, fromSourceId],
    );
    final filePathConflict = _database.select(
      'SELECT 1 FROM files old JOIN files kept '
      'ON kept.source_id = ? AND kept.path = old.path '
      'AND kept.id != old.id WHERE old.source_id = ? LIMIT 1',
      [intoSourceId, fromSourceId],
    );
    if (workPathConflict.isNotEmpty || filePathConflict.isNotEmpty) {
      throw StateError(
        'Die alten Peer-Quellen enthalten unterschiedliche IDs für denselben Pfad.',
      );
    }
    _database.execute('BEGIN');
    try {
      _database.execute('UPDATE works SET source_id = ? WHERE source_id = ?', [
        intoSourceId,
        fromSourceId,
      ]);
      _database.execute('UPDATE files SET source_id = ? WHERE source_id = ?', [
        intoSourceId,
        fromSourceId,
      ]);
      _database.execute('DELETE FROM sources WHERE id = ?', [fromSourceId]);
      _database.execute('COMMIT');
    } on Object {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  /// Marks a source as answering or not.
  ///
  /// An unreachable source never overwrites what is already known about its
  /// works — the last known value stays and only the origin changes, which is
  /// why this touches `availability` and not the rows' payload.
  void setSourceReachable(String id, {required bool reachable}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    _database.execute(
      'UPDATE sources SET status = ?, last_seen_at = ? WHERE id = ?',
      [reachable ? 'available' : 'unreachable', reachable ? now : null, id],
    );
    if (id == localSourceId) return;
    _database.execute(
      "UPDATE works SET availability = ? WHERE source_id = ? "
      "AND availability != 'offline_copy'",
      [reachable ? 'remote' : 'unreachable', id],
    );
    _database.execute(
      "UPDATE files SET availability = ? WHERE source_id = ? "
      "AND availability != 'offline_copy'",
      [reachable ? 'remote' : 'unreachable', id],
    );
  }

  static LibrarySource _sourceFromRow(Map<String, Object?> row) {
    final lastSeen = row['last_seen_at'];
    return LibrarySource(
      id: row['id']! as String,
      kind: LibrarySourceKind.parse(row['kind']! as String),
      displayName: row['display_name']! as String,
      libraryId: row['library_id'] as String? ?? '',
      vaultPath: row['vault_path'] as String?,
      baseUrl: row['base_url'] as String?,
      certificatePin: row['cert_pin'] as String?,
      syncCursor: row['sync_cursor'] as int? ?? 0,
      status: LibrarySourceStatus.parse(row['status'] as String? ?? 'unknown'),
      lastSeenAt: lastSeen is int
          ? DateTime.fromMillisecondsSinceEpoch(lastSeen)
          : null,
    );
  }

  /// Ob diese Datenbank noch antwortet.
  ///
  /// Eine geschlossene oder weggebrochene Datenbank meldet sich erst bei der
  /// nächsten Abfrage — und dann als Ausnahme mitten in einer Anfrage. Eine
  /// billige Frage vorweg macht aus dem Programmfehler einen Zustand, den man
  /// benennen und beheben kann.
  bool get isUsable {
    try {
      _database.select('SELECT name FROM sqlite_master LIMIT 1');
      return true;
    } on Object {
      return false;
    }
  }

  void close() => _database.close();

  /// Every podcast subscription of this vault.
  List<PodcastSubscription> podcastSubscriptions() {
    if (!tableExists('podcast_subscriptions')) return const [];
    return [
      for (final row in _database.select(
        'SELECT s.*, w.title FROM podcast_subscriptions s '
        'JOIN works w ON w.id = s.work_id ORDER BY w.sort_title',
      ))
        PodcastSubscription(
          workId: row['work_id'] as String,
          title: row['title'] as String? ?? '',
          feedUrl: row['feed_url'] as String,
          subscribedAt: DateTime.fromMillisecondsSinceEpoch(
            row['subscribed_at'] as int,
            isUtc: true,
          ),
          keepLatest: row['keep_latest'] as int? ?? 0,
          lastCheckedAt: row['last_checked_at'] == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(
                  row['last_checked_at'] as int,
                  isUtc: true,
                ),
          lastError: row['last_error'] as String?,
          seen: _decodeSeen(row['seen_json']),
        ),
    ];
  }

  static Set<String> _decodeSeen(Object? value) {
    if (value is! String) return const {};
    try {
      final decoded = jsonDecode(value);
      return decoded is List ? decoded.whereType<String>().toSet() : const {};
    } on FormatException {
      return const {};
    }
  }

  void subscribePodcast({
    required String workId,
    required String feedUrl,
    required DateTime subscribedAt,
  }) {
    _database.execute(
      'INSERT INTO podcast_subscriptions (work_id, feed_url, subscribed_at) '
      'VALUES (?, ?, ?) ON CONFLICT(work_id) DO UPDATE SET '
      'feed_url = excluded.feed_url',
      [workId, feedUrl, subscribedAt.millisecondsSinceEpoch],
    );
  }

  void unsubscribePodcast(String workId) => _database.execute(
    'DELETE FROM podcast_subscriptions WHERE work_id = ?',
    [workId],
  );

  /// What one check found: when, what failed, which episodes are now known.
  void recordPodcastCheck({
    required String workId,
    required DateTime checkedAt,
    String? error,
    Set<String> seen = const {},
  }) {
    // The newest few hundred are plenty to recognise a feed's episodes.
    final kept = seen.length > 500 ? seen.skip(seen.length - 500) : seen;
    _database.execute(
      'UPDATE podcast_subscriptions SET last_checked_at = ?, last_error = ?, '
      'seen_json = ? WHERE work_id = ?',
      [
        checkedAt.millisecondsSinceEpoch,
        error,
        jsonEncode(kept.toList()),
        workId,
      ],
    );
  }

  int get catalogueRevision => tableExists('catalogue_revision')
      ? _database
                .select('SELECT revision FROM catalogue_revision WHERE id = 1')
                .first['revision']
            as int
      : 0;
}
