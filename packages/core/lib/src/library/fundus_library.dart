import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../database/fundus_database.dart';
import '../import/abs_importer.dart';
import '../import/abs_metadata.dart';
import '../import/document_importer.dart';
import '../import/embedded_cover.dart';
import '../import/media_areas.dart';
import '../import/mediavault_metadata.dart';
import '../import/plex_library.dart';
import '../import/sidecar_metadata.dart';
import '../model/podcast_subscription.dart';
import '../model/usage_summary.dart';
import '../model/device_profile.dart';
import '../model/fundus_id.dart';
import '../model/content_updates.dart';
import '../model/library_configuration.dart';
import '../model/library_manifest.dart';
import '../model/library_playlist.dart';
import '../model/library_saved_view.dart';
import '../model/library_source.dart';
import '../model/media_position.dart';
import '../model/metadata_import_conflict.dart';
import '../model/metadata_history.dart';
import '../model/metadata_history_policy.dart';
import '../model/metadata_image.dart';
import '../model/person_role.dart';
import '../model/person_profile.dart';
import '../model/work_property.dart';
import '../model/playback_session.dart';
import '../playback/library_playback.dart';
import '../playback/subtitles.dart';
import 'remote_catalogue.dart';
import 'metadata_image_store.dart';
import '../publication/epub_package.dart';
import '../publication/publication_manifest.dart';
import '../publication/publication_engine.dart';
import '../scan/background_scan.dart';
import '../scan/library_scanner.dart';
import '../search/library_work_query.dart';
import 'work_annotations.dart';

import '../publication/text_source.dart';
import '../video/video_duration.dart';

part 'vault_backup.dart';
part 'library_inspection.dart';
part 'content_index.dart';

enum LibraryIndexPhase { scanning, importing, completed, cancelled }

final class LibraryIndexEvent {
  const LibraryIndexEvent({
    required this.phase,
    required this.fileCount,
    this.workCount = 0,
    this.changedWorkCount = 0,
    this.changedFileCount = 0,
    this.currentPath,
    this.rootCounts = const {},
    this.extensionCounts = const {},
    this.unreadableFolders = const [],
    this.metadataConflicts = const [],
  });

  final LibraryIndexPhase phase;
  final int fileCount;
  final int workCount;

  /// How many works this pass actually rewrote. In a full pass that is all of
  /// them; in a check it is the ones something happened to.
  final int changedWorkCount;

  /// New, altered and vanished files — what the check found to do.
  final int changedFileCount;

  final String? currentPath;
  final Map<String, int> rootCounts;
  final Map<String, int> extensionCounts;

  /// Folders the walk could not open. Nothing below them was judged.
  final List<String> unreadableFolders;
  final List<MetadataImportConflict> metadataConflicts;
}

final class _PortableWorkIdentity {
  const _PortableWorkIdentity({
    this.workId,
    required this.writable,
    this.identity,
  });

  final String? workId;
  final bool writable;
  final AbsBookIdentity? identity;
}

final class FundusLibrary {
  FundusLibrary._({
    required this.root,
    required this.manifest,
    required LibraryConfiguration configuration,
    required this.openMode,
    required FundusDatabase database,
  }) : _configuration = configuration,
       _database = database;

  String get profileId => _database.profileId;
  String get profileKey => '${manifest.libraryId}:$profileId';
  bool get isPrimaryProfile => profileId == 'default';

  File get _profilesFile => File(p.join(root.path, '_fundus', 'profiles.json'));
  Future<Map<String, String>> profiles() async {
    final names = {'default': 'Standard'};
    if (await _profilesFile.exists()) {
      final raw = jsonDecode(await _profilesFile.readAsString()) as Map;
      for (final entry in raw.entries) {
        if (entry.key is String &&
            FundusId.isSafe(entry.key as String) &&
            entry.value is String) {
          names[entry.key as String] = entry.value as String;
        }
      }
    }
    return names;
  }

  Future<String> saveProfile(String name, {String? id}) async {
    _ensureWritable();
    final names = await profiles();
    final key = id ?? FundusId.generate();
    final label = name.trim();
    if (label.isEmpty ||
        label.length > 48 ||
        (id != null && !names.containsKey(id)) ||
        names.entries.any(
          (e) => e.key != key && e.value.toLowerCase() == label.toLowerCase(),
        )) {
      throw const FormatException(
        'Bitte einen eindeutigen Namen mit 1 bis 48 Zeichen wählen.',
      );
    }
    names[key] = label;
    await _writeSidecar(_profilesFile, jsonEncode(names));
    return key;
  }

  /// Sidecar writes run one after another.
  ///
  /// Two settings saved at the same moment used to share one `.part` file:
  /// the first rename moved it away and the second failed with a missing
  /// file, which on a slow machine cost the setting that was just made.
  Future<void> _sidecarWrites = Future.value();
  // Own the I/O scheduler for the lifetime of the handle. A gesture/test
  // zone may disappear before a queued checkpoint runs; the queue must not
  // depend on that UI zone to advance during shutdown.
  final Zone _ioZone = Zone.current;
  int _sidecarCounter = 0;
  Object? lastSidecarError;
  final Set<String> _deletedPropertyDefinitions = {};
  bool _closed = false;
  ContentUpdates _contentUpdates = ContentUpdates();
  Future<void> _contentUpdateOperations = Future.value();
  Future<void> _publicationReadQueue = Future.value();
  final Map<String, Future<PublicationManifest?>> _publicationReads = {};
  final Map<String, Future<void>> _checkpointWrites = {};
  Future<void> _metadataHistoryOperations = Future.value();
  Future<void> _metadataImageOperations = Future.value();
  bool _metadataImageCollectionPending = false;
  Object? contentUpdatesError;
  Object? metadataHistoryError;

  Future<void> _initializeMetadataHistory() async {
    try {
      final portable = await _readMetadataHistory();
      if (isReadOnly) return;
      _database.initializeMetadataHistory(portable);
      await _exportMetadataHistoryNow();
    } on Object catch (error) {
      metadataHistoryError = error;
      lastSidecarError = error;
    }
  }

  /// Read from the index only. Filtering must be based on current visibility,
  /// not on titles or protection flags retained in an old history record.
  MetadataHistory indexedMetadataHistory({
    required Set<String> visibleWorkIds,
    Set<String> protectedPropertyIds = const {},
    Set<String>? visiblePropertyIds,
    Set<String>? visibleTagNames,
    bool includeProtected = false,
  }) => MetadataHistory(
    policy: _database.metadataHistoryPolicy,
    batches: [
      for (final batch in _database.metadataHistorySnapshot().history.batches)
        MetadataChangeBatch(
          id: batch.id,
          source: batch.source,
          at: batch.at,
          reversesBatchId: batch.reversesBatchId,
          changes: batch.changes.where(
            (change) =>
                visibleWorkIds.contains(change.workId) &&
                (includeProtected || !change.protected) &&
                (change.field != 'tags' ||
                    visibleTagNames == null ||
                    [change.before.value, change.after.value]
                        .whereType<List>()
                        .expand((values) => values)
                        .every(visibleTagNames.contains)) &&
                (!change.field.startsWith('property:') ||
                    visiblePropertyIds == null ||
                    visiblePropertyIds.contains(change.field.substring(9))) &&
                !(change.field.startsWith('property:') &&
                    protectedPropertyIds.contains(change.field.substring(9))),
          ),
        ),
    ].where((batch) => batch.changes.isNotEmpty),
  );

  MetadataUndoPlan previewMetadataUndo(
    String batchId, {
    required Set<String> visibleWorkIds,
    Set<String>? selectedKeys,
    Set<String>? visiblePropertyIds,
    Set<String>? visibleTagNames,
    bool includeProtected = false,
  }) => _database.previewMetadataUndo(
    batchId,
    visibleWorkIds: visibleWorkIds,
    selectedKeys: selectedKeys,
    visiblePropertyIds: visiblePropertyIds,
    visibleTagNames: visibleTagNames,
    includeProtected: includeProtected,
  );

  Future<MetadataUndoPlan> undoMetadataBatch(
    String batchId, {
    required Set<String> visibleWorkIds,
    required Set<String> selectedKeys,
    Map<String, MetadataFieldState>? expectedAfter,
    Set<String>? visiblePropertyIds,
    Set<String>? visibleTagNames,
    bool includeProtected = false,
  }) {
    Future<MetadataUndoPlan> run() async {
      _ensureWritable();
      final preview = _database.previewMetadataUndo(
        batchId,
        visibleWorkIds: visibleWorkIds,
        selectedKeys: selectedKeys,
        visiblePropertyIds: visiblePropertyIds,
        visibleTagNames: visibleTagNames,
        includeProtected: includeProtected,
      );
      if (preview.conflicts.isNotEmpty) {
        throw MetadataUndoConflictException(preview);
      }
      final store = MetadataImageStore(root);
      for (final change in preview.applicable.where(
        (change) => change.field == 'cover' || change.field == 'backdrop',
      )) {
        final previous = MetadataImageVersion.inState(change.before.value);
        if (change.before.present && previous == null) {
          throw const FormatException(
            'Die frühere Bildversion ist nicht verfügbar.',
          );
        }
        if (previous != null) await store.verify(previous);
        final selected = change.field == 'cover'
            ? _database.metadataCoverDescriptor(change.workId).path
            : _database.metadataBackdropPath(change.workId);
        if (change.after.present) {
          final current = MetadataImageVersion.inState(change.after.value);
          if (current == null || selected == null) {
            throw const FormatException(
              'Das aktuelle Bild hat keinen sicheren Versionsbeleg.',
            );
          }
          final bytes = await store.readVaultImage(selected);
          if (bytes.length != current.bytes ||
              sha256.convert(bytes).toString() != current.digest) {
            throw StateError('Das Bild wurde nach der Vorschau verändert.');
          }
        } else if (selected != null) {
          throw StateError('Das Bild wurde nach der Vorschau verändert.');
        }
      }
      final plan = _database.undoMetadataBatch(
        batchId,
        visibleWorkIds: visibleWorkIds,
        selectedKeys: selectedKeys,
        expectedAfter: expectedAfter,
        visiblePropertyIds: visiblePropertyIds,
        visibleTagNames: visibleTagNames,
        includeProtected: includeProtected,
      );
      if (plan.applicable.any(
        (change) => change.field == 'cover' || change.field == 'backdrop',
      )) {
        _metadataImageCollectionPending = true;
      }
      await persistMetadataHistory();
      for (final id in plan.applicable.map((change) => change.workId).toSet()) {
        await _writeMetadataSidecar(id);
        if (plan.applicable.any(
              (change) => change.workId == id && change.field == 'tags',
            ) &&
            _usesPortableSidecars(id)) {
          await _writeAnnotationSidecars(id);
        }
      }
      return plan;
    }

    return selectedKeys.any(
          (key) =>
              key.endsWith('\u0000cover') || key.endsWith('\u0000backdrop'),
        )
        ? _imageOperation(run)
        : run();
  }

  Future<void> _exportMetadataHistoryNow() async {
    if (!_database.metadataHistoryInitialized) return;
    while (true) {
      if (!_database.metadataHistoryNeedsExport) break;
      final snapshot = _database.metadataHistorySnapshot();
      if (!snapshot.dirty) break;
      await _readMetadataHistory(); // Never overwrite an unknown/corrupt format.
      await _writeSidecar(_metadataHistoryFile, snapshot.history.encode());
      _database.markMetadataHistoryExported(snapshot.revision);
    }
    metadataHistoryError = null;
    if (_metadataImageCollectionPending &&
        !_database.metadataHistoryNeedsExport) {
      final retained = _database
          .metadataHistorySnapshot()
          .history
          .referencedImages
          .keys;
      await MetadataImageStore(
        root,
      ).collect({...retained, ..._database.activeMetadataImagePaths()});
      _metadataImageCollectionPending = false;
    }
  }

  Future<void> persistMetadataHistory({bool force = false}) {
    final batch = MetadataEditBatch.current;
    if (!force && batch != null) {
      batch.onComplete(this, () => persistMetadataHistory(force: true));
      return Future.value();
    }
    final operation = _ioZone.run(
      () => _metadataHistoryOperations.then((_) => _exportMetadataHistoryNow()),
    );
    _metadataHistoryOperations = _ioZone.run(
      () => operation.catchError((Object error) {
        metadataHistoryError = error;
        lastSidecarError = error;
      }),
    );
    // Metadata and its ledger are already committed together. A portable-copy
    // error is reported separately, not misrepresented as an unsaved edit.
    return _metadataHistoryOperations;
  }

  File get _metadataHistoryFile =>
      File(p.join(root.path, '_fundus', 'metadata-history.json'));

  /// Private portable history, never automatically exposed by the peer API.
  /// The caller must filter visible works and protected properties in the UI.
  Future<MetadataHistory> loadMetadataHistory() async {
    await _metadataHistoryOperations;
    return _readMetadataHistory();
  }

  Future<MetadataHistory> _readMetadataHistory() async {
    final file = _metadataHistoryFile;
    final parentType = await FileSystemEntity.type(
      file.parent.path,
      followLinks: false,
    );
    if (parentType == FileSystemEntityType.notFound) return MetadataHistory();
    if (parentType != FileSystemEntityType.directory ||
        !p.equals(
          await file.parent.resolveSymbolicLinks(),
          p.join(await root.resolveSymbolicLinks(), '_fundus'),
        )) {
      throw const FormatException(
        'Verlaufsordner ist kein verwalteter Vault-Ordner.',
      );
    }
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return MetadataHistory();
    if (type != FileSystemEntityType.file) {
      throw const FormatException('Metadatenverlauf ist keine reguläre Datei.');
    }
    if (await file.length() > MetadataHistory.maxBytes) {
      throw const FormatException('Metadatenverlauf ist zu groß.');
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in file.openRead()) {
      if (bytes.length + chunk.length > MetadataHistory.maxBytes) {
        throw const FormatException('Metadatenverlauf ist zu groß.');
      }
      bytes.add(chunk);
    }
    return MetadataHistory.decode(utf8.decode(bytes.takeBytes()));
  }

  /// Serialized read/append/atomic replace. A failed or future-format file is
  /// never treated as empty. Appending records is deliberately separate from
  /// applying metadata; mutation integration must supply its actual before/after.
  Future<void> appendMetadataHistory(
    MetadataChangeBatch batch, {
    int? retainBatches,
    int? byteBudget,
  }) {
    if (batch.changes.any(
      (change) => change.field == 'cover' || change.field == 'backdrop',
    )) {
      return Future.error(
        ArgumentError(
          'Bildversionen werden nur mit der tatsächlichen Bildänderung protokolliert.',
        ),
      );
    }
    final operation = _ioZone.run(
      () => _metadataHistoryOperations.then((_) async {
        _ensureWritable();
        if (_closed) throw StateError('Die Bibliothek ist geschlossen.');
        await _exportMetadataHistoryNow();
        final history = await _readMetadataHistory();
        final updated = history.append(
          batch,
          retainBatches: retainBatches,
          byteBudget: byteBudget,
        );
        if (identical(history, updated)) return;
        _database.replaceMetadataHistory(updated);
        await _exportMetadataHistoryNow();
      }),
    );
    _metadataHistoryOperations = _ioZone.run(
      () => operation.catchError((Object error) {
        lastSidecarError = error;
      }),
    );
    return operation;
  }

  MetadataHistoryPolicy get metadataHistoryPolicy =>
      _database.metadataHistoryPolicy;

  ({int droppedBatches, int reclaimableImageBytes})
  previewMetadataHistoryPolicy(MetadataHistoryPolicy policy) =>
      _database.previewMetadataHistoryPolicy(policy);

  /// Only immutable managed versions can be previewed from history.
  Future<Uint8List> readMetadataHistoryImage(MetadataImageVersion version) =>
      MetadataImageStore(root).verify(version);

  Future<void> setMetadataHistoryPolicy(MetadataHistoryPolicy policy) =>
      _imageOperation(() async {
        _ensureWritable();
        _database.setMetadataHistoryPolicy(policy);
        _metadataImageCollectionPending = true;
        await persistMetadataHistory();
      });

  Future<void> _contentUpdateOperation(Future<void> Function() action) {
    final operation = _ioZone.run(
      () => _contentUpdateOperations.then((_) => action()),
    );
    _contentUpdateOperations = _ioZone.run(
      () => operation.catchError((Object error) {
        lastSidecarError = error;
      }),
    );
    return operation;
  }

  List<ContentUpdateEvent> get contentUpdates => _contentUpdates.events;
  Set<String> get contentSubscriptions => _contentUpdates.subscriptions;

  File get _contentUpdatesFile =>
      File(p.join(root.path, '_fundus', 'content-updates.json'));

  Future<void> _loadContentUpdates() async {
    try {
      if (!await _contentUpdatesFile.exists()) return;
      if (await _contentUpdatesFile.length() > 32 * 1024 * 1024) {
        throw const FormatException('Update-Posteingang ist zu groß.');
      }
      _contentUpdates = ContentUpdates.fromJson(
        jsonDecode(await _contentUpdatesFile.readAsString()),
      );
    } on Object catch (error) {
      // Preserve unknown/corrupt data. It must never be silently overwritten.
      contentUpdatesError = error;
    }
  }

  Future<void> _saveContentUpdates() {
    if (contentUpdatesError != null) {
      throw StateError('Update-Posteingang muss zuerst geprüft werden.');
    }
    final contents = jsonEncode(_contentUpdates.toJson());
    if (utf8.encode(contents).length > 32 * 1024 * 1024) {
      throw StateError(
        'Update-Posteingang ist voll. Bitte Hinweise bearbeiten.',
      );
    }
    return _writeSidecar(_contentUpdatesFile, contents);
  }

  Future<void> setContentSubscription(
    String workId,
    bool subscribed,
  ) => _contentUpdateOperation(() async {
    _ensureWritable();
    if (contentUpdatesError != null) return Future.error(contentUpdatesError!);
    if (workSummary(workId) == null) throw StateError('Werk nicht gefunden.');
    if (subscribed) {
      await _ensureWorkPublicationManifests({workId});
      _contentUpdates.subscribe(workId, _database.contentUpdateFiles({workId}));
    } else {
      _contentUpdates.unsubscribe(workId);
    }
    await _saveContentUpdates();
  });

  Future<void> subscribeContentWorks(Set<String> workIds) =>
      _contentUpdateOperation(() async {
        _ensureWritable();
        if (contentUpdatesError != null) {
          return Future.error(contentUpdatesError!);
        }
        await _ensureWorkPublicationManifests(workIds);
        final files = _database.contentUpdateFiles(workIds);
        final grouped = <String, List<ContentUpdateFile>>{};
        for (final file in files) {
          grouped.putIfAbsent(file.workId, () => []).add(file);
        }
        for (final id in workIds) {
          _contentUpdates.subscribe(id, grouped[id] ?? const []);
        }
        await _saveContentUpdates();
      });

  String? resolveContentUpdateFile(ContentUpdateEvent event) => _database
      .contentUpdateFiles({event.file.workId})
      .where((file) => file.key == event.file.key)
      .firstOrNull
      ?.fileId;

  Future<void> setContentUpdateDisposition(
    String id,
    ContentUpdateDisposition disposition,
  ) => _contentUpdateOperation(() async {
    _ensureWritable();
    if (contentUpdatesError != null) return Future.error(contentUpdatesError!);
    _contentUpdates.setDisposition(id, disposition);
    await _saveContentUpdates();
  });

  Future<void> refreshContentUpdates({
    Set<String> deferredWorkIds = const {},
  }) => _contentUpdateOperation(() async {
    if (isReadOnly ||
        contentUpdatesError != null ||
        contentSubscriptions.isEmpty) {
      return;
    }
    await _ensureWorkPublicationManifests(contentSubscriptions);
    final changed = _contentUpdates.reconcile(
      _database.contentUpdateFiles(contentSubscriptions),
      deferredWorkIds: deferredWorkIds,
    );
    // A file-level v1 baseline can acquire its first chapter manifest without
    // an event; persist that silent migration as well.
    if (changed) await _saveContentUpdates();
  });

  PublicationManifest? cachedPublicationManifest(String fileId) {
    final info = _database.publicationFile(fileId);
    final manifest = _database.publicationManifest(fileId);
    return manifest?.fileRevision == info?.revision ? manifest : null;
  }

  void saveRemotePublicationManifest(
    String fileId,
    PublicationManifest manifest,
  ) {
    _ensureWritable();
    final info = _database.publicationFile(fileId);
    if (info == null ||
        info.sourceId == FundusDatabase.localSourceId ||
        info.revision != manifest.fileRevision) {
      throw StateError('Kapitelbestand gehört nicht zum aktuellen Dateistand.');
    }
    _database.savePublicationManifest(fileId, manifest);
  }

  Future<void> _ensureWorkPublicationManifests(Set<String> workIds) async {
    for (final workId in workIds) {
      final work = workSummary(workId);
      if (work == null || work.sourceId != FundusDatabase.localSourceId) {
        continue;
      }
      for (final file in playbackTracks(workId)) {
        if (!file.title.toLowerCase().endsWith('.epub')) continue;
        try {
          await ensurePublicationManifest(file.fileId);
        } on FileSystemException {
          // An unavailable/changed file is not proof of deleted chapters.
        } on EpubPackageException {
          // Invalid books still get honest file-level update notices.
        } on FormatException {
          // Limits or a malformed publication cannot invent chapter counts.
        }
      }
    }
  }

  Future<PublicationManifest?> ensurePublicationManifest(String fileId) {
    final existing = _publicationReads[fileId];
    if (existing != null) return existing;
    final cached = cachedPublicationManifest(fileId);
    if (cached != null) return Future.value(cached);
    if (_publicationReads.length >= 32) {
      return Future.error(StateError('Kapitelprüfung ausgelastet.'));
    }
    final operation = _ioZone.run(
      () => _publicationReadQueue.then((_) async {
        if (_closed) throw StateError('Bibliothek geschlossen.');
        final info = _database.publicationFile(fileId);
        if (info == null ||
            info.sourceId != FundusDatabase.localSourceId ||
            !info.path.toLowerCase().endsWith('.epub')) {
          return null;
        }
        final path = p.normalize(p.join(root.path, info.path));
        if (!p.isWithin(root.path, path)) {
          throw const FormatException('Unsicherer Publikationspfad.');
        }
        final file = File(path);
        final before = await file.stat();
        if (before.size != info.sizeBytes ||
            before.modified.millisecondsSinceEpoch != info.modifiedAt) {
          throw const FileSystemException(
            'Datei wurde geändert; bitte Bibliothek aktualisieren.',
          );
        }
        final manifest = await PublicationManifest.readFile(
          path,
          info.revision,
        );
        final after = await file.stat();
        if (_closed) throw StateError('Bibliothek geschlossen.');
        if (before.size != after.size ||
            before.modified != after.modified ||
            _database.publicationFile(fileId)?.revision != info.revision) {
          throw const FileSystemException(
            'Datei wurde während der Kapitelprüfung geändert.',
          );
        }
        if (!isReadOnly) _database.savePublicationManifest(fileId, manifest);
        return manifest;
      }),
    );
    _publicationReadQueue = _ioZone.run(
      () => operation.then<void>((_) {}, onError: (Object error) {}),
    );
    final guarded = _ioZone.run(
      () => operation.whenComplete(() {
        _publicationReads.remove(fileId);
      }),
    );
    _publicationReads[fileId] = guarded;
    return guarded;
  }

  static const metadataDirectoryName = '.library';
  static const manifestFileName = 'version.json';
  static const databaseFileName = 'index.db';
  static const configurationFileName = 'config.yaml';

  final Directory root;
  final LibraryManifest manifest;
  LibraryConfiguration _configuration;

  /// Which folder names count as which media area. Editable per library.
  LibraryConfiguration get configuration => _configuration;
  final LibraryOpenMode openMode;
  final FundusDatabase _database;

  bool get isReadOnly => openMode != LibraryOpenMode.readWrite;
  bool get isClosed => _closed;
  int get catalogueRevision => _database.catalogueRevision;

  Future<bool> probeHealth({Duration timeout = const Duration(seconds: 3)}) =>
      FundusDatabase.probeFile(_databaseFile(root), timeout: timeout);
  bool hasSourceWorks(String id) => _database.hasSourceWorks(id);

  Future<RemoteMirrorReport> applyCatalogue({
    required String sourceId,
    required List<RemoteWorkRecord> works,
    Set<String>? keepIds,
  }) async {
    _ensureWritable();
    final path = _databaseFile(root).path;
    final result = await Isolate.run(() {
      final db = FundusDatabase.openFile(File(path));
      try {
        return db.mirrorRemoteCatalogue(
          sourceId: sourceId,
          works: works,
          keepIds: keepIds,
        );
      } finally {
        db.close();
      }
    });
    if (_closed) throw StateError('Bibliothek gewechselt.');
    for (final work in works) {
      if (work.properties.isNotEmpty) {
        importWorkProperties(work.id, work.properties);
      }
    }
    return result;
  }

  List<String> missingRemoteCovers(String sourceId) =>
      _database.missingRemoteCovers(sourceId);
  bool remoteCoverStateUnknown(String sourceId) =>
      _database.remoteCoverStateUnknown(sourceId);

  static Future<FundusLibrary> create(
    Directory root, {
    String createdBy = 'Fundus',
  }) async {
    await root.create(recursive: true);
    final manifestFile = _manifestFile(root);
    if (await manifestFile.exists()) return open(root);
    final manifest = LibraryManifest(
      libraryId: FundusId.generate(),
      formatVersion: LibraryManifest.currentFormatVersion,
      minReaderVersion: LibraryManifest.currentReaderVersion,
      createdBy: createdBy,
    );
    await manifest.write(manifestFile);
    final configuration = LibraryConfiguration();
    await configuration.write(_configurationFile(root));
    final library = FundusLibrary._(
      root: root.absolute,
      manifest: manifest,
      configuration: configuration,
      openMode: LibraryOpenMode.readWrite,
      database: FundusDatabase.openFile(_databaseFile(root)),
    );
    library._registerAsSource();
    await library._initializeMetadataHistory();
    return library;
  }

  static Future<FundusLibrary> open(
    Directory root, {
    String profileId = 'default',
  }) async {
    final manifestFile = _manifestFile(root);
    if (!await manifestFile.exists()) {
      throw FileSystemException(
        'In diesem Ordner wurde keine Fundus-Bibliothek gefunden.',
        root.path,
      );
    }
    final manifest = await LibraryManifest.read(manifestFile);
    final configuration = await LibraryConfiguration.readOrDefault(
      _configurationFile(root),
    );
    final compatibility = manifest.compatibility();
    if (compatibility.mode == LibraryOpenMode.incompatible) {
      throw StateError(compatibility.message);
    }
    final library = FundusLibrary._(
      root: root.absolute,
      manifest: manifest,
      configuration: configuration,
      openMode: compatibility.mode,
      database: FundusDatabase.openFile(
        _databaseFile(root),
        readOnly: compatibility.mode == LibraryOpenMode.readOnly,
        profileId: profileId,
      ),
    );
    if (compatibility.mode == LibraryOpenMode.readWrite) {
      library._registerAsSource();
      await library._importPropertyDefinitions();
    }
    await library._loadContentUpdates();
    await library._initializeMetadataHistory();
    return library;
  }

  /// Records the opened vault as a source of its own.
  ///
  /// The path is stored because it is how this device finds the vault again;
  /// it is never handed out and never synchronised. The `library_id` from the
  /// manifest is what actually identifies the vault when the drive letter or
  /// mount point changes.
  void _registerAsSource() {
    final existing = _database.loadSource(FundusDatabase.localSourceId);
    _database.upsertSource(
      LibrarySource(
        id: FundusDatabase.localSourceId,
        kind: LibrarySourceKind.vault,
        displayName: existing?.displayName.isNotEmpty ?? false
            ? existing!.displayName
            : p.basename(root.path),
        libraryId: manifest.libraryId,
        vaultPath: root.path,
        syncCursor: existing?.syncCursor ?? 0,
        status: LibrarySourceStatus.available,
        lastSeenAt: DateTime.now(),
      ),
    );
  }

  /// Records another Fundus as a source this vault carries works from.
  ///
  /// A vault is normally its own source and nothing else. A device without
  /// media of its own — a phone — is the case this exists for: the vault is
  /// then an index and a place for reading state, and the works in it live on
  /// the machine named here.
  LibrarySource registerPeerSource({
    required String sourceId,
    required String displayName,
    required String libraryId,
    required String baseUrl,
    String? certificatePin,
  }) {
    _ensureWritable();
    final source = LibrarySource(
      id: sourceId,
      kind: LibrarySourceKind.peer,
      displayName: displayName,
      libraryId: libraryId,
      baseUrl: baseUrl,
      certificatePin: certificatePin,
      status: LibrarySourceStatus.available,
      lastSeenAt: DateTime.now(),
    );
    _database.upsertSource(source);
    return source;
  }

  /// Writes what the peer has into this vault's index.
  /// Writes what the peer has into this vault's index.
  ///
  /// [keepIds] names every work the other side still holds, for the case
  /// where [works] is only what changed. Without it, a delta would look like
  /// a catalogue that had lost almost everything.
  RemoteMirrorReport mirrorRemoteCatalogue({
    required String sourceId,
    required List<RemoteWorkRecord> works,
    Set<String>? keepIds,
    bool reconcileContentUpdates = true,
  }) {
    _ensureWritable();
    final report = _database.mirrorRemoteCatalogue(
      sourceId: sourceId,
      works: works,
      keepIds: keepIds,
    );
    for (final work in works) {
      importWorkProperties(work.id, work.properties);
    }
    if (reconcileContentUpdates) {
      unawaited(
        refreshContentUpdates().catchError((Object error) {
          lastSidecarError = error;
        }),
      );
    }
    return report;
  }

  /// Consolidates two historical identities of the same remote library.
  void mergePeerSource({
    required String fromSourceId,
    required String intoSourceId,
  }) {
    _ensureWritable();
    _database.mergePeerSource(
      fromSourceId: fromSourceId,
      intoSourceId: intoSourceId,
    );
  }

  /// Records a downloaded copy of a remote file.
  void setOfflineCopy({required String fileId, required String path}) {
    _ensureWritable();
    _database.setOfflineCopy(fileId: fileId, path: path);
  }

  /// Gives a file back to the network — the copy is gone or unwanted.
  void clearOfflineCopy(String fileId) {
    _ensureWritable();
    _database.clearOfflineCopy(fileId);
  }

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
  contentFiles(String workId) => _database.contentFiles(workId);

  List<({String fileId, String? offlinePath, int sizeBytes})> offlineInventory(
    Set<String> reservedIds,
  ) => _database.offlineInventory(reservedIds);

  /// What a mirror last saw of a source, as work id → state marker.
  ///
  /// Kept beside the index it belongs to rather than with the app: it
  /// describes the *vault's* copy of a peer catalogue, so it is only true for
  /// this folder, and a folder moved to another device brings it along.
  Future<Map<String, String>> loadMirrorState(String sourceId) async {
    final file = _mirrorStateFile(sourceId);
    if (!await file.exists()) return const {};
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return const {};
      return {
        for (final entry in decoded.entries)
          if (entry.value is String) '${entry.key}': entry.value as String,
      };
    } on FormatException {
      // A damaged marker file costs one full catalogue fetch, nothing more.
      return const {};
    } on FileSystemException {
      return const {};
    }
  }

  Future<List<MetadataImportConflict>> loadPendingMetadataConflicts() async {
    final file = File(p.join(root.path, '_fundus', 'metadata-conflicts.json'));
    try {
      if (!await file.exists()) return const [];
      final value = jsonDecode(await file.readAsString());
      if (value is! Map || value['conflicts'] is! List) return const [];
      return [
        for (final raw in value['conflicts'] as List)
          ?MetadataImportConflict.fromJson(raw),
      ];
    } on Object catch (error) {
      lastSidecarError = error;
      return const [];
    }
  }

  Future<void> savePendingMetadataConflicts(
    List<MetadataImportConflict> conflicts,
  ) async {
    if (isReadOnly) return;
    await _writeSidecar(
      File(p.join(root.path, '_fundus', 'metadata-conflicts.json')),
      jsonEncode({
        'format_version': 1,
        'conflicts': conflicts.map((c) => c.toJson()).toList(),
      }),
    );
  }

  Future<void> saveMirrorState(
    String sourceId,
    Map<String, String> state,
  ) async {
    _ensureWritable();
    await _writeSidecar(_mirrorStateFile(sourceId), jsonEncode(state));
  }

  File _mirrorStateFile(String sourceId) {
    final safe = sourceId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    return File(
      p.join(root.path, metadataDirectoryName, 'mirrors', '$safe.json'),
    );
  }

  /// The last common state per work, for a peer, and the journal beside it.
  ///
  /// In the vault rather than with the app: it describes agreements this
  /// *library* reached with another one, so a folder carried to another
  /// device brings them along and does not start over.
  Future<Map<String, String>> loadSyncBaseline(String peerId) =>
      _readJsonMap(_syncFile(peerId, 'baseline'));

  Future<void> saveSyncBaseline(String peerId, Map<String, String> marks) {
    _ensureWritable();
    return _writeSidecar(_syncFile(peerId, 'baseline'), jsonEncode(marks));
  }

  /// What the last few syncs decided, newest first.
  Future<List<Map<String, Object?>>> loadSyncJournal(String peerId) async {
    final file = _syncFile(peerId, 'journal');
    if (!await file.exists()) return const [];
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! List) return const [];
      return [
        for (final entry in decoded)
          if (entry is Map) Map<String, Object?>.from(entry.cast()),
      ];
    } on FormatException {
      return const [];
    } on FileSystemException {
      return const [];
    }
  }

  /// Keeps the newest [limit] entries and forgets the rest — a journal that
  /// grows without bound is a file nobody ever reads the end of.
  Future<void> saveSyncJournal(
    String peerId,
    List<Map<String, Object?>> entries, {
    int limit = 200,
  }) {
    _ensureWritable();
    return _writeSidecar(
      _syncFile(peerId, 'journal'),
      jsonEncode(entries.take(limit).toList()),
    );
  }

  Future<Map<String, String>> _readJsonMap(File file) async {
    if (!await file.exists()) return const {};
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return const {};
      return {
        for (final entry in decoded.entries)
          if (entry.value is String) '${entry.key}': entry.value as String,
      };
    } on FormatException {
      return const {};
    } on FileSystemException {
      return const {};
    }
  }

  File _syncFile(String peerId, String what) {
    final safe = peerId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    return File(
      p.join(root.path, metadataDirectoryName, 'sync', '$safe.$what.json'),
    );
  }

  /// Forgets a source and everything this vault only knew through it.
  ///
  /// Only for a mirrored source: the works were never here as files, so
  /// removing them removes an index and nothing else. What the person did —
  /// positions, marks — goes with them, which is the point: they were about
  /// works this device can no longer reach or name.
  void dropSource(String sourceId) {
    _ensureWritable();
    _database.dropSource(sourceId);
  }

  /// Whether a source is answering right now.
  ///
  /// Works of an unreachable source stay in the index and stay visible; only
  /// their origin changes, so a library does not empty itself because the
  /// other machine is asleep.
  void setSourceReachable(String sourceId, {required bool reachable}) {
    _ensureWritable();
    _database.setSourceReachable(sourceId, reachable: reachable);
  }

  /// Renames the vault as this device shows it.
  ///
  /// The folder name is the default and usually right. It is not right for a
  /// vault that only holds another machine's catalogue: there the library is
  /// called what that machine is called, not what its folder happens to be.
  void setVaultDisplayName(String name) {
    _ensureWritable();
    final trimmed = name.trim();
    if (trimmed.isEmpty) return;
    final existing = _database.loadSource(FundusDatabase.localSourceId);
    if (existing == null) return;
    _database.upsertSource(
      LibrarySource(
        id: existing.id,
        kind: existing.kind,
        displayName: trimmed,
        libraryId: existing.libraryId,
        vaultPath: existing.vaultPath,
        syncCursor: existing.syncCursor,
        status: existing.status,
        lastSeenAt: existing.lastSeenAt,
      ),
    );
  }

  List<LibrarySource> listSources() => _database.listSources();

  /// Every folder name the library currently recognises, lower-cased.
  Set<String> get configuredRootNames => {
    for (final roots in configuration.mediaRoots.values)
      for (final root in roots)
        if (root.isNotEmpty) root.split('/').first.toLowerCase(),
  };

  /// Assigns a top-level folder to a media area and stores it with the
  /// library, so the choice travels with the vault rather than with the app.
  Future<void> assignMediaRoot({
    required String folder,
    required String kind,
    bool sensitive = false,
    String? displayName,
  }) async {
    _ensureWritable();
    final name = folder.trim();
    if (name.isEmpty) {
      throw ArgumentError('Der Ordnername darf nicht leer sein.');
    }
    final roots = <String, Iterable<String>>{
      for (final entry in configuration.mediaRoots.entries)
        entry.key: entry.value.where(
          (value) => value.toLowerCase() != name.toLowerCase(),
        ),
    };
    roots[kind] = [...?roots[kind], name];
    final sensitiveRoots = <String, Iterable<String>>{
      for (final entry in configuration.sensitiveRoots.entries)
        entry.key: entry.value.where(
          (value) => value.toLowerCase() != name.toLowerCase(),
        ),
    };
    if (sensitive) {
      sensitiveRoots[kind] = [...?sensitiveRoots[kind], name];
    }
    final labels = {...configuration.mediaRootLabels};
    final label = displayName?.trim();
    if (label != null && label.isNotEmpty && label != name) {
      labels[name] = label;
    } else {
      labels.remove(name);
    }
    await saveConfiguration(
      LibraryConfiguration(
        mediaRoots: roots,
        sensitiveRoots: sensitiveRoots,
        mediaRootLabels: labels,
        excludedPaths: configuration.excludedPaths,
      ),
    );
  }

  /// Changes the label, type or protection policy without touching files.
  Future<void> updateMediaRoot({
    required String folder,
    required String kind,
    required String displayName,
    required bool sensitive,
  }) => assignMediaRoot(
    folder: folder,
    kind: kind,
    displayName: displayName,
    sensitive: sensitive,
  );

  Future<void> saveConfiguration(LibraryConfiguration next) async {
    _ensureWritable();
    await next.write(_configurationFile(root));
    _configuration = next;
  }

  /// Excludes a vault-relative file or folder from indexing. The source stays
  /// on disk; it simply behaves like an unassigned media area.
  Future<void> setExcludedPath(String path, {required bool excluded}) async {
    _ensureWritable();
    final normalized = path.trim().replaceAll('\\', '/');
    if (normalized.isEmpty ||
        normalized.startsWith('/') ||
        normalized == '.' ||
        normalized.split('/').contains('..')) {
      throw ArgumentError('Der Ausschlusspfad muss relativ zum Vault sein.');
    }
    final next = {...configuration.excludedPaths};
    if (excluded) {
      next.add(normalized);
    } else {
      next.remove(normalized);
    }
    await saveConfiguration(
      LibraryConfiguration(
        mediaRoots: configuration.mediaRoots,
        sensitiveRoots: configuration.sensitiveRoots,
        mediaRootLabels: configuration.mediaRootLabels,
        excludedPaths: next,
      ),
    );
  }

  /// A short stamp of the folder assignment the index was last built from.
  ///
  /// Which area a work belongs to is decided from its folder name, so
  /// renaming an area or assigning a new folder changes the answer for files
  /// nobody touched. A check compares file times and would find nothing to
  /// do; the pass has to be a full one instead, and this is how it knows.
  String get _configurationFingerprint {
    final entries = [
      for (final entry in configuration.mediaRoots.entries)
        '${entry.key}=${([...entry.value]..sort()).join(',')}',
    ]..sort();
    final sensitive = [
      for (final entry in configuration.sensitiveRoots.entries)
        '${entry.key}=${([...entry.value]..sort()).join(',')}',
    ]..sort();
    final excluded = [...configuration.excludedPaths]..sort();
    return '${entries.join(';')}|sensitive:${sensitive.join(';')}|excluded:${excluded.join(',')}';
  }

  File get _indexStateFile =>
      File(p.join(root.path, metadataDirectoryName, 'index-state.json'));

  Future<bool> _folderAssignmentChanged() async {
    try {
      final file = _indexStateFile;
      if (!await file.exists()) return true;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return true;
      final stored = decoded['configuration'] ?? decoded['media_roots'];
      return stored != _configurationFingerprint;
    } on Object {
      return true;
    }
  }

  Future<void> _rememberFolderAssignment() async {
    try {
      final file = _indexStateFile;
      await file.parent.create(recursive: true);
      await file.writeAsString(
        jsonEncode({'configuration': _configurationFingerprint}),
        flush: true,
      );
    } on FileSystemException {
      // Losing the marker only costs one full pass more than needed.
    }
  }

  /// The device profiles stored with this vault.
  ///
  /// See [DeviceProfile] for why they live here rather than in app storage:
  /// an app reinstall must not cost the reader settings again.
  Future<List<DeviceProfile>> listDeviceProfiles() async {
    final directory = _deviceProfileDirectory;
    if (!await directory.exists()) return const [];
    final profiles = <DeviceProfile>[];
    await for (final entry in directory.list()) {
      if (entry is! File || !entry.path.endsWith('.yaml')) continue;
      final profile = await _readDeviceProfile(entry);
      if (profile != null) profiles.add(profile);
    }
    profiles.sort((a, b) => a.displayName.compareTo(b.displayName));
    return profiles;
  }

  Future<DeviceProfile?> loadDeviceProfile(String key) =>
      _readDeviceProfile(_deviceProfileFile(key));

  Future<void> saveDeviceProfile(DeviceProfile profile) async {
    _ensureWritable();
    await _writeSidecar(
      _deviceProfileFile(profile.key),
      '${const JsonEncoder.withIndent('  ').convert(profile.toJson())}\n',
    );
  }

  Future<void> deleteDeviceProfile(String key) async {
    _ensureWritable();
    final file = _deviceProfileFile(key);
    if (await file.exists()) await file.delete();
  }

  /// The reader profile for a work, falling back to the vault's default.
  ///
  /// Layout, reading direction and page scale belong to the vault, not to the
  /// app: reinstalling once cost every manga its reading direction, and that
  /// must not happen again. A work without its own profile inherits the
  /// default, so a new series starts the way the last one was read.
  Future<PublicationReaderProfile> loadReaderProfile({String? workId}) async {
    if (workId != null) {
      final own = await _readReaderProfile(_readerProfileFile(workId));
      if (own != null) return own;
    }
    return await _readReaderProfile(_readerProfileFile(_defaultReaderKey)) ??
        const PublicationReaderProfile();
  }

  /// Writes the profile for one work and, at the same time, as the default —
  /// the next series then opens the way this one is being read.
  Future<void> saveReaderProfile(
    PublicationReaderProfile profile, {
    String? workId,
  }) async {
    _ensureWritable();
    final contents =
        '${const JsonEncoder.withIndent('  ').convert(profile.toJson())}\n';
    for (final key in {?workId, _defaultReaderKey}) {
      await _writeSidecar(_readerProfileFile(key), contents);
    }
  }

  /// The text profile for a work, falling back to the vault's default.
  ///
  /// Same reasoning as the comic profile: type size is a setting nobody wants
  /// to make twice, least of all after a reinstall.
  Future<ReflowReaderProfile> loadTextProfile({String? workId}) async {
    if (workId != null) {
      final own = await _readTextProfile(_textProfileFile(workId));
      if (own != null) return own;
    }
    return await _readTextProfile(_textProfileFile(_defaultReaderKey)) ??
        const ReflowReaderProfile();
  }

  Future<void> saveTextProfile(
    ReflowReaderProfile profile, {
    String? workId,
  }) async {
    _ensureWritable();
    final contents =
        '${const JsonEncoder.withIndent('  ').convert(profile.toJson())}\n';
    for (final key in {?workId, _defaultReaderKey}) {
      await _writeSidecar(_textProfileFile(key), contents);
    }
  }

  File _textProfileFile(String key) {
    final safe = key.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    return File(p.join(_readerProfileDirectory.path, 'text', '$safe.json'));
  }

  Future<ReflowReaderProfile?> _readTextProfile(File file) async {
    if (!await file.exists()) return null;
    try {
      final value = jsonDecode(await file.readAsString());
      if (value is! Map) return null;
      return ReflowReaderProfile.fromJson(Map<String, Object?>.from(value));
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  static const _defaultReaderKey = 'default';

  Directory get _readerProfileDirectory =>
      Directory(p.join(root.path, '_fundus', 'readers'));

  File _readerProfileFile(String key) {
    final safe = key.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    return File(p.join(_readerProfileDirectory.path, '$safe.json'));
  }

  Future<PublicationReaderProfile?> _readReaderProfile(File file) async {
    if (!await file.exists()) return null;
    try {
      final value = jsonDecode(await file.readAsString());
      if (value is! Map) return null;
      return PublicationReaderProfile.fromJson(
        Map<String, Object?>.from(value),
      );
    } on FileSystemException {
      return null;
    } on FormatException {
      // A profile written by a newer version is not worth refusing to read a
      // book over; the defaults still work.
      return null;
    }
  }

  Directory get _deviceProfileDirectory =>
      Directory(p.join(root.path, '_fundus', 'devices'));

  File _deviceProfileFile(String key) {
    // The key becomes a file name, so anything that could climb out of the
    // directory is stripped rather than trusted.
    final safe = key.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    return File(p.join(_deviceProfileDirectory.path, '$safe.yaml'));
  }

  /// Waits until everything asked of the sidecars is on disk.
  ///
  /// The writes are queued, so a setting made a moment ago may still be in
  /// flight. Anything that has to see it — closing the vault, a test reading
  /// the file back — waits here rather than guessing at a delay.
  Future<void> flushSidecarWrites() async {
    await _metadataImageOperations;
    if (!isReadOnly && !_closed) await persistMetadataHistory(force: true);
    await _metadataHistoryOperations;
    await _contentUpdateOperations;
    await _publicationReadQueue;
    await _sidecarWrites;
  }

  /// All personal/catalogue data and application pictures, but no media and
  /// no installation secrets. The backup itself contains private information.
  Future<void> backupTo(File target, {String? password}) async {
    await flushSidecarWrites();
    if (p.isWithin(root.path, target.absolute.path)) {
      throw ArgumentError(
        'Bitte die Sicherung außerhalb des Vaults speichern.',
      );
    }
    final directory = root;
    await Isolate.run(() => _snapshotBackup(directory, target, password));
  }

  /// Build a clean library exclusively from intentionally selected content.
  /// No database, annotations, sidecars or machine identity cross this boundary.
  Future<Directory> shareCopy(Directory parent, Set<String> workIds) {
    final directory = root;
    return Isolate.run(() => _shareCopy(directory, parent, workIds));
  }

  /// Restore into a new folder. The worker also validates the SQLite snapshot.
  /// Opens a disposable restore without registering a library or starting a plan.
  static Future<
    ({
      int works,
      int files,
      int notes,
      int bookmarks,
      int positions,
      int sidecars,
      int? missingMedia,
      int compared,
      int different,
    })
  >
  probeBackup(File archive, {String? password, Directory? compareWith}) =>
      Isolate.run(() => _probeBackup(archive, password, compareWith));

  static Future<Directory> restoreBackup(
    File backup,
    Directory parent, {
    String? password,
  }) => Isolate.run(() => _restoreBackup(backup, parent, password));

  /// Writes [contents] to [file] so that a reader never sees half of it, and
  /// so that a second writer cannot pull the ground away.
  Future<void> _writeSidecar(File file, String contents) {
    return _queueSidecar(() async {
      await file.parent.create(recursive: true);
      // A name of its own per write: a shared one is what let two writers
      // collide in the first place.
      final partial = File(
        '${file.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.${_sidecarCounter++}.part',
      );
      try {
        await partial.writeAsString(contents, flush: true);
        // File.rename replaces an existing file; deleting it first created
        // a data-loss window if the share disappeared between both calls.
        await partial.rename(file.path);
      } finally {
        if (await partial.exists()) await partial.delete();
      }
    });
  }

  Future<void> _queueSidecar(Future<void> Function() write) {
    final operation = _ioZone.run(() => _sidecarWrites.then((_) => write()));
    // The chain must survive a failed write, or one error would block every
    // later setting.
    _sidecarWrites = _ioZone.run(
      () => operation.catchError((Object error) {
        lastSidecarError = error;
      }),
    );
    return operation;
  }

  Future<DeviceProfile?> _readDeviceProfile(File file) async {
    if (!await file.exists()) return null;
    try {
      return DeviceProfile.fromJson(loadYaml(await file.readAsString()));
    } on FileSystemException {
      return null;
    } on YamlException {
      return null;
    }
  }

  Future<Map<String, int>> profileVotes() =>
      inspect((reader) => reader._database.votesByWork());

  Future<Map<String, ({String? position, String? marks})>> syncSignatures() =>
      inspect((reader) => reader._database.syncSignatures());

  Future<Map<String, String>> syncDigests() {
    final path = _databaseFile(root).path;
    final user = profileId;
    return Isolate.run(() {
      final db = FundusDatabase.openFile(
        File(path),
        readOnly: true,
        profileId: user,
      );
      try {
        return db.syncDigests();
      } finally {
        db.close();
      }
    });
  }

  Set<String> worksInSources(Set<String> ids, Set<String> sources) =>
      _database.worksInSources(ids, sources);

  Future<
    ({
      List<LibraryWorkSummary> works,
      Set<String> publicTags,
      List<LibrarySource> sources,
    })
  >
  catalogueSnapshot() {
    final path = root.path;
    final user = profileId;
    final info = manifest;
    return Isolate.run(() {
      final folder = Directory(path);
      final reader = FundusLibrary._(
        root: folder,
        manifest: info,
        configuration: LibraryConfiguration(),
        openMode: LibraryOpenMode.readOnly,
        database: FundusDatabase.openFile(
          _databaseFile(folder),
          readOnly: true,
          profileId: user,
        ),
      );
      try {
        return (
          works: reader.listWorks(includeMissing: true),
          publicTags: reader.listTags().toSet(),
          sources: reader.listSources(),
        );
      } finally {
        reader.close();
      }
    });
  }

  List<LibraryWorkSummary> listWorks({bool includeMissing = false}) => _database
      .listWorks(includeMissing: includeMissing)
      .map(_withAbsoluteCoverPath)
      .toList(growable: false);

  List<LibraryWorkSummary> searchWorks([
    LibraryWorkQuery query = const LibraryWorkQuery(),
  ]) => LibraryWorkSearch.apply(listWorks(), query);

  Future<List<LibrarySavedView>> loadSavedViews() async {
    final file = File(
      p.join(root.path, metadataDirectoryName, 'saved_views.json'),
    );
    if (!await file.exists()) return const [];
    try {
      final value = jsonDecode(await file.readAsString());
      if (value is! List) return const [];
      final views = value
          .map(LibrarySavedView.fromJson)
          .whereType<LibrarySavedView>()
          .toList();
      views.sort(
        (left, right) =>
            left.name.toLowerCase().compareTo(right.name.toLowerCase()),
      );
      return views;
    } on FileSystemException {
      return const [];
    } on FormatException {
      return const [];
    }
  }

  Future<List<LibrarySavedView>> saveView(
    String name,
    LibraryWorkQuery query,
  ) async {
    _ensureWritable();
    final normalized = name.trim();
    if (normalized.isEmpty) {
      throw ArgumentError('Der Name darf nicht leer sein.');
    }
    final views = await loadSavedViews();
    final existing = views
        .where((view) => view.name.toLowerCase() == normalized.toLowerCase())
        .firstOrNull;
    final saved = LibrarySavedView(
      id: existing?.id ?? FundusId.generate(),
      name: normalized,
      query: query,
      updatedAt: DateTime.now().toUtc(),
    );
    final updated = [...views.where((view) => view.id != saved.id), saved]
      ..sort(
        (left, right) =>
            left.name.toLowerCase().compareTo(right.name.toLowerCase()),
      );
    await _writeSavedViews(updated);
    return updated;
  }

  Future<List<LibrarySavedView>> deleteSavedView(String id) async {
    _ensureWritable();
    final updated = (await loadSavedViews())
        .where((view) => view.id != id)
        .toList(growable: false);
    await _writeSavedViews(updated);
    return updated;
  }

  Future<void> _writeSavedViews(List<LibrarySavedView> views) async {
    final file = File(
      p.join(root.path, metadataDirectoryName, 'saved_views.json'),
    );
    await file.parent.create(recursive: true);
    await file.writeAsString(
      '${const JsonEncoder.withIndent('  ').convert(views.map((view) => view.toJson()).toList())}\n',
      flush: true,
    );
  }

  void deleteMissingWork(String workId) {
    _ensureWritable();
    _database.deleteMissingWork(workId);
  }

  List<LibraryPlaybackTrack> playbackTracks(String workId) {
    final tracks = _database
        .playbackTracks(workId)
        .map((track) {
          // A downloaded copy is a file like any other, and from here on it
          // is *the* file: the players and readers open it and never ask the
          // network again.
          final copy = track.offlinePath;
          final remote =
              track.sourceId != FundusDatabase.localSourceId && copy == null;
          // A remote file has no path on this device, and joining one onto
          // the vault root would invent a file that is not there. The caller
          // asks the source where the bytes are; here it only says that they
          // are elsewhere.
          final absolutePath =
              copy ??
              (remote ? '' : p.normalize(p.join(root.path, track.path)));
          if (!remote && copy == null && !p.isWithin(root.path, absolutePath)) {
            throw StateError(
              'Unsicherer Medienpfad im Bibliotheksindex: ${track.path}',
            );
          }
          return LibraryPlaybackTrack(
            fileId: track.fileId,
            relativePath: track.path,
            absolutePath: absolutePath,
            sourceId: remote ? track.sourceId : FundusDatabase.localSourceId,
            title: track.title,
            index: track.position,
            duration: track.durationMs == null
                ? null
                : Duration(milliseconds: track.durationMs!),
            audioMetadata: track.audioMetadata,
            episode: track.episode,
            sizeBytes: track.sizeBytes,
            contentRevision: track.contentRevision,
          );
        })
        .toList(growable: false);
    final subtitleRows = _database.subtitleFiles(workId);
    if (subtitleRows.isEmpty || tracks.isEmpty) return tracks;
    final byId = {for (final row in subtitleRows) row.fileId: row};
    final matched = matchSubtitles(
      [
        for (final track in tracks)
          (fileId: track.fileId, filename: track.title),
      ],
      [
        for (final row in subtitleRows)
          (
            fileId: row.fileId,
            filename: row.filename,
            relativePath: row.path,
            sizeBytes: row.sizeBytes,
            contentRevision: row.contentRevision,
          ),
      ],
    );
    return [
      for (final track in tracks)
        LibraryPlaybackTrack(
          fileId: track.fileId,
          relativePath: track.relativePath,
          absolutePath: track.absolutePath,
          sourceId: track.sourceId,
          title: track.title,
          index: track.index,
          duration: track.duration,
          audioMetadata: track.audioMetadata,
          episode: track.episode,
          sizeBytes: track.sizeBytes,
          contentRevision: track.contentRevision,
          subtitles: [
            for (final subtitle in matched[track.fileId] ?? const [])
              ?_locatedSubtitle(subtitle, byId[subtitle.fileId]!),
          ],
        ),
    ];
  }

  /// Where a subtitle's bytes are, by the same rules as a track's.
  LibrarySubtitle? _locatedSubtitle(
    LibrarySubtitle subtitle,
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
    row,
  ) {
    final copy = row.offlinePath;
    final remote = row.sourceId != FundusDatabase.localSourceId && copy == null;
    final absolutePath =
        copy ?? (remote ? '' : p.normalize(p.join(root.path, row.path)));
    // A subtitle is never worth a path outside the vault.
    if (!remote && copy == null && !p.isWithin(root.path, absolutePath)) {
      return null;
    }
    return subtitle.withLocation(
      absolutePath: absolutePath,
      sourceId: remote ? row.sourceId : FundusDatabase.localSourceId,
    );
  }

  /// The work a subtitle file belongs to.
  String? workIdForSubtitle(String fileId) =>
      _database.workIdForSubtitle(fileId);

  List<PodcastSubscription> podcastSubscriptions() =>
      _database.podcastSubscriptions();

  /// Fetches the show's new episodes from now on. Only a feed reached over
  /// HTTPS can be subscribed: an episode is a file written into the vault,
  /// and its address must not be something anybody on the way can change.
  void subscribePodcast(String workId) {
    _ensureWritable();
    final work = _database.workSummary(workId);
    final feed = work?.externalIds['feed'];
    final uri = feed == null ? null : Uri.tryParse(feed);
    if (work == null || work.sourceId != FundusDatabase.localSourceId) {
      throw StateError('Nur Werke dieser Bibliothek lassen sich abonnieren.');
    }
    if (uri == null || !uri.isScheme('https') || uri.host.isEmpty) {
      throw const FormatException(
        'Für ein Abo braucht der Podcast eine Feed-Adresse mit https.',
      );
    }
    _database.subscribePodcast(
      workId: workId,
      feedUrl: uri.toString(),
      subscribedAt: DateTime.now().toUtc(),
    );
  }

  void unsubscribePodcast(String workId) {
    _ensureWritable();
    _database.unsubscribePodcast(workId);
  }

  void recordPodcastCheck({
    required String workId,
    required DateTime checkedAt,
    String? error,
    Set<String> seen = const {},
  }) {
    if (isReadOnly) return;
    _database.recordPodcastCheck(
      workId: workId,
      checkedAt: checkedAt,
      error: error,
      seen: seen,
    );
  }

  /// Writes down a stretch of listening, watching or reading on this device.
  ///
  /// Kept in the index only: it says when somebody was at what, which is
  /// nobody else's business, so it is neither synced nor written to sidecars.
  void recordPlayEvent({
    required String workId,
    required DateTime startedAt,
    required DateTime endedAt,
    required int secondsPlayed,
    required String deviceId,
  }) {
    if (isReadOnly) return;
    _database.recordPlayEvent(
      workId: workId,
      startedAt: startedAt,
      endedAt: endedAt,
      secondsPlayed: secondsPlayed,
      deviceId: deviceId,
    );
  }

  UsageSummary usageSummary({
    required DateTime from,
    required DateTime until,
    Set<String> excludedWorkIds = const {},
  }) => _database.usageSummary(
    from: from,
    until: until,
    excludedWorkIds: excludedWorkIds,
  );

  /// Files that travel with a work's content without being content: its
  /// subtitles. Same shape as [contentFiles], so an offline copy is fetched
  /// and removed the same way.
  List<
    ({
      String fileId,
      String filename,
      String? offlinePath,
      String availability,
      int sizeBytes,
    })
  >
  companionFiles(String workId) => [
    for (final row in _database.subtitleFiles(workId))
      (
        fileId: row.fileId,
        filename: row.filename,
        offlinePath: row.offlinePath,
        availability: row.availability,
        sizeBytes: row.sizeBytes,
      ),
  ];

  /// Resolves a file through the indexed relation instead of walking all
  /// works. The server uses this for every stream request.
  String? workIdForFile(String fileId) => _database.workIdForFile(fileId);

  /// Whether this work is the kind whose one file names its own chapters.
  static const _chapteredKinds = {'audiobook', 'podcast', 'podcast_episode'};

  bool _carriesChapters(String workId) {
    final kind = _database.workKind(workId);
    return kind != null && _chapteredKinds.contains(kind);
  }

  Future<List<LibraryPlaybackChapter>> playbackChapters(String workId) async {
    final tracks = playbackTracks(workId);
    if (tracks.isEmpty) return const [];
    if (tracks.length > 1) {
      return [
        for (var index = 0; index < tracks.length; index++)
          LibraryPlaybackChapter(
            title: p.basenameWithoutExtension(tracks[index].title),
            fileId: tracks[index].fileId,
            trackIndex: index,
            position: Duration.zero,
            duration: tracks[index].duration,
          ),
      ];
    }

    final track = tracks.single;
    // Only where chapters are a thing the file actually carries.
    //
    // Looking for them means walking the container's atom tree, header by
    // header, seeking as it goes — over a network share that is hundreds of
    // round trips before the first frame. It is how an audiobook in one file
    // names its chapters, and it is not how a film does anything: a film has
    // one entry either way, so the walk buys nothing and costs the wait
    // before playback starts.
    if (!_carriesChapters(workId)) {
      return [
        LibraryPlaybackChapter(
          title: p.basenameWithoutExtension(track.title),
          fileId: track.fileId,
          trackIndex: 0,
          position: Duration.zero,
          duration: track.duration,
        ),
      ];
    }
    final embedded = await const EmbeddedCoverExtractor().extractChapters(
      File(track.absolutePath),
    );
    if (embedded.isEmpty) {
      return [
        LibraryPlaybackChapter(
          title: p.basenameWithoutExtension(track.title),
          fileId: track.fileId,
          trackIndex: 0,
          position: Duration.zero,
          duration: track.duration,
        ),
      ];
    }
    return [
      for (var index = 0; index < embedded.length; index++)
        LibraryPlaybackChapter(
          title: embedded[index].title,
          fileId: track.fileId,
          trackIndex: 0,
          position: embedded[index].position,
          duration: index + 1 < embedded.length
              ? embedded[index + 1].position - embedded[index].position
              : track.duration == null
              ? null
              : track.duration! - embedded[index].position,
        ),
    ];
  }

  /// The chapters inside one file of a work.
  ///
  /// A podcast is a folder of episodes, so the work's own chapter list is a
  /// list of episodes and says nothing about what is inside one of them. This
  /// looks into the file that is playing — which is where a podcast keeps its
  /// chapters, and its chapter pictures.
  Future<List<LibraryPlaybackChapter>> trackChapters(
    String workId,
    String fileId,
  ) async {
    final track = playbackTracks(
      workId,
    ).where((candidate) => candidate.fileId == fileId).firstOrNull;
    if (track == null) return const [];
    final embedded = await const EmbeddedCoverExtractor().extractChapters(
      File(track.absolutePath),
    );
    if (embedded.length < 2) return const [];
    final index = playbackTracks(
      workId,
    ).indexWhere((candidate) => candidate.fileId == fileId);
    return [
      for (var position = 0; position < embedded.length; position++)
        LibraryPlaybackChapter(
          title: embedded[position].title,
          fileId: fileId,
          trackIndex: index < 0 ? 0 : index,
          position: embedded[position].position,
          duration: position + 1 < embedded.length
              ? embedded[position + 1].position - embedded[position].position
              : track.duration == null
              ? null
              : track.duration! - embedded[position].position,
          imagePath: await _keepChapterImage(
            fileId: fileId,
            index: position,
            image: embedded[position].image,
          ),
        ),
    ];
  }

  /// Unpacks a chapter picture once and hands back where it lies.
  ///
  /// Inside the file it is unreachable for anything that draws pictures, and
  /// carrying a few megabytes of image bytes through the player for every
  /// chapter is not a plan. Written next to the covers, named after the file
  /// it came out of, and written only once.
  Future<String?> _keepChapterImage({
    required String fileId,
    required int index,
    required EmbeddedCover? image,
  }) async {
    if (image == null || isReadOnly) return null;
    final directory = Directory(
      p.join(root.path, metadataDirectoryName, 'chapters'),
    );
    final target = File(
      p.join(directory.path, '$fileId-$index.${image.extension}'),
    );
    try {
      if (await target.exists()) return target.path;
      await directory.create(recursive: true);
      await target.writeAsBytes(image.bytes, flush: true);
      return target.path;
    } on FileSystemException {
      // A picture that will not come out of the file is a picture nobody
      // sees, never a reason for the episode not to play.
      return null;
    }
  }

  String? workDirectoryPath(String workId) {
    final sourcePath = _database.workSourcePath(workId);
    if (sourcePath == null) return null;
    return _portableWorkDirectory(sourcePath).path;
  }

  Future<Map<String, Object?>?> loadPortableReaderProfile({
    required String workId,
    required String deviceKey,
    required String readerKind,
  }) async {
    final sourcePath = _database.workSourcePath(workId);
    if (sourcePath == null) return null;
    final file = File(
      p.join(_workSidecarDirectory(sourcePath).path, 'reader-settings.yaml'),
    );
    if (!await file.exists()) return null;
    try {
      final value = loadYaml(await file.readAsString());
      if (value is! Map) return null;
      final devices = value['devices'];
      if (devices is! Map) return null;
      final device = devices[deviceKey];
      if (device is! Map) return null;
      final profile = device[readerKind];
      return profile is Map
          ? Map<String, Object?>.from(profile.cast<Object?, Object?>())
          : null;
    } on FileSystemException {
      return null;
    } on YamlException {
      return null;
    }
  }

  Future<void> savePortableReaderProfile({
    required String workId,
    required String deviceKey,
    required String readerKind,
    required Map<String, Object?> profile,
  }) => _queueSidecar(() async {
    _ensureWritable();
    if (utf8.encode(jsonEncode(profile)).length > 8192 ||
        deviceKey.length > 128 ||
        readerKind.length > 32) {
      throw const FormatException('Leseprofil ist zu groß.');
    }
    final sourcePath = _database.workSourcePath(workId);
    if (sourcePath == null) return;
    final directory = _workSidecarDirectory(sourcePath);
    await directory.create(recursive: true);
    final file = File(p.join(directory.path, 'reader-settings.yaml'));
    var values = <String, Object?>{'format_version': 1};
    if (await file.exists()) {
      try {
        final decoded = loadYaml(await file.readAsString());
        if (decoded is Map) {
          values = Map<String, Object?>.from(decoded.cast<Object?, Object?>());
        }
      } on FileSystemException {
        // A new portable settings file can replace an unreadable old one.
      } on YamlException {
        // A malformed optional profile must not block the reader.
      }
    }
    final devices = values['devices'] is Map
        ? Map<String, Object?>.from(values['devices'] as Map)
        : <String, Object?>{};
    final device = devices[deviceKey] is Map
        ? Map<String, Object?>.from(devices[deviceKey] as Map)
        : <String, Object?>{};
    if (!devices.containsKey(deviceKey) && devices.length >= 64 ||
        !device.containsKey(readerKind) && device.length >= 12) {
      throw const FormatException('Zu viele Leseprofile.');
    }
    device[readerKind] = profile;
    devices[deviceKey] = device;
    values['devices'] = devices;
    final partial = File('${file.path}.part');
    await partial.writeAsString(
      '${const JsonEncoder.withIndent('  ').convert(values)}\n',
      flush: true,
    );
    await partial.rename(file.path);
  });

  LibraryPlaybackProgress? loadProgress(String workId) =>
      _database.loadProgress(workId);

  Map<String, String> workTitles(List<String> ids) => _database.workTitles(ids);

  /// One work, in the same shape [listWorks] hands them out.
  ///
  /// The absolute-path step is not optional decoration: without it the cover
  /// comes back as a vault-relative path, no file is found under it, and the
  /// work loses its picture the moment anything refreshes it on its own.
  LibraryWorkSummary? workSummary(String workId) {
    final work = _database.workSummary(workId);
    return work == null ? null : _withAbsoluteCoverPath(work);
  }

  List<LibraryPlaybackRevision> listProgressRevisions(
    String workId, {
    int? limit,
  }) => _database.listProgressRevisions(workId, limit: limit);

  List<LibraryPlaybackRevision> listCheckpointRevisions(
    String workId, {
    int perDevice = 3,
  }) => _database.listCheckpointRevisions(workId, perDevice: perDevice);

  /// The position from elsewhere that is waiting to be answered, if any.
  LibraryProgressChoice? progressChoice(String workId, {String? userId}) =>
      _database.progressChoice(workId, userId: userId ?? profileId);

  List<String> worksWithProgressChoices({String? userId}) =>
      _database.worksWithProgressChoices(userId: userId ?? profileId);

  /// Keeps a position that was not taken, so it can be offered on opening.
  void recordProgressChoice(LibraryProgressChoice choice) {
    _ensureWritable();
    _database.recordProgressChoice(choice, userId: choice.userId);
  }

  void clearProgressChoice(String workId, {String? userId}) {
    _ensureWritable();
    _database.clearProgressChoice(workId, userId: userId ?? profileId);
  }

  /// Takes the position that was offered and makes it this device's.
  LibraryPlaybackProgress? takeProgressChoice(
    String workId, {
    String deviceId = 'desktop-local',
    String deviceName = '',
    String? userId,
  }) {
    _ensureWritable();
    final choice = progressChoice(workId, userId: userId);
    if (choice == null) return null;
    clearProgressChoice(workId, userId: userId);
    final fileId = choice.fileId;
    if (fileId == null) return null;
    return _database.saveMediaProgress(
      workId: workId,
      fileId: fileId,
      position: choice.position,
      finished: choice.finished,
      deviceId: deviceId,
      deviceName: deviceName,
      operationId: FundusId.generate(),
    );
  }

  LibraryPlaybackProgress restoreProgressRevision({
    required String workId,
    required int revision,
    String deviceId = 'desktop-local',
    String deviceName = '',
    String? operationId,
  }) {
    _ensureWritable();
    return _database.restoreProgressRevision(
      workId: workId,
      revision: revision,
      deviceId: deviceId,
      deviceName: deviceName,
      operationId: operationId ?? FundusId.generate(),
    );
  }

  /// What is known about the single files of a work — a podcast episode's
  /// own text and date, as the show's feed tells it.
  Map<String, FileDetail> fileDetails(String workId) =>
      _database.fileDetails(workId);

  void setFileDetail({
    required String workId,
    required String fileId,
    String? title,
    String? description,
    DateTime? publishedAt,
  }) {
    _ensureWritable();
    _database.setFileDetail(
      workId: workId,
      fileId: fileId,
      title: title,
      description: description,
      publishedAt: publishedAt,
    );
  }

  /// Marks a work as a favourite, or takes the mark back.
  void setFavourite({
    required String workId,
    required bool favourite,
    String? userId,
  }) {
    _ensureWritable();
    _database.setFavourite(
      workId: workId,
      favourite: favourite,
      userId: userId,
    );
  }

  /// The files of a work somebody has ticked off.
  ///
  /// Separate from the position, because they answer different questions: the
  /// position is „wo war ich", this is „Folge 3 habe ich gesehen". A series is
  /// watched out of order often enough that one cannot stand in for the other.
  Set<String> finishedFiles(String workId, {String? userId}) =>
      _database.finishedFiles(workId, userId: userId);

  void setFileFinished({
    required String workId,
    required String fileId,
    required bool finished,
    String? userId,
  }) {
    _ensureWritable();
    _database.setFileFinished(
      workId: workId,
      fileId: fileId,
      finished: finished,
      userId: userId,
    );
  }

  LibraryPlaybackProgress saveProgress({
    required String workId,
    required String fileId,
    required Duration position,
    Duration? duration,
    bool finished = false,
    String deviceId = 'desktop-local',
    String deviceName = '',
    String? operationId,
    bool checkpoint = false,
    int? expectedRevision,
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
    operationId: operationId ?? FundusId.generate(),
    checkpoint: checkpoint,
    expectedRevision: expectedRevision,
  );

  LibraryPlaybackProgress saveMediaProgress({
    required String workId,
    required String fileId,
    required MediaPosition position,
    bool finished = false,
    String deviceId = 'desktop-local',
    String deviceName = '',
    String? operationId,
    DateTime? updatedAt,
    bool checkpoint = false,
    int? expectedRevision,
  }) {
    final result = _database.saveMediaProgress(
      workId: workId,
      fileId: fileId,
      position: position,
      finished: finished,
      deviceId: deviceId,
      deviceName: deviceName,
      operationId: operationId ?? FundusId.generate(),
      updatedAt: updatedAt,
      checkpoint: checkpoint,
      expectedRevision: expectedRevision,
    );
    // Normal playback updates stay in the database. A checkpoint is the
    // deliberate boundary (close/stop/sync) at which the portable vault
    // should be touched; otherwise a network vault would receive writes
    // every few seconds.
    if (checkpoint && _usesPortableSidecars(workId)) {
      unawaited(
        persistProgressCheckpoint(result).catchError((Object error) {
          lastSidecarError = error;
        }),
      );
    }
    return result;
  }

  /// Await only this checkpoint, never chapter inspection or future metadata
  /// work. The server must not issue a durable receipt before this succeeds.
  Future<void> persistProgressCheckpoint(LibraryPlaybackProgress result) {
    _ensureWritable();
    if (!result.checkpoint || !_usesPortableSidecars(result.workId)) {
      return Future.error(StateError('Kein portabler Abschlussstand.'));
    }
    final key = '${result.workId}:${result.operationId}:${result.revision}';
    final pending = _checkpointWrites[key];
    if (pending != null) return pending;
    final workId = result.workId;
    final fileId = result.fileId;
    final sourcePath = _database.workSourcePath(workId);
    if (sourcePath != null) {
      final relativePath = playbackTracks(workId)
          .where((track) => track.fileId == fileId)
          .map((track) => track.relativePath)
          .firstOrNull;
      if (relativePath != null) {
        final sidecar = File(
          p.join(_personalDirectory(sourcePath).path, 'progress.json'),
        );
        final operation =
            _writeSidecar(
              sidecar,
              '${const JsonEncoder.withIndent('  ').convert({'format_version': 2, 'work_id': workId, 'file_path': relativePath, 'work_file_path': p.posix.relative(relativePath, from: sourcePath), 'position': result.position.toJson(), 'finished': result.finished, 'updated_at': result.updatedAt.toUtc().toIso8601String(), 'device_id': result.deviceId, 'device_name': result.deviceName})}\n',
            ).whenComplete(() {
              _checkpointWrites.remove(key);
            });
        _checkpointWrites[key] = operation;
        return operation;
      }
    }
    return Future.error(
      StateError('Portabler Abschlussstand nicht zuordenbar.'),
    );
  }

  /// Wer an einem Werk beteiligt ist, mit Bild, wo eines da ist.
  List<({String name, String role, String? imagePath})> peopleOf(
    String workId,
  ) => _database.peopleOf(workId);

  /// Macht aus den Namen in den Metadaten echte Personen.
  ///
  /// Läuft am Ende eines Scans für den ganzen Bestand und nach einem
  /// Metadaten-Abgleich für das eine Werk. Eine Besetzung vom Abgleich bleibt
  /// dabei unangetastet.
  int derivePeopleFromMetadata({String? workId}) =>
      _database.derivePeopleFromMetadata(workId: workId);

  /// Schreibt die Beteiligten eines Werks neu.
  void replaceWorkPeople(
    String workId,
    List<({String name, String role, String? imagePath})> people,
  ) {
    _ensureWritable();
    _database.replaceWorkPeople(workId, people);
  }

  /// Der Pfad zum Bild einer Person, relativ zur Bibliothek.
  String? personImage(String name) => _database.personImage(name);

  PersonProfile? personProfile(String name) => _database.personProfile(name);

  void savePersonProfile({
    required String currentName,
    required String displayName,
    required String notes,
    required Map<String, String> externalIds,
  }) {
    _ensureWritable();
    _database.savePersonProfile(
      currentName: currentName,
      displayName: displayName,
      notes: notes,
      externalIds: externalIds,
    );
  }

  /// Legt das Bild einer Person in der Bibliothek ab.
  ///
  /// In der Bibliothek und nicht bei der App: ein Gesicht gehört zum Bestand
  /// wie ein Cover, und ein Ordner, den man auf ein anderes Gerät trägt, soll
  /// ihn mitnehmen. Der Dateiname kommt aus dem Namen, damit dieselbe Person
  /// nicht zweimal liegt.
  Future<String> cachePersonImage({
    required String name,
    required Uint8List bytes,
    String extension = 'jpg',
  }) async {
    _ensureWritable();
    if (bytes.isEmpty) throw ArgumentError.value(bytes, 'bytes');
    final safe = name.trim().toLowerCase().replaceAll(
      RegExp(r'[^a-z0-9]+'),
      '-',
    );
    final key = safe.isEmpty ? '${name.hashCode.abs()}' : safe;
    final normalized = extension.toLowerCase() == 'png' ? 'png' : 'jpg';
    final directory = Directory(
      p.join(root.path, metadataDirectoryName, 'people'),
    );
    await directory.create(recursive: true);
    final filename = '$key.$normalized';
    final target = File(p.join(directory.path, filename));
    await target.writeAsBytes(bytes, flush: true);
    final relative = p.posix.join(metadataDirectoryName, 'people', filename);
    _database.setPersonImage(name, relative);
    return relative;
  }

  Future<String> cacheGeneratedCover({
    required String workId,
    required Uint8List bytes,
    String extension = 'png',
  }) => _imageOperation(() async {
    _ensureWritable();
    final store = MetadataImageStore(root);
    final old = _database.metadataCoverDescriptor(workId);
    final version = await store.store(
      bytes,
      role: 'cover',
      extension: extension,
    );
    final changesVisible = old.prefersGenerated || old.folderPath == null;
    if (old.generatedPath == version.path &&
        (!changesVisible ||
            MetadataImageVersion.inState(
                  _database
                      .metadataImageProof(workId, 'cover', old.path)
                      ?.value,
                )?.digest ==
                version.digest)) {
      return p.join(root.path, p.fromUri(version.path));
    }
    final oldState = changesVisible
        ? await _snapshotImageState(store, workId, 'cover', old.path)
        : null;
    final newState = _imageFieldState(version);
    _database.recordMetadataMutation(
      workId: workId,
      source: MetadataEditBatch.current?.source ?? 'user',
      prepare: oldState == null
          ? null
          : () => _database.setMetadataImageProof(
              workId: workId,
              role: 'cover',
              selectedPath: old.path,
              state: oldState,
            ),
      action: () {
        if (_database.metadataCoverDescriptor(workId) != old) {
          throw StateError('Das Titelbild wurde zwischenzeitlich geändert.');
        }
        _database.setGeneratedCoverPath(workId, version.path);
        _database.setMetadataImageProof(
          workId: workId,
          role: 'generated',
          selectedPath: version.path,
          state: newState,
        );
        if (changesVisible) {
          _database.setMetadataImageProof(
            workId: workId,
            role: 'cover',
            selectedPath: version.path,
            state: newState,
          );
        }
      },
    );
    _metadataImageCollectionPending = true;
    await persistMetadataHistory();
    await _writeMetadataSidecar(workId);
    return p.join(root.path, p.fromUri(version.path));
  });

  Future<void> setCoverPreference(String workId, {required bool generated}) =>
      _imageOperation(() async {
        _ensureWritable();
        final old = _database.metadataCoverDescriptor(workId);
        if (old.prefersGenerated == generated) return;
        final selected = generated
            ? old.generatedPath
            : old.folderPath ?? old.generatedPath;
        final store = MetadataImageStore(root);
        final oldState = await _snapshotImageState(
          store,
          workId,
          'cover',
          old.path,
        );
        final newState = await _snapshotImageState(
          store,
          workId,
          'cover',
          selected,
        );
        _database.recordMetadataMutation(
          workId: workId,
          source: MetadataEditBatch.current?.source ?? 'user',
          prepare: () => _database.setMetadataImageProof(
            workId: workId,
            role: 'cover',
            selectedPath: old.path,
            state: oldState,
          ),
          action: () {
            if (_database.metadataCoverDescriptor(workId) != old) {
              throw StateError(
                'Das Titelbild wurde zwischenzeitlich geändert.',
              );
            }
            _database.setCoverPreference(workId, generated: generated);
            _database.setMetadataImageProof(
              workId: workId,
              role: 'cover',
              selectedPath: selected,
              state: newState,
            );
          },
        );
        _metadataImageCollectionPending = true;
        await persistMetadataHistory();
        await _writeMetadataSidecar(workId);
      });

  /// Keeps a wide picture for a work.
  ///
  /// The stage and the head of a detail page are landscape; a cover is not.
  /// Blowing a 2:3 poster up to fill them and blurring the result is a
  /// stopgap — where a service knows the backdrop, it is kept beside the
  /// cover and used instead.
  Future<String> cacheBackdrop({
    required String workId,
    required Uint8List bytes,
    String extension = 'jpg',
  }) => _imageOperation(() async {
    _ensureWritable();
    final store = MetadataImageStore(root);
    final old = _database.metadataBackdropPath(workId);
    final version = await store.store(
      bytes,
      role: 'backdrop',
      extension: extension,
    );
    if (old == version.path &&
        MetadataImageVersion.inState(
              _database.metadataImageProof(workId, 'backdrop', old)?.value,
            )?.digest ==
            version.digest) {
      return p.join(root.path, p.fromUri(version.path));
    }
    final oldState = await _snapshotImageState(store, workId, 'backdrop', old);
    final newState = _imageFieldState(version);
    _database.recordMetadataMutation(
      workId: workId,
      source: MetadataEditBatch.current?.source ?? 'user',
      prepare: () => _database.setMetadataImageProof(
        workId: workId,
        role: 'backdrop',
        selectedPath: old,
        state: oldState,
      ),
      action: () {
        if (_database.metadataBackdropPath(workId) != old) {
          throw StateError('Das Breitbild wurde zwischenzeitlich geändert.');
        }
        _database.setBackdropPath(workId, version.path);
        _database.setMetadataImageProof(
          workId: workId,
          role: 'backdrop',
          selectedPath: version.path,
          state: newState,
        );
      },
    );
    _metadataImageCollectionPending = true;
    await persistMetadataHistory();
    await _writeMetadataSidecar(workId);
    return p.join(root.path, p.fromUri(version.path));
  });

  Future<T> _imageOperation<T>(Future<T> Function() action) {
    final operation = _metadataImageOperations.then((_) => action());
    _metadataImageOperations = _ioZone.run(
      () => operation.then<void>((_) {}, onError: (Object _) {}),
    );
    return operation;
  }

  MetadataFieldState _imageFieldState(
    MetadataImageVersion version, {
    String? source,
    DateTime? at,
  }) => MetadataFieldState(
    present: true,
    value: {'image': version.toJson()},
    source: source ?? MetadataEditBatch.current?.source ?? 'user',
    originAt: at ?? DateTime.now().toUtc(),
    locked: (source ?? MetadataEditBatch.current?.source ?? 'user') == 'user',
  );

  Future<MetadataFieldState> _snapshotImageState(
    MetadataImageStore store,
    String workId,
    String role,
    String? path,
  ) async {
    if (path == null) return MetadataFieldState(present: false);
    final version = await store.snapshot(path, role: role);
    final previous = _database.metadataImageProof(workId, role, path);
    final previousVersion = MetadataImageVersion.inState(previous?.value);
    return _imageFieldState(
      version,
      source: previousVersion?.digest == version.digest
          ? previous!.source
          : path.startsWith('.library/')
          ? 'generated'
          : 'folder',
      at: previousVersion?.digest == version.digest ? previous!.originAt : null,
    );
  }

  PlaybackSession savePlaybackSession(
    PlaybackSession session, {
    String? userId,
    String deviceId = 'desktop-local',
    int? expectedRevision,
  }) {
    _ensureWritable();
    return _database.savePlaybackSession(
      session,
      userId: userId,
      deviceId: deviceId,
      expectedRevision: expectedRevision,
    );
  }

  PlaybackSession? loadPlaybackSession(String sessionId) =>
      _database.loadPlaybackSession(sessionId);

  PlaybackSession? latestPlaybackSession({String? userId}) =>
      _database.latestPlaybackSession(userId: userId);

  /// Welche Werke seit [since] einen neuen Stand haben — die eine Frage, mit
  /// der ein Gerät herausfindet, was es nachziehen muss.
  List<({String workId, DateTime updatedAt})> progressChangedSince(
    DateTime? since, {
    int limit = 500,
  }) => _database.progressChangedSince(since, limit: limit);

  Stream<void> get annotationUpdates => _database.annotationUpdates;
  Stream<void> get personalChanges => _database.personalChanges;
  int offlineMediaBytes(String source) => _database.offlineMediaBytes(source);

  String personalHead({required bool protected}) =>
      _database.personalHead(protected: protected);

  List<({int cursor, String workId})> annotationPage(
    int after, {
    int limit = 26,
    bool? includeProtected,
  }) => _database.annotationPage(
    after,
    limit: limit,
    includeProtected: includeProtected,
  );

  List<({int cursor, String workId, DateTime updatedAt})> progressPage(
    int after, {
    int limit = 25,
    bool? includeProtected,
  }) => _database.progressPage(
    after,
    limit: limit,
    includeProtected: includeProtected,
  );

  /// Welche Werke überhaupt etwas haben, das sich abgleichen ließe — ein
  /// Stand, eine Notiz, ein Lesezeichen, ein Schlagwort.
  Set<String> worksWorthSyncing() => _database.worksWorthSyncing();

  /// Was ein Werk belegt und wie groß sein Bild ist.
  ({int bytes, int? width, int? height, int files}) workStorage(
    String workId,
  ) => _database.workStorage(workId);

  /// Wohin die Terabyte gegangen sind — eine Zeile je Art von Werk.
  List<({String kind, int works, int files, int bytes})> storageByKind() =>
      _database.storageByKind();

  /// Wie viel im Katalog auf nichts mehr zeigt.
  ({int missingFiles, int emptyWorks}) orphanCount() => _database.orphanCount();

  /// Räumt weg, was auf nichts mehr zeigt, und sagt, wie viel es war.
  ({int files, int works}) removeOrphans() => _database.removeOrphans();

  /// Wie groß die Katalogdatei selbst ist.
  int catalogueBytes() {
    final file = _databaseFile(root);
    return file.existsSync() ? file.lengthSync() : 0;
  }

  /// Verdichtet die Katalogdatei und sagt, was das gebracht hat.
  ({int before, int after}) compactCatalogue() {
    final before = catalogueBytes();
    _database.compact();
    return (before: before, after: catalogueBytes());
  }

  /// Wo in jeder Datei eines Werks jemand steht — für Werke, deren Dateien
  /// für sich stehen (eine Podcast-Folge, nicht das Kapitel eines Hörbuchs).
  Map<String, ({double position, double? total, DateTime updatedAt})>
  filePositions(String workId) => _database.filePositions(workId);

  void saveFilePosition({
    required String workId,
    required String fileId,
    required double position,
    double? total,
  }) {
    if (isReadOnly) return;
    _database.saveFilePosition(
      workId: workId,
      fileId: fileId,
      position: position,
      total: total,
    );
  }

  void clearFilePosition({required String workId, required String fileId}) {
    if (isReadOnly) return;
    _database.clearFilePosition(workId: workId, fileId: fileId);
  }

  List<LibraryPlaylist> listPlaylists() => _database.listPlaylists();

  LibraryPlaylist? loadPlaylist(String playlistId) =>
      _database.loadPlaylist(playlistId);

  LibraryPlaylist savePlaylist({
    String? playlistId,
    required String name,
    List<String> workIds = const [],
    List<PlaylistEntry>? entries,
    String? mediaType,
  }) {
    _ensureWritable();
    return _database.savePlaylist(
      playlistId: playlistId,
      name: name,
      workIds: workIds,
      entries: entries,
      mediaType: mediaType,
    );
  }

  /// Puts one work — or one file of it — at the end of a list.
  ///
  /// Adding the same thing twice is not an error and not a duplicate: a list
  /// somebody built by hand should not silently grow a second copy of a
  /// track, so an entry that is already in the list stays where it is.
  LibraryPlaylist addToPlaylist({
    required String playlistId,
    required PlaylistEntry entry,
  }) {
    _ensureWritable();
    final playlist = _database.loadPlaylist(playlistId);
    if (playlist == null) throw StateError('Liste wurde nicht gefunden.');
    if (playlist.entries.contains(entry)) return playlist;
    return _database.savePlaylist(
      playlistId: playlistId,
      name: playlist.name,
      entries: [...playlist.entries, entry],
      mediaType: playlist.mediaType,
    );
  }

  /// Takes the line at [index] out. Positions decide, not identity: the same
  /// track may legitimately be in a list twice.
  LibraryPlaylist removeFromPlaylist({
    required String playlistId,
    required int index,
  }) {
    _ensureWritable();
    final playlist = _database.loadPlaylist(playlistId);
    if (playlist == null) throw StateError('Liste wurde nicht gefunden.');
    if (index < 0 || index >= playlist.entries.length) return playlist;
    final entries = [...playlist.entries]..removeAt(index);
    return _database.savePlaylist(
      playlistId: playlistId,
      name: playlist.name,
      entries: entries,
      mediaType: playlist.mediaType,
    );
  }

  /// Moves a line, the way a finger drags it: taken out at [from] and put
  /// back at [to] in the list that no longer contains it.
  LibraryPlaylist reorderPlaylist({
    required String playlistId,
    required int from,
    required int to,
  }) {
    _ensureWritable();
    final playlist = _database.loadPlaylist(playlistId);
    if (playlist == null) throw StateError('Liste wurde nicht gefunden.');
    final entries = [...playlist.entries];
    if (from < 0 || from >= entries.length) return playlist;
    final entry = entries.removeAt(from);
    entries.insert(to.clamp(0, entries.length), entry);
    return _database.savePlaylist(
      playlistId: playlistId,
      name: playlist.name,
      entries: entries,
      mediaType: playlist.mediaType,
    );
  }

  /// Renames a list without touching what is in it.
  LibraryPlaylist renamePlaylist({
    required String playlistId,
    required String name,
  }) {
    _ensureWritable();
    final playlist = _database.loadPlaylist(playlistId);
    if (playlist == null) throw StateError('Liste wurde nicht gefunden.');
    return _database.savePlaylist(
      playlistId: playlistId,
      name: name,
      entries: playlist.entries,
      mediaType: playlist.mediaType,
    );
  }

  /// Übernimmt eine Liste, wie sie auf einem anderen Gerät steht — mit ihrer
  /// Fassungsnummer, damit ein Abgleich sich nicht selbst hochzählt.
  void adoptPlaylist(LibraryPlaylist playlist) {
    _ensureWritable();
    _database.adoptPlaylist(playlist);
  }

  void deletePlaylist(String playlistId) {
    _ensureWritable();
    _database.deletePlaylist(playlistId);
  }

  WorkAnnotations loadAnnotations(String workId) =>
      _database.loadAnnotations(workId);

  /// Die Schlagwörter dieser Bibliothek.
  ///
  /// Geschützte sind standardmäßig nicht dabei — wer sie braucht, muss danach
  /// fragen, und wer nicht daran denkt, verrät nichts.
  List<String> listTags({bool includeProtected = false}) =>
      _database.listTags(includeProtected: includeProtected);

  bool isTagProtected(String name) => _database.isTagProtected(name);

  /// Die Rollen, in denen jemand an einem Werk beteiligt sein kann.
  List<PersonRole> listPersonRoles() => _database.listPersonRoles();

  Future<PersonRole> savePersonRole({
    required String name,
    List<String> aliases = const [],
    int position = 0,
    String? id,
  }) async {
    _ensureWritable();
    return _database.savePersonRole(
      name: name,
      aliases: aliases,
      position: position,
      id: id,
    );
  }

  Future<void> deletePersonRole(String id) async {
    _ensureWritable();
    _database.deletePersonRole(id);
  }

  Future<void> setTagProtected(String name, {required bool protected}) async {
    _ensureWritable();
    _database.setTagProtected(name, protected: protected);
  }

  List<WorkPropertyDefinition> listPropertyDefinitions({
    String? mediaKind,
    bool includeProtected = true,
  }) => _database.listPropertyDefinitions(
    mediaKind: mediaKind,
    includeProtected: includeProtected,
  );

  Future<WorkPropertyDefinition> savePropertyDefinition({
    required String mediaKind,
    required String name,
    required PropertyValueType valueType,
    List<String> options = const [],
    bool protected = false,
    int position = 0,
    String? id,
  }) async {
    _ensureWritable();
    final result = _database.savePropertyDefinition(
      mediaKind: mediaKind,
      name: name,
      valueType: valueType,
      options: options,
      protected: protected,
      position: position,
      id: id,
    );
    await _writePropertyDefinitions();
    return result;
  }

  Future<void> deletePropertyDefinition(String id) async {
    _ensureWritable();
    _database.deletePropertyDefinition(id);
    _deletedPropertyDefinitions.add(id);
    await _writePropertyDefinitions();
  }

  Map<String, WorkPropertyValue> loadWorkProperties(String workId) =>
      _database.loadWorkProperties(workId);

  Future<void> setWorkProperty({
    required String workId,
    required String definitionId,
    required Object? value,
    String source = 'user',
  }) async {
    _ensureWritable();
    _database.recordMetadataMutation(
      workId: workId,
      source: source,
      action: () => _database.setWorkProperty(
        workId: workId,
        definitionId: definitionId,
        value: value,
        source: source,
      ),
    );
    await persistMetadataHistory();
    if (_usesPortableSidecars(workId)) await _writeMetadataSidecar(workId);
  }

  Future<void> _writePropertyDefinitions() => _writeSidecar(
    File(p.join(root.path, '_fundus', 'property-definitions.json')),
    jsonEncode({
      'format_version': 1,
      'definitions': [
        for (final definition in _database.listPropertyDefinitions())
          definition.toJson(),
      ],
      'deleted': _deletedPropertyDefinitions.toList(),
    }),
  );

  List<Map<String, Object?>> exportWorkProperties(
    String workId, {
    bool includeProtected = false,
  }) {
    final values = _database.loadWorkProperties(workId);
    return [
      for (final definition in _database.listPropertyDefinitions(
        includeProtected: includeProtected,
      ))
        if (values[definition.id] case final value?)
          {
            'definition': definition.toJson(),
            'value': value.value,
            'source': value.source,
            'updated_at': value.updatedAt?.toUtc().toIso8601String(),
          },
    ];
  }

  void importWorkProperties(String workId, Object? encoded) {
    if (encoded is! List || encoded.isEmpty) return;
    final existing = _database.loadWorkProperties(workId);
    for (final raw in encoded) {
      if (raw is! Map) continue;
      try {
        final definition = _adoptPropertyDefinition(raw['definition']);
        final value = raw['value'];
        if (definition == null ||
            value == null ||
            !WorkPropertyValue.fits(definition.valueType, value)) {
          continue;
        }
        if (existing[definition.id] != null) continue;
        _database.setWorkProperty(
          workId: workId,
          definitionId: definition.id,
          value: value,
          source: raw['source'] is String ? raw['source'] as String : 'sidecar',
        );
      } on Object catch (error) {
        lastSidecarError = error;
      }
    }
  }

  Future<void> _importPropertyDefinitions() async {
    final file = File(
      p.join(root.path, '_fundus', 'property-definitions.json'),
    );
    try {
      if (!await file.exists()) return;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map || decoded['definitions'] is! List) return;
      if (decoded['deleted'] is List) {
        _deletedPropertyDefinitions.addAll(
          (decoded['deleted'] as List).whereType<String>(),
        );
      }
      for (final raw in decoded['definitions'] as List) {
        _adoptPropertyDefinition(raw);
      }
    } on Object catch (error) {
      lastSidecarError = error;
    }
  }

  WorkPropertyDefinition? _adoptPropertyDefinition(Object? raw) {
    final definition = WorkPropertyDefinition.fromJson(raw);
    if (definition == null) return null;
    if (_deletedPropertyDefinitions.contains(definition.id)) return null;
    final existing = _database
        .listPropertyDefinitions()
        .where((d) => d.id == definition.id)
        .firstOrNull;
    // A copied sidecar may not silently change an existing field's type or
    // remove its protection. Keep its definition and validate the value.
    if (existing != null) return existing;
    return _database.savePropertyDefinition(
      id: definition.id,
      mediaKind: definition.mediaKind,
      name: definition.name,
      valueType: definition.valueType,
      options: definition.options,
      protected: definition.protected,
      position: definition.position,
    );
  }

  Future<LibraryWorkSummary> updateWorkMetadata({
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
    bool force = false,
  }) async {
    _ensureWritable();
    _database.recordMetadataMutation(
      workId: workId,
      source: source.name,
      action: () => _database.updateWorkMetadata(
        workId: workId,
        title: title,
        authors: authors,
        subtitle: subtitle,
        alternateTitles: alternateTitles,
        series: series,
        seriesSequence: seriesSequence,
        narrators: narrators,
        language: language,
        description: description,
        publisher: publisher,
        publishedYear: publishedYear,
        contentSensitivity: contentSensitivity,
        genres: genres,
        contentStyle: contentStyle,
        externalIds: externalIds,
        source: source,
        force: force,
      ),
    );
    // Neue Namen, neue Personen — sofern nicht eine echte Besetzung dasteht.
    _database.derivePeopleFromMetadata(workId: workId);
    await persistMetadataHistory();
    await _writeMetadataSidecar(workId);
    return workSummary(workId)!;
  }

  Future<void> resolveMetadataImportConflict(
    MetadataImportConflict conflict,
    Iterable<String> importedFields,
  ) async {
    _ensureWritable();
    final selected = importedFields.toSet();
    _database.recordMetadataMutation(
      workId: conflict.workId,
      source: conflict.source.name,
      action: () => _database.applyImportedMetadataFields(
        workId: conflict.workId,
        fields: {
          for (final field in conflict.fields)
            if (selected.contains(field.field))
              field.field: field.incomingValue,
        },
        source: conflict.source,
      ),
    );
    _database.derivePeopleFromMetadata(workId: conflict.workId);
    await persistMetadataHistory();
    await _writeMetadataSidecar(conflict.workId);
  }

  /// Takes over what a Plex server knew about the works in this vault.
  ///
  /// Works are found by their files' names and sizes, so it does not matter
  /// that Plex sees the same files under another path or on another
  /// machine. Fields somebody set by hand or matched online are not
  /// overwritten: they come back as conflicts to review, like a sidecar's.
  /// With [watchState], what was watched in Plex is marked as seen, and a
  /// position is taken only for a work Fundus has no position for yet.
  Future<PlexImportReport> importPlexLibrary(
    List<PlexItem> items, {
    bool watchState = true,
  }) async {
    _ensureWritable();
    final byId = {for (final item in items) item.id: item};
    String key(String filename, int size) =>
        '${filename.toLowerCase()}\u0000$size';
    final byFile = <String, PlexItem>{};
    for (final item in items) {
      for (final file in item.files) {
        byFile.putIfAbsent(key(file.filename, file.size), () => item);
      }
    }
    PlexItem? owner(PlexItem item) => switch (item.type) {
      PlexItem.episode => byId[byId[item.parentId]?.parentId],
      PlexItem.track => byId[item.parentId],
      _ => item,
    };
    final conflicts = <MetadataImportConflict>[];
    var matched = 0;
    var updated = 0;
    var watched = 0;
    for (final work in listWorks()) {
      if (work.sourceId != FundusDatabase.localSourceId) continue;
      final hits = [
        for (final file in contentFiles(work.id))
          if (byFile[key(file.filename, file.sizeBytes)] case final item?)
            (fileId: file.fileId, item: item),
      ];
      if (hits.isEmpty) continue;
      final described = owner(hits.first.item);
      if (described == null) continue;
      matched++;
      final artist = described.type == PlexItem.album
          ? byId[described.parentId]?.title
          : null;
      final incoming = <String, Object?>{
        if (described.title.isNotEmpty) 'title': described.title,
        'description': described.summary,
        'published_year': described.year,
        'genres': described.genres,
        'publisher': described.studio,
        if (described.type == PlexItem.movie && described.directors.isNotEmpty)
          'authors': described.directors,
        if (artist != null && artist.isNotEmpty) 'authors': [artist],
        if (described.originalTitle != null &&
            described.originalTitle != described.title)
          'alternate_titles': [described.originalTitle!],
      };
      final conflict = _metadataConflict(
        work,
        sourcePath: work.sourcePath,
        source: WorkMetadataSource.plex,
        incoming: incoming,
      );
      if (conflict != null) conflicts.add(conflict);
      final contested = {
        for (final field in conflict?.fields ?? const []) field.field,
      };
      final current = <String, Object?>{
        'title': work.title,
        'description': work.description,
        'published_year': work.publishedYear,
        'genres': work.genres,
        'publisher': work.publisher,
        'authors': work.authors,
        'alternate_titles': work.alternateTitles,
      };
      final fields = <String, Object?>{
        for (final entry in incoming.entries)
          if (!contested.contains(entry.key) &&
              !_metadataValueIsEmpty(entry.value) &&
              !_sameMetadataValue(current[entry.key], entry.value) &&
              _plexMayFill(work.metadataOrigins[entry.key]?.source))
            entry.key: entry.value,
        if (described.externalIds.isNotEmpty)
          'external_ids': described.externalIds,
      };
      if (fields.isNotEmpty) {
        _database.recordMetadataMutation(
          workId: work.id,
          source: WorkMetadataSource.plex.name,
          action: () => _database.applyImportedMetadataFields(
            workId: work.id,
            fields: fields,
            source: WorkMetadataSource.plex,
          ),
        );
        _database.derivePeopleFromMetadata(workId: work.id);
        await _writeMetadataSidecar(work.id);
        updated++;
      }
      if (watchState && _importPlexWatchState(work.id, hits)) watched++;
    }
    await persistMetadataHistory();
    return PlexImportReport(
      items: items.length,
      matchedWorks: matched,
      updatedWorks: updated,
      watchedWorks: watched,
      conflicts: conflicts,
    );
  }

  /// Plex fills what came from file names, tags or another import; never
  /// what a person decided.
  static bool _plexMayFill(WorkMetadataSource? origin) =>
      origin != WorkMetadataSource.user && origin != WorkMetadataSource.online;

  /// Seen files are marked; a position only where Fundus has none.
  bool _importPlexWatchState(
    String workId,
    List<({String fileId, PlexItem item})> hits,
  ) {
    var changed = false;
    final seen = finishedFiles(workId);
    for (final hit in hits) {
      if (hit.item.watched && !seen.contains(hit.fileId)) {
        setFileFinished(workId: workId, fileId: hit.fileId, finished: true);
        changed = true;
      }
    }
    if (loadProgress(workId) != null) return changed;
    // The latest thing that was being watched, else the latest finished.
    final candidates = [...hits]
      ..sort(
        (a, b) => (b.item.lastViewedAt ?? DateTime(0)).compareTo(
          a.item.lastViewedAt ?? DateTime(0),
        ),
      );
    final latest = candidates
        .where((hit) => hit.item.viewOffset != null || hit.item.watched)
        .firstOrNull;
    if (latest == null) return changed;
    saveMediaProgress(
      workId: workId,
      fileId: latest.fileId,
      position: MediaPosition(
        kind: MediaPositionKind.time,
        numericValue:
            (latest.item.viewOffset ?? Duration.zero).inMilliseconds / 1000,
        fileId: latest.fileId,
      ),
      finished: latest.item.watched && latest.item.viewOffset == null,
      deviceId: 'plex-import',
      deviceName: 'Plex',
      updatedAt: latest.item.lastViewedAt,
    );
    return true;
  }

  Future<LibraryWorkSummary> updateWorkKind({
    required String workId,
    required String kind,
    String? contentStyle,
    String? contentSensitivity,
  }) async {
    _ensureWritable();
    _database.recordMetadataMutation(
      workId: workId,
      source: 'user',
      action: () => _database.updateWorkKind(
        workId: workId,
        kind: kind,
        contentStyle: contentStyle,
        contentSensitivity: contentSensitivity,
      ),
    );
    await persistMetadataHistory();
    await _writeMetadataSidecar(workId);
    return workSummary(workId)!;
  }

  Future<LibraryWorkSummary> setWorkStatuses({
    required String workId,
    String? publicationStatus,
    String? personalStatus,
  }) async {
    _ensureWritable();
    _database.recordMetadataMutation(
      workId: workId,
      source: 'user',
      action: () => _database.setWorkStatuses(
        workId: workId,
        publicationStatus: publicationStatus,
        personalStatus: personalStatus,
      ),
    );
    await persistMetadataHistory();
    await _writeMetadataSidecar(workId);
    return workSummary(workId)!;
  }

  Future<WorkAnnotations> replaceWorkTags(
    String workId,
    Iterable<String> tags,
  ) async {
    _ensureWritable();
    _database.recordMetadataMutation(
      workId: workId,
      source: 'user',
      action: () => _database.replaceWorkTags(workId, tags),
    );
    await persistMetadataHistory();
    if (_usesPortableSidecars(workId)) {
      await _writeAnnotationSidecars(workId);
    }
    return loadAnnotations(workId);
  }

  Future<WorkAnnotations> saveWorkNote(
    String workId,
    String markdown, {
    String? id,
    DateTime? createdAt,
  }) async {
    _ensureWritable();
    final normalized = markdown.trim();
    if (normalized.isEmpty) return loadAnnotations(workId);
    _database.saveWorkNote(workId, normalized, id: id, updatedAt: createdAt);
    if (_usesPortableSidecars(workId)) {
      await _writeAnnotationSidecars(workId);
    }
    return loadAnnotations(workId);
  }

  Future<WorkAnnotations> addBookmark({
    required String workId,
    required String fileId,
    required Duration position,
    String? label,
    String? note,
  }) async {
    _ensureWritable();
    _database.addBookmark(
      workId: workId,
      fileId: fileId,
      position: position,
      label: label,
      note: note,
    );
    if (_usesPortableSidecars(workId)) {
      await _writeAnnotationSidecars(workId);
    }
    return loadAnnotations(workId);
  }

  Future<WorkAnnotations> addMediaBookmark({
    required String workId,
    String? id,
    DateTime? createdAt,
    required String fileId,
    required MediaPosition position,
    String? label,
    String? note,
  }) async {
    _ensureWritable();
    if (id != null && (!FundusId.isSafe(id) || !_database.canInsertMark(id))) {
      throw StateError('Die Marke wurde bereits geändert.');
    }
    _database.addMediaBookmark(
      workId: workId,
      id: id,
      createdAt: createdAt,
      fileId: fileId,
      mediaPosition: position,
      label: label,
      note: note,
    );
    if (_usesPortableSidecars(workId)) {
      await _writeAnnotationSidecars(workId);
    }
    return loadAnnotations(workId);
  }

  List<({String id, String text, DateTime deletedAt})> recoverableMarks(
    String workId,
  ) => _database.recoverableMarks(workId);
  Future<String> recoverMark(String workId, String id) async {
    _ensureWritable();
    final restored = _database.recoverMark(workId, id);
    if (_usesPortableSidecars(workId)) await _writeAnnotationSidecars(workId);
    return restored;
  }

  bool canInsertMark(String id) =>
      FundusId.isSafe(id) && _database.canInsertMark(id);

  Future<bool> resolveMarkConflict(
    MarkConflict conflict, {
    required bool keep,
  }) async {
    _ensureWritable();
    if (!FundusId.isSafe(conflict.id) ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(conflict.remoteVersion) ||
        !_database.resolveMarkConflict(conflict, keep: keep)) {
      return false;
    }
    if (_usesPortableSidecars(conflict.workId)) {
      await _writeAnnotationSidecars(conflict.workId);
    }
    return true;
  }

  Future<bool> applyMarkDeletion(
    String workId,
    String id,
    String version,
  ) async {
    _ensureWritable();
    if (!FundusId.isSafe(id) || !RegExp(r'^[0-9a-f]{64}$').hasMatch(version)) {
      return false;
    }
    if (!_database.applyMarkDeletion(workId, id, expected: version)) {
      return false;
    }
    if (_usesPortableSidecars(workId)) await _writeAnnotationSidecars(workId);
    return true;
  }

  Future<WorkAnnotations> deleteBookmark(
    String workId,
    String bookmarkId,
  ) async {
    _ensureWritable();
    _database.deleteBookmark(workId, bookmarkId);
    if (_usesPortableSidecars(workId)) {
      await _writeAnnotationSidecars(workId);
    }
    return loadAnnotations(workId);
  }

  Future<WorkAnnotations> addTextHighlight({
    required String workId,
    String? id,
    DateTime? createdAt,
    required String fileId,
    required MediaPosition position,
    required String quote,
    String color = '#FFF176',
    String? note,
  }) async {
    _ensureWritable();
    if (id != null && (!FundusId.isSafe(id) || !_database.canInsertMark(id))) {
      throw StateError('Die Marke wurde bereits geändert.');
    }
    if (quote.trim().isEmpty) return loadAnnotations(workId);
    _database.addTextHighlight(
      workId: workId,
      id: id,
      createdAt: createdAt,
      fileId: fileId,
      mediaPosition: position,
      quote: quote,
      color: color,
      note: note,
    );
    if (_usesPortableSidecars(workId)) {
      await _writeAnnotationSidecars(workId);
    }
    return loadAnnotations(workId);
  }

  Future<WorkAnnotations> deleteHighlight(
    String workId,
    String highlightId,
  ) async {
    _ensureWritable();
    _database.deleteHighlight(workId, highlightId);
    if (_usesPortableSidecars(workId)) {
      await _writeAnnotationSidecars(workId);
    }
    return loadAnnotations(workId);
  }

  /// Speichert eine persönliche Daumenbewertung. Sie ist absichtlich von
  /// Fortschritt und Quellenmetadaten getrennt und kann daher auch für ein
  /// einzelnes Kapitel/eine Folge geführt werden.
  Future<WorkAnnotations> setRating({
    required String workId,
    String? fileId,
    required int value,
    String? userId,
    DateTime? updatedAt,
  }) async {
    _ensureWritable();
    _database.setRating(
      workId: workId,
      fileId: fileId,
      value: value,
      userId: userId,
      updatedAt: updatedAt,
    );
    if (_usesPortableSidecars(workId)) await _writeAnnotationSidecars(workId);
    return loadAnnotations(workId);
  }

  Future<WorkAnnotations> deleteRating({
    required String workId,
    String? fileId,
    String? userId,
    DateTime? updatedAt,
  }) async {
    _ensureWritable();
    _database.deleteRating(
      workId: workId,
      fileId: fileId,
      userId: userId,
      updatedAt: updatedAt,
    );
    if (_usesPortableSidecars(workId)) await _writeAnnotationSidecars(workId);
    return loadAnnotations(workId);
  }

  /// Reads the vault and brings the index up to date.
  ///
  /// By default this is a *check*, not a re-read: every file is stated, and
  /// one whose size and time already match the index is never opened. Only
  /// the works something happened to are imported again. A library where
  /// nothing changed therefore costs one walk of the tree instead of reading
  /// headers out of every audio file, opening every EPUB and rewriting every
  /// row — which is the difference between seconds and the several minutes a
  /// full pass takes.
  ///
  /// [full] forces the old behaviour, for when the index itself is suspect.
  /// [subtree] limits the pass to one folder; deletions are then only judged
  /// inside it, because nothing outside it was looked at.
  Stream<LibraryIndexEvent> index({
    LibraryScanner? scanner,
    AbsImporter? importer,
    ScanCancellationToken? cancellationToken,
    bool full = false,
    String? subtree,
  }) async* {
    if (isReadOnly) {
      throw StateError('Die Bibliothek ist schreibgeschützt.');
    }
    final delta = !full && !await _folderAssignmentChanged();
    await _importPropertyDefinitions();
    final scope = subtree == null || subtree.trim().isEmpty
        ? null
        : p.posix.joinAll(MediaAreaMap.splitPath(subtree));
    final stamps = delta
        ? _database.indexedFileStamps()
        : const <String, ({int size, int modifiedAt})>{};
    final files = <ScannedFile>[];
    // Folders that refused to open, as paths relative to the vault.
    final unreadable = <String>[];
    // The walk goes to a worker unless a test hands in a scanner of its own.
    //
    // Stating ten thousand files on a network share takes minutes, and on
    // this isolate those are minutes in which nothing repaints and no button
    // answers. Nothing about the walk needs to be here: it is file system
    // work whose result is a plain list of records.
    if (scanner == null) {
      yield LibraryIndexEvent(phase: LibraryIndexPhase.scanning, fileCount: 0);
      await for (final batch in scanInBackground(
        root,
        known: delta ? stamps : const {},
        subtree: scope,
        cancellationToken: cancellationToken,
        ignoredPaths: configuration.excludedPaths.toSet(),
      )) {
        files.addAll(batch.files);
        for (final folder in batch.unreadable) {
          final relative = p.relative(folder, from: root.absolute.path);
          if (relative == '.' || relative.startsWith('..')) continue;
          unreadable.add(p.posix.joinAll(p.split(relative)));
        }
        if (cancellationToken?.isCancelled ?? false) {
          yield LibraryIndexEvent(
            phase: LibraryIndexPhase.cancelled,
            fileCount: files.length,
          );
          return;
        }
        yield LibraryIndexEvent(
          phase: LibraryIndexPhase.scanning,
          fileCount: files.length,
          currentPath: batch.files.lastOrNull?.relativePath,
        );
      }
    } else {
      await for (final event in scanner.scan(
        root,
        cancellationToken: cancellationToken,
        subtree: scope,
        isUnchanged: delta
            ? (path, size, modifiedAt) {
                final known = stamps[path];
                return known != null &&
                    known.size == size &&
                    known.modifiedAt == modifiedAt.millisecondsSinceEpoch;
              }
            : null,
      )) {
        if (event.kind == ScanEventKind.file) files.add(event.file!);
        if (event.kind == ScanEventKind.error &&
            event.file == null &&
            event.path != null) {
          final relative = p.relative(event.path!, from: root.absolute.path);
          if (relative != '.' && !relative.startsWith('..')) {
            unreadable.add(p.posix.joinAll(p.split(relative)));
          }
        }
        if (event.kind == ScanEventKind.cancelled) {
          yield LibraryIndexEvent(
            phase: LibraryIndexPhase.cancelled,
            fileCount: files.length,
          );
          return;
        }
        if (event.kind == ScanEventKind.file ||
            event.kind == ScanEventKind.started) {
          yield LibraryIndexEvent(
            phase: LibraryIndexPhase.scanning,
            fileCount: files.length,
            currentPath: event.file?.relativePath,
          );
        }
      }
    }

    final seenPaths = {for (final file in files) file.relativePath};
    final changedPaths = {
      for (final file in files)
        if (!file.unchanged) file.relativePath,
    };
    final changedMetadataDirectories = {
      for (final path in changedPaths)
        if (_isExternalMetadataPath(path)) p.posix.dirname(path),
    };
    final externalMetadataDirectories = {
      for (final file in files)
        if (_isExternalMetadataPath(file.relativePath))
          p.posix.dirname(file.relativePath),
    };
    final externalMetadataBootstrap = !await File(
      p.join(root.path, metadataDirectoryName, 'external-metadata-v1'),
    ).exists();
    // A file below a folder that would not open has not been judged at all.
    //
    // The sweep marks everything it did not meet as missing, and over a
    // network share a folder refuses to list now and then. One hiccup used to
    // strip a work of its cover — the file was still there, the walk simply
    // never got to look — and it stayed that way until the next full pass.
    bool judged(String path) =>
        !unreadable.any((folder) => path.startsWith('$folder/'));
    final vanished = [
      for (final path in stamps.keys)
        if (!seenPaths.contains(path) &&
            judged(path) &&
            (scope == null || path == scope || path.startsWith('$scope/')))
          path,
    ];
    // A work is imported again when one of its own files moved, or when
    // something below its folder is gone — a work that lost a chapter has to
    // be rewritten even though nothing it still holds changed.
    bool touched(String directory, Iterable<ScannedFile> members) {
      if (!delta) return true;
      if (members.any((file) => changedPaths.contains(file.relativePath))) {
        return true;
      }
      // Fero and Audiobookshelf sidecars are sources in their own right. A
      // changed YAML/JSON must refresh the work even when the EPUB/audio file
      // itself has the same timestamp as before.
      if (changedMetadataDirectories.contains(directory) ||
          changedMetadataDirectories.contains(p.posix.dirname(directory))) {
        return true;
      }
      if (externalMetadataBootstrap &&
          (externalMetadataDirectories.contains(directory) ||
              externalMetadataDirectories.contains(
                p.posix.dirname(directory),
              ))) {
        return true;
      }
      // A Fero sidecar is intentionally cheap to read. Revisit its document
      // on every normal scan so an existing novel receives newly exported
      // sources, tags, genres, and status even when the EPUB itself did not
      // change (older scans did not persist a sidecar revision).
      if (externalMetadataDirectories.contains(directory)) return true;
      if (vanished.isEmpty) return false;
      final prefix = directory == '.' ? '' : '$directory/';
      return vanished.any(
        (path) => path == directory || path.startsWith(prefix),
      );
    }

    final groupedCandidates =
        (importer ??
                AbsImporter(
                  mediaRootNames: configuration.rootsFor('audiobook'),
                  areas: MediaAreaMap(
                    configuration.mediaRoots,
                    sensitiveRoots: configuration.sensitiveRoots,
                  ),
                ))
            .group(files);
    final groupedDocumentCandidates = DocumentImporter(
      mediaRoots: configuration.mediaRoots,
      sensitiveRoots: configuration.sensitiveRoots,
    ).group(files);
    final rootCounts = scope != null
        ? const <String, int>{}
        : _countScannedFiles(
            files,
            (file) => p.posix.split(file.relativePath).firstOrNull ?? '(root)',
          );
    final extensionCounts = scope != null
        ? const <String, int>{}
        : _countScannedFiles(
            files,
            (file) => file.extension.isEmpty ? '(ohne Endung)' : file.extension,
          );
    final documentCandidates = <DocumentImportCandidate>[];
    final documentWorkIds = <String, String>{};
    final documentWritable = <String, bool>{};
    final metadataConflicts = <MetadataImportConflict>[];
    final existingByPath = {
      for (final work in _database.listWorks(includeMissing: true))
        work.sourcePath: work,
    };
    // Zwei Ordner können denselben Sidecar tragen, wenn jemand einen Werkordner
    // kopiert hat. Die Kennung gehört dann dem ersten; der zweite bekommt eine
    // eigene, statt dem ersten seine wegzunehmen.
    final claimedWorkIds = <String>{};
    for (final candidate in groupedDocumentCandidates) {
      if (!touched(candidate.directory, candidate.files)) continue;
      final withPublication = await _withEpubMetadata(candidate);
      final enriched = await _withMediaVaultMetadata(withPublication);
      documentCandidates.add(enriched);
      final existing = existingByPath[candidate.directory];
      final imported = enriched.mediaVaultMetadata;
      if (existing != null && imported != null) {
        final conflict = _metadataConflict(
          existing,
          sourcePath: candidate.directory,
          source: enriched.metadataSource,
          incoming: {
            ...imported.toDatabaseMetadata(),
            if (imported.title != null) 'title': imported.title,
            if (imported.publicationStatus != null)
              'publication_status': imported.publicationStatus,
          },
        );
        if (conflict != null) metadataConflicts.add(conflict);
      }
      final portable = await _portableWorkId(candidate.directory);
      documentWritable[candidate.directory] = portable.writable;
      if (portable.workId case final workId?) {
        if (claimedWorkIds.add(workId)) {
          documentWorkIds[candidate.directory] = workId;
        }
      }
    }
    final candidates = <AudiobookImportCandidate>[];
    final portableIdentities = <String, _PortableWorkIdentity>{};
    for (final grouped in groupedCandidates) {
      if (!touched(grouped.directory, [
        ...grouped.audioFiles,
        ...grouped.coverFiles,
      ])) {
        continue;
      }
      final portable = await _readPortableIdentity(grouped);
      portableIdentities[grouped.directory] = portable;
      final withAbsMetadata = await _withAbsMetadata(grouped);
      final existing = existingByPath[grouped.directory];
      final imported = withAbsMetadata.absMetadata;
      if (existing != null && imported != null) {
        final conflict = _metadataConflict(
          existing,
          sourcePath: grouped.directory,
          source: WorkMetadataSource.abs,
          incoming: {
            ...imported.toDatabaseMetadata(),
            if (imported.title != null) 'title': imported.title,
            if (imported.series != null) 'series': imported.series,
            if (imported.sequence != null) 'series_sequence': imported.sequence,
          },
        );
        if (conflict != null) metadataConflicts.add(conflict);
      }
      if (portable.identity case final identity?) {
        candidates.add(
          withAbsMetadata.copyWith(
            identity: identity,
            metadataSource: WorkMetadataSource.sidecar,
          ),
        );
      } else if (withAbsMetadata.absMetadata == null &&
          grouped.usesFallbackIdentity) {
        candidates.add(await _withEmbeddedIdentity(withAbsMetadata));
      } else {
        candidates.add(withAbsMetadata);
      }
    }
    yield LibraryIndexEvent(
      phase: LibraryIndexPhase.importing,
      fileCount: files.length,
      workCount: groupedCandidates.length + groupedDocumentCandidates.length,
      changedWorkCount: candidates.length + documentCandidates.length,
      changedFileCount: changedPaths.length + vanished.length,
    );
    final indexedDocuments =
        <({DocumentImportCandidate candidate, String workId})>[];
    final indexedCandidates = _database.transaction(() {
      final ids = delta ? _database.indexedFileIds() : <String, String>{};
      final indexed = <({AudiobookImportCandidate candidate, String workId})>[];
      for (final file in files) {
        if (delta && file.unchanged) continue;
        ids[file.relativePath] = _database.upsertFile(file);
      }
      _database.markUnseenFilesMissing(
        seenPaths,
        below: scope,
        spare: unreadable,
      );
      for (final candidate in candidates) {
        final portableId = portableIdentities[candidate.directory]?.workId;
        indexed.add((
          candidate: candidate,
          workId: _database.upsertAudiobookCandidate(
            candidate,
            ids,
            preferredWorkId:
                portableId ?? _database.findMovedAudiobookWorkId(candidate),
          ),
        ));
      }
      for (final candidate in documentCandidates) {
        indexedDocuments.add((
          candidate: candidate,
          workId: _database.upsertDocumentCandidate(
            candidate,
            ids,
            preferredWorkId: documentWorkIds[candidate.directory],
          ),
        ));
      }
      _database.markWorksWithoutAvailableContentMissing();
      return indexed;
    });
    for (final indexed in indexedDocuments) {
      await _cachePublicationCover(indexed.candidate, indexed.workId);
      await _importMediaVaultAnnotations(indexed.candidate, indexed.workId);
      await _importAnnotationSidecars(
        indexed.candidate.directory,
        indexed.workId,
      );
      try {
        await _importPortableProgressSidecar(indexed.workId);
      } on FileSystemException {
        // A stale or unavailable progress sidecar must not hide a work.
      } on FormatException {
        // Invalid portable progress is ignored until it is repaired.
      }
      // Auch Dokumente und Comics legen ihre Kennung neben die Medien. Vorher
      // tat das nur der Hörbuchpfad, und ohne diese Datei gibt es beim
      // nächsten Aufbau nichts zurückzulesen: die Kennung wäre eine neue, und
      // der Abgleich mit anderen Geräten träfe ein Werk, das es dort nicht
      // gibt.
      if (documentWritable[indexed.candidate.directory] ?? false) {
        await _writeMetadataSidecar(indexed.workId);
      }
    }
    for (final indexed in indexedCandidates) {
      try {
        await _importLanguage(indexed.candidate, indexed.workId);
      } on FileSystemException {
        // A broken metadata source must not hide the complete library.
      } on YamlException {
        // The user can repair malformed language metadata and scan again.
      } on FormatException {
        // Invalid source JSON is ignored until repaired.
      }
      try {
        await _importAnnotationSidecars(
          indexed.candidate.directory,
          indexed.workId,
        );
      } on FileSystemException {
        // A broken sidecar must not make the complete library unavailable.
      } on YamlException {
        // The user can repair malformed portable metadata and scan again.
      }
      try {
        await _importPortableProgressSidecar(indexed.workId);
      } on FileSystemException {
        // A stale or unavailable progress sidecar must not hide a work.
      } on FormatException {
        // Invalid portable progress is ignored until it is repaired.
      }
      await _importAbsTags(indexed.candidate, indexed.workId);
      await _cacheEmbeddedCover(indexed.candidate, indexed.workId);
      if (portableIdentities[indexed.candidate.directory]?.writable ?? false) {
        await _writeMetadataSidecar(indexed.workId);
      }
    }
    if (scope == null) await _rememberFolderAssignment();
    if (scope == null && externalMetadataBootstrap) {
      try {
        await File(
          p.join(root.path, metadataDirectoryName, 'external-metadata-v1'),
        ).writeAsString('${DateTime.now().toUtc().toIso8601String()}\n');
      } on FileSystemException {
        // A read-only or temporarily unavailable share may retry next time.
      }
    }
    // Erst jetzt, wenn alle Metadaten stehen: aus „Karl May" im Dateinamen
    // wird eine Person mit eigener Seite, statt einer Zeichenkette, die nur
    // aussieht wie eine.
    _database.derivePeopleFromMetadata();
    await refreshContentUpdates();
    yield LibraryIndexEvent(
      phase: LibraryIndexPhase.completed,
      fileCount: files.length,
      unreadableFolders: List.unmodifiable(unreadable),
      workCount: groupedCandidates.length + groupedDocumentCandidates.length,
      changedWorkCount: candidates.length + documentCandidates.length,
      changedFileCount: changedPaths.length + vanished.length,
      rootCounts: rootCounts,
      extensionCounts: extensionCounts,
      metadataConflicts: metadataConflicts,
    );
  }

  MetadataImportConflict? _metadataConflict(
    LibraryWorkSummary current, {
    required String sourcePath,
    required WorkMetadataSource source,
    required Map<String, Object?> incoming,
  }) {
    final currentValues = <String, Object?>{
      'title': current.title,
      'author': current.author,
      'authors': current.authors,
      'subtitle': current.subtitle,
      'alternate_titles': current.alternateTitles,
      'series': current.series,
      'series_sequence': current.seriesSequence,
      'language': current.language,
      'description': current.description,
      'publisher': current.publisher,
      'published_year': current.publishedYear,
      'genres': current.genres,
      'publication_status': current.publicationStatus,
    };
    final fields = <MetadataFieldConflict>[];
    for (final entry in incoming.entries) {
      if (entry.key == 'author' && incoming['authors'] is Iterable) continue;
      final value = entry.value;
      if (_metadataValueIsEmpty(value)) continue;
      final previous = currentValues[entry.key];
      if (_metadataValueIsEmpty(previous) ||
          _sameMetadataValue(previous, value)) {
        continue;
      }
      final origin = current.metadataOrigins[entry.key]?.source;
      // Filename, embedded tags and older imports are improved automatically.
      // A manual correction or online match is a decision and must be shown.
      if (entry.key != 'publication_status' &&
          origin != WorkMetadataSource.user &&
          origin != WorkMetadataSource.online) {
        continue;
      }
      fields.add(
        MetadataFieldConflict(
          field: entry.key,
          currentValue: previous,
          incomingValue: value,
        ),
      );
    }
    return fields.isEmpty
        ? null
        : MetadataImportConflict(
            workId: current.id,
            workTitle: current.title,
            sourcePath: sourcePath,
            source: source,
            fields: fields,
          );
  }

  static bool _metadataValueIsEmpty(Object? value) =>
      value == null ||
      value is String && value.trim().isEmpty ||
      value is Iterable && value.isEmpty;

  static bool _sameMetadataValue(Object? left, Object? right) {
    if (left is Iterable && right is Iterable) {
      final a = left.map((value) => '$value'.trim()).toSet();
      final b = right.map((value) => '$value'.trim()).toSet();
      return a.length == b.length && a.containsAll(b);
    }
    return left == right;
  }

  static Map<String, int> _countScannedFiles(
    Iterable<ScannedFile> files,
    String Function(ScannedFile file) keyFor,
  ) {
    final counts = <String, int>{};
    for (final file in files) {
      final key = keyFor(file);
      counts[key] = (counts[key] ?? 0) + 1;
    }
    final entries = counts.entries.toList()
      ..sort((left, right) => right.value.compareTo(left.value));
    return {for (final entry in entries) entry.key: entry.value};
  }

  static bool _isExternalMetadataPath(String path) {
    final name = p.posix.basename(path).toLowerCase();
    return name == 'metadata.json' ||
        name == 'fero.info.json' ||
        name.endsWith('.mediavault.yaml') ||
        name.endsWith('.mediavault.json');
  }

  Future<DocumentImportCandidate> _withEpubMetadata(
    DocumentImportCandidate candidate,
  ) async {
    if (candidate.kind != 'ebook' && candidate.kind != 'webnovel') {
      return candidate;
    }
    final source = candidate.files
        .where((file) => file.extension.toLowerCase() == 'epub')
        .firstOrNull;
    if (source == null) return candidate;
    try {
      final publication = await const EpubPackageAdapter().openFile(
        source.absolutePath,
      );
      return candidate.copyWith(
        title: normalizeDocumentWorkTitle(candidate.kind, publication.title),
        metadata: {
          ...candidate.metadata,
          if (publication.authors.isNotEmpty)
            'author': publication.authors.join(', '),
          if (publication.authors.isNotEmpty) 'authors': publication.authors,
          if (publication.languages.isNotEmpty)
            'language': publication.languages.first,
          'description': ?publication.description,
          if (publication.subjects.isNotEmpty) 'genres': publication.subjects,
          if (publication.publishers.isNotEmpty)
            'publisher': publication.publishers.join(', '),
        },
        embeddedCoverBytes: candidate.coverFile == null
            ? publication.coverBytes
            : null,
        embeddedCoverMimeType: candidate.coverFile == null
            ? publication.coverMimeType
            : null,
      );
    } on FileSystemException {
      return candidate;
    } on EpubPackageException {
      return candidate;
    }
  }

  /// Reads Fero's `*.mediavault.yaml` or `*.mediavault.json` without changing
  /// that source file.
  /// If a folder contains several old sidecars, the one matching a content
  /// filename wins; otherwise the first regular sidecar is used.
  Future<DocumentImportCandidate> _withMediaVaultMetadata(
    DocumentImportCandidate candidate,
  ) async {
    final directory = _portableWorkDirectory(candidate.directory);
    try {
      if (!await directory.exists()) return candidate;
      final files = await directory
          .list(followLinks: false)
          .where((entity) => entity is File)
          .cast<File>()
          .where((file) => !p.basename(file.path).startsWith('._'))
          .toList();
      if (files.isEmpty) return candidate;
      final stems = {
        for (final file in candidate.contentFiles)
          p.basenameWithoutExtension(file.filename).toLowerCase(),
      };
      final found =
          await _feroSidecar(files, stems) ??
          await _foreignSidecar(candidate, directory, files, stems);
      if (found == null) return candidate;
      final metadata = found.metadata;
      final wantedCover = metadata.coverPath?.replaceAll('\\', '/');
      final selectedCover = wantedCover == null
          ? null
          : candidate.files
                .where(
                  (file) =>
                      file.relativePath == wantedCover ||
                      file.filename.toLowerCase() ==
                          p.posix.basename(wantedCover).toLowerCase(),
                )
                .firstOrNull;
      return candidate.copyWith(
        title: metadata.title ?? candidate.title,
        metadata: {...candidate.metadata, ...metadata.toDatabaseMetadata()},
        coverFile: selectedCover,
        metadataSource: found.source,
        mediaVaultMetadata: metadata,
      );
    } on FileSystemException {
      return candidate;
    } on YamlException {
      return candidate;
    }
  }

  /// A Fero/MediaVault export, preferring the one named after a content file.
  Future<({MediaVaultMetadata metadata, WorkMetadataSource source})?>
  _feroSidecar(List<File> files, Set<String> stems) async {
    final fero = files.where((file) {
      final name = p.basename(file.path).toLowerCase();
      return name == 'metadata.json' ||
          name == 'fero.info.json' ||
          name.endsWith('.mediavault.yaml') ||
          name.endsWith('.mediavault.json');
    }).toList();
    if (fero.isEmpty) return null;
    File selected = fero.first;
    for (final file in fero) {
      final name = p.basename(file.path).toLowerCase();
      final suffix = name == 'metadata.json' || name == 'fero.info.json'
          ? name
          : name.endsWith('.mediavault.json')
          ? '.mediavault.json'
          : '.mediavault.yaml';
      final stem = suffix == 'metadata.json' || suffix == 'fero.info.json'
          ? ''
          : name.substring(0, name.length - suffix.length);
      if (stem.isNotEmpty && stems.contains(stem)) {
        selected = file;
        break;
      }
    }
    final metadata = await const MediaVaultMetadataReader().read(selected);
    return metadata == null
        ? null
        : (metadata: metadata, source: WorkMetadataSource.fero);
  }

  /// What Kodi, Jellyfin, Emby or Calibre left in the work's folder.
  ///
  /// Folder-wide names (`movie.nfo`, `tvshow.nfo`, `metadata.opf`) count
  /// only for a work that is a folder: beside a loose file directly in a
  /// media root they would describe every other loose file too.
  Future<({MediaVaultMetadata metadata, WorkMetadataSource source})?>
  _foreignSidecar(
    DocumentImportCandidate candidate,
    Directory directory,
    List<File> files,
    Set<String> stems,
  ) async {
    final folder = !FileSystemEntity.isFileSync(
      _safeWorkDirectory(candidate.directory).path,
    );
    File? named(String name) => files
        .where((file) => p.basename(file.path).toLowerCase() == name)
        .firstOrNull;
    switch (candidate.kind) {
      case 'movie' || 'tv' || 'anime':
        final episodic = candidate.kind != 'movie' && stems.length > 1;
        final byStem = episodic
            ? null
            : files.where((file) {
                final name = p.basename(file.path).toLowerCase();
                return name.endsWith('.nfo') &&
                    stems.contains(name.substring(0, name.length - 4));
              }).firstOrNull;
        final file =
            byStem ??
            (folder
                ? (candidate.kind == 'movie'
                      ? named('movie.nfo')
                      : named('tvshow.nfo'))
                : null);
        if (file == null) return null;
        final metadata = await const NfoMetadataReader().read(file);
        return metadata == null
            ? null
            : (metadata: metadata, source: WorkMetadataSource.nfo);
      case 'book' ||
          'ebook' ||
          'webnovel' ||
          'light_novel' ||
          'novel' ||
          'manga' ||
          'comic':
        final file = folder ? named('metadata.opf') : null;
        if (file == null) return null;
        final metadata = await const CalibreOpfReader().read(file);
        return metadata == null
            ? null
            : (metadata: metadata, source: WorkMetadataSource.calibre);
    }
    return null;
  }

  Future<void> _importMediaVaultAnnotations(
    DocumentImportCandidate candidate,
    String workId,
  ) async {
    final metadata = candidate.mediaVaultMetadata;
    if (metadata == null) return;
    final annotations = loadAnnotations(workId);
    final mergedTags = {...annotations.tags, ...metadata.tags};
    if (!_sameStrings(annotations.tags, mergedTags)) {
      _database.replaceWorkTags(workId, mergedTags);
    }
    final note = metadata.notes?.trim();
    if (note != null &&
        note.isNotEmpty &&
        !annotations.notes.any((entry) => entry.markdown.trim() == note)) {
      _database.saveWorkNote(workId, note);
    }
    final status = metadata.publicationStatus;
    final summary = _database.workSummary(workId);
    if (status != null &&
        summary != null &&
        summary.publicationStatus == 'unknown') {
      _database.setWorkStatuses(workId: workId, publicationStatus: status);
    }
    final rating = metadata.externalRating;
    if (rating != null) {
      // Each manager rates on its own scale, so each gets its own column.
      final ratingName = switch (candidate.metadataSource) {
        WorkMetadataSource.nfo => 'NFO-Wertung',
        WorkMetadataSource.calibre => 'Calibre-Wertung',
        _ => 'Fero-Wertung',
      };
      final existing = _database
          .listPropertyDefinitions(mediaKind: candidate.kind)
          .where(
            (definition) =>
                definition.name.toLowerCase() == ratingName.toLowerCase() &&
                definition.valueType == PropertyValueType.number,
          )
          .firstOrNull;
      final definition =
          existing ??
          _database.savePropertyDefinition(
            mediaKind: candidate.kind,
            name: ratingName,
            valueType: PropertyValueType.number,
          );
      _database.setWorkProperty(
        workId: workId,
        definitionId: definition.id,
        value: rating,
        source: candidate.metadataSource.name,
      );
    }
  }

  static bool _sameStrings(Iterable<String> left, Iterable<String> right) {
    final a = left.toSet();
    final b = right.toSet();
    return a.length == b.length && a.containsAll(b);
  }

  Future<void> _cachePublicationCover(
    DocumentImportCandidate candidate,
    String workId,
  ) async {
    if (candidate.coverFile != null) return;
    final bytes = candidate.embeddedCoverBytes;
    if (bytes == null || bytes.isEmpty) return;
    final extension = switch (candidate.embeddedCoverMimeType?.toLowerCase()) {
      'image/png' => 'png',
      'image/webp' => 'webp',
      'image/jpeg' || 'image/jpg' => 'jpg',
      _ => null,
    };
    if (extension == null) return;
    final coverDirectory = Directory(
      p.join(root.path, metadataDirectoryName, 'covers'),
    );
    try {
      await coverDirectory.create(recursive: true);
      final filename = '$workId.$extension';
      await File(
        p.join(coverDirectory.path, filename),
      ).writeAsBytes(bytes, flush: true);
      _database.setGeneratedCoverPath(
        workId,
        p.posix.join(metadataDirectoryName, 'covers', filename),
      );
    } on FileSystemException {
      // Metadata remains usable when an embedded cover cannot be cached.
    }
  }

  Future<AudiobookImportCandidate> _withAbsMetadata(
    AudiobookImportCandidate candidate,
  ) async {
    try {
      final metadata = await const AbsMetadataReader().read(
        File(
          p.join(_safeWorkDirectory(candidate.directory).path, 'metadata.json'),
        ),
      );
      if (metadata == null) return candidate;
      return candidate.copyWith(
        absMetadata: metadata,
        metadataSource: WorkMetadataSource.abs,
        identity: AbsBookIdentity(
          author: metadata.author ?? candidate.identity.author,
          title: metadata.title ?? candidate.identity.title,
          series: metadata.series ?? candidate.identity.series,
          sequence: metadata.sequence ?? candidate.identity.sequence,
        ),
      );
    } on FileSystemException {
      return candidate;
    } on FormatException {
      return candidate;
    }
  }

  Future<void> _importAbsTags(
    AudiobookImportCandidate candidate,
    String workId,
  ) async {
    final metadata = candidate.absMetadata;
    if (metadata == null) return;
    final existing = loadAnnotations(workId);
    final tags = {...metadata.tags, ...metadata.genres};
    if (tags.isEmpty) return;
    final merged = {...existing.tags, ...tags};
    if (!_sameStrings(existing.tags, merged)) {
      _database.replaceWorkTags(workId, merged);
    }
  }

  Future<AudiobookImportCandidate> _withEmbeddedIdentity(
    AudiobookImportCandidate candidate,
  ) async {
    if (candidate.audioFiles.isEmpty) return candidate;
    try {
      final metadata = await const EmbeddedCoverExtractor().extractMetadata(
        File(candidate.audioFiles.first.absolutePath),
      );
      if (metadata.isEmpty) return candidate;
      final title = candidate.audioFiles.length > 1
          ? metadata.album ?? candidate.identity.title
          : metadata.title ?? metadata.album ?? candidate.identity.title;
      return candidate.copyWith(
        metadataSource: WorkMetadataSource.embedded,
        identity: AbsBookIdentity(
          author:
              metadata.albumArtist ??
              metadata.author ??
              candidate.identity.author,
          title: title,
          series: metadata.series ?? candidate.identity.series,
          sequence: metadata.part ?? candidate.identity.sequence,
        ),
      );
    } on FileSystemException {
      return candidate;
    } on FormatException {
      return candidate;
    }
  }

  /// Ob der Katalog dieser Bibliothek noch antwortet.
  bool get isUsable => _database.isUsable;

  /// Used by application lifecycle transitions before releasing a vault.
  Future<void> shutdown() async {
    await _contentUpdateOperations;
    await _publicationReadQueue;
    await flushSidecarWrites();
    close();
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _database.close();
  }

  void _ensureWritable() {
    if (isReadOnly) {
      throw StateError('Die Bibliothek ist schreibgeschützt.');
    }
  }

  /// Turns the stored, vault-relative picture paths into absolute ones.
  ///
  /// A path that climbs out of the vault is dropped rather than followed: the
  /// catalogue is data, and data does not get to name a file on the rest of
  /// the disk.
  LibraryWorkSummary _withAbsoluteCoverPath(LibraryWorkSummary work) {
    if (work.coverPath == null && work.backdropPath == null) return work;
    return work.withPictures(
      coverPath: _insideVault(work.coverPath),
      backdropPath: _insideVault(work.backdropPath),
    );
  }

  String? _insideVault(String? relative) {
    if (relative == null) return null;
    final absolute = p.normalize(p.join(root.path, relative));
    return p.isWithin(root.path, absolute) ? absolute : null;
  }

  Future<void> _cacheEmbeddedCover(
    AudiobookImportCandidate candidate,
    String workId,
  ) async {
    final coverDirectory = Directory(
      p.join(root.path, metadataDirectoryName, 'covers'),
    );
    if (candidate.coverFiles.isNotEmpty) {
      final source = candidate.coverFiles.first;
      final extension = source.extension == 'png' ? 'png' : 'jpg';
      try {
        await coverDirectory.create(recursive: true);
        final filename = '$workId.$extension';
        await File(
          source.absolutePath,
        ).copy(p.join(coverDirectory.path, filename));
        _database.setGeneratedCoverPath(
          workId,
          p.posix.join(metadataDirectoryName, 'covers', filename),
        );
        return;
      } on FileSystemException {
        // An unreadable external cover can still fall back to embedded artwork.
      }
    }
    for (final extension in const ['jpg', 'png']) {
      final existing = File(p.join(coverDirectory.path, '$workId.$extension'));
      if (await existing.exists()) {
        _database.setGeneratedCoverPath(
          workId,
          p.posix.join(metadataDirectoryName, 'covers', '$workId.$extension'),
        );
        return;
      }
    }

    const extractor = EmbeddedCoverExtractor();
    for (final audio in candidate.audioFiles) {
      try {
        final cover = await extractor.extract(File(audio.absolutePath));
        if (cover == null) continue;
        await coverDirectory.create(recursive: true);
        final filename = '$workId.${cover.extension}';
        await File(
          p.join(coverDirectory.path, filename),
        ).writeAsBytes(cover.bytes, flush: true);
        _database.setGeneratedCoverPath(
          workId,
          p.posix.join(metadataDirectoryName, 'covers', filename),
        );
        return;
      } on FileSystemException {
        // A single unreadable media file must not abort the complete scan.
      } on FormatException {
        // Invalid embedded metadata falls back to the placeholder artwork.
      }
    }
    _database.setGeneratedCoverPath(workId, null);
  }

  Future<void> _writeAnnotationSidecars(String workId) async {
    final sourcePath = _database.workSourcePath(workId);
    if (sourcePath == null) return;
    final sidecarDirectory = _personalDirectory(sourcePath);
    await sidecarDirectory.create(recursive: true);
    final annotations = loadAnnotations(workId);
    await File(
      p.join(sidecarDirectory.path, 'notes.md'),
    ).writeAsString(_serializeNotes(annotations.notes), flush: true);
    await _writeMetadataSidecar(workId);
    final tracksById = {
      for (final track in playbackTracks(workId))
        track.fileId: track.relativePath,
    };
    await File(p.join(sidecarDirectory.path, 'bookmarks.yaml')).writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'format_version': 2,
        'bookmarks': [
          for (final bookmark in annotations.bookmarks)
            {
              'id': bookmark.id,
              'file_path': tracksById[bookmark.fileId],
              'position': bookmark.mediaPosition.toJson(),
              if (bookmark.mediaPosition.kind == MediaPositionKind.time)
                'position_ms': bookmark.position.inMilliseconds,
              'label': bookmark.label,
              'note': bookmark.note,
              'created_at': bookmark.createdAt.toUtc().toIso8601String(),
            },
        ],
        'highlights': [
          for (final highlight in annotations.highlights)
            {
              'id': highlight.id,
              'file_path': tracksById[highlight.fileId],
              'position': highlight.mediaPosition.toJson(),
              'quote': highlight.quote,
              'color': highlight.color,
              'note': highlight.note,
              'created_at': highlight.createdAt.toUtc().toIso8601String(),
            },
        ],
      }),
      flush: true,
    );
  }

  /// Die Kennung, die dieses Werk beim letzten Mal hatte.
  ///
  /// Sie steht im portablen Sidecar neben den Medien und ist der einzige
  /// Grund, warum ein neu aufgebauter Katalog dieselben Werke meint wie der
  /// alte — und damit den Lesestand, die Lesezeichen und die Notizen behält,
  /// die alle über `work_id` hängen.
  ///
  /// [_readPortableIdentity] tut dasselbe für Hörbücher, prüft dabei aber
  /// zusätzlich `base_kind` und baut eine Autor/Titel-Identität. Für ein
  /// Dokument ist beides nicht zu holen: es gibt keine Ordnerkonvention, aus
  /// der sich Autor und Reihe ergäben. Gesucht wird deshalb nur die Kennung.
  ///
  /// Gelesen wird über [_workSidecarDirectory], damit beide Ablageformen
  /// gefunden werden: ein Ordnerwerk legt seinen Sidecar unter
  /// `<Werk>/_fundus/`, ein Einzeldateiwerk unter
  /// `<Eltern>/_fundus/files/<Dateiname>/`.
  Future<({String? workId, bool writable})> _portableWorkId(
    String sourcePath,
  ) async {
    final file = File(
      p.join(_workSidecarDirectory(sourcePath).path, 'meta.yaml'),
    );
    try {
      if (!await file.exists()) return (workId: null, writable: true);
      final value = loadYaml(await file.readAsString());
      // Etwas liegt da, aber es ist nicht zu lesen. Darüberzuschreiben hieße,
      // fremde Angaben wegzuwerfen, die vielleicht nur eine Fassung neuer sind.
      if (value is! Map) return (workId: null, writable: false);
      final workId = value['work_id'];
      // Nur eine wohlgeformte Kennung: was im Sidecar steht, hat jemand
      // geschrieben, und eine Datei neben den Medien ist keine Quelle, der man
      // beliebige Zeichenketten als Primärschlüssel abnimmt.
      return (
        workId: workId is String && _uuidPattern.hasMatch(workId)
            ? workId
            : null,
        writable: true,
      );
    } on FileSystemException {
      return (workId: null, writable: false);
    } on YamlException {
      return (workId: null, writable: false);
    }
  }

  Future<_PortableWorkIdentity> _readPortableIdentity(
    AudiobookImportCandidate candidate,
  ) async {
    final file = File(
      p.joinAll([
        root.path,
        ...p.posix.split(candidate.directory),
        '_fundus',
        'meta.yaml',
      ]),
    );
    if (!await file.exists()) {
      return const _PortableWorkIdentity(writable: true);
    }
    try {
      final value = loadYaml(await file.readAsString());
      if (value is! Map) {
        return const _PortableWorkIdentity(writable: false);
      }
      final baseKind = value['base_kind'];
      if (baseKind != null && baseKind != 'audiobook') {
        return const _PortableWorkIdentity(writable: false);
      }
      final workId = value['work_id'];
      if (workId != null &&
          (workId is! String || !_uuidPattern.hasMatch(workId))) {
        return const _PortableWorkIdentity(writable: false);
      }
      final title = value['title'];
      final author = value['author'];
      final series = value['series'];
      final sequence = value['series_sequence'];
      final identity =
          title is String &&
              title.trim().isNotEmpty &&
              author is String &&
              author.trim().isNotEmpty
          ? AbsBookIdentity(
              title: title.trim(),
              author: author.trim(),
              series: series is String && series.trim().isNotEmpty
                  ? series.trim()
                  : null,
              sequence: sequence is num ? sequence.toDouble() : null,
            )
          : null;
      return _PortableWorkIdentity(
        workId: workId as String?,
        writable: true,
        identity: identity,
      );
    } on FileSystemException {
      return const _PortableWorkIdentity(writable: false);
    } on YamlException {
      return const _PortableWorkIdentity(writable: false);
    }
  }

  /// Imports the last deliberate checkpoint written beside a work.
  ///
  /// The file stores a vault-relative path instead of a local file id. That
  /// keeps a position valid after an index rebuild or an app reinstall, while
  /// still allowing the normal device-specific progress conflict handling to
  /// remain in the database.
  Future<void> _importPortableProgressSidecar(String workId) async {
    final sourcePath = _database.workSourcePath(workId);
    if (sourcePath == null) return;
    final file = File(
      p.join(_personalDirectory(sourcePath).path, 'progress.json'),
    );
    if (!await file.exists()) return;
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map) throw const FormatException('Ungültiger Fortschritt.');
    if (decoded['format_version'] != 1 && decoded['format_version'] != 2) {
      throw const FormatException('Nicht unterstützte Fortschrittsversion.');
    }
    final path = decoded['file_path'];
    final rawPosition = decoded['position'];
    final updatedAt = DateTime.tryParse(
      decoded['updated_at']?.toString() ?? '',
    );
    if (path is! String ||
        path.trim().isEmpty ||
        rawPosition is! Map ||
        updatedAt == null) {
      throw const FormatException('Unvollständiger Fortschritt.');
    }
    if (updatedAt.isAfter(
      DateTime.now().toUtc().add(const Duration(minutes: 1)),
    )) {
      return;
    }
    final tracks = playbackTracks(workId);
    final workFile = decoded['work_file_path'];
    final track =
        tracks
            .where(
              (item) =>
                  item.relativePath == path ||
                  workFile is String &&
                      p.posix.relative(item.relativePath, from: sourcePath) ==
                          workFile,
            )
            .firstOrNull ??
        (decoded['format_version'] == 1
            ? tracks
                  .where(
                    (item) =>
                        p.posix.basename(item.relativePath) ==
                        p.posix.basename(path),
                  )
                  .singleOrNull
            : null);
    if (track == null) return;
    final stored = loadProgress(workId);
    if (stored != null && !updatedAt.isAfter(stored.updatedAt)) return;
    final position = MediaPosition.fromJson(
      Map<String, Object?>.from(rawPosition.cast<Object?, Object?>()),
    ).withFileId(track.fileId);
    _database.saveMediaProgress(
      workId: workId,
      fileId: track.fileId,
      position: position,
      finished: decoded['finished'] == true,
      deviceId: decoded['device_id']?.toString() ?? 'portable-vault',
      deviceName: decoded['device_name']?.toString() ?? 'Vault',
      operationId:
          'portable:$profileId:$workId:${updatedAt.toUtc().millisecondsSinceEpoch}',
      updatedAt: updatedAt,
      checkpoint: true,
    );
  }

  Future<void> _writeMetadataSidecar(String workId) async {
    if (!_usesPortableSidecars(workId)) return;
    final sourcePath = _database.workSourcePath(workId);
    if (sourcePath == null) return;
    final directory = _workSidecarDirectory(sourcePath);
    final annotations = loadAnnotations(workId);
    // Ein einzelnes Werk, nicht der ganze Katalog: dieser Schreiber läuft
    // während des Scans einmal je indexiertem Werk, und `listWorks()` las
    // dafür jedes Mal die vollständige Bibliothek. `includeMissing` ist hier
    // richtig — ein vorübergehend nicht erreichbares Werk soll seine
    // Metadaten behalten.
    final work = workSummary(workId);
    if (work == null) return;
    final cover = _database.metadataCoverDescriptor(workId);
    final images = _database.metadataFieldStates(workId)!;
    final generated = _database.metadataImageProof(
      workId,
      'generated',
      cover.generatedPath,
    );
    await _writeSidecar(
      File(p.join(directory.path, 'meta.yaml')),
      '${const JsonEncoder.withIndent('  ').convert({
        'format_version': 5,
        'work_id': workId,
        'base_kind': work.kind,
        'custom_type': null,
        'title': work.title,
        'author': work.author,
        'authors': work.authors,
        'subtitle': work.subtitle,
        'alternate_titles': work.alternateTitles,
        'series': work.series,
        'series_sequence': work.seriesSequence,
        'narrators': work.narrators,
        'language': work.language,
        'description': work.description,
        'publisher': work.publisher,
        'published_year': work.publishedYear,
        'content_sensitivity': work.contentSensitivity,
        'content_style': work.contentStyle,
        'publication_status': work.publicationStatus,
        'personal_status': work.personalStatus,
        'genres': work.genres,
        // Ab Fassung 4 reisen die externen Kennungen mit. Vorher lebten sie
        // nur in `index.db`, und eine neu angelegte Bibliothek über denselben
        // Medien verlor sie — samt der einzigen Möglichkeit, dasselbe Werk
        // später zweifelsfrei wiederzuerkennen.
        'external_ids': work.externalIds,
        'field_sources': {
          for (final entry in work.metadataOrigins.entries) entry.key: {'source': entry.value.source.name, 'updated_at': entry.value.updatedAt.toUtc().toIso8601String()},
        },
        'tags': annotations.tags,
        'properties': exportWorkProperties(workId, includeProtected: true),
        'images': {'prefer_generated': cover.prefersGenerated, 'cover': images['cover']!.toJson(), 'generated': generated?.toJson(), 'backdrop': images['backdrop']!.toJson()},
      })}\n',
    );
  }

  Future<void> _restoreSidecarImages(String workId, Object? raw) async {
    if (raw is! Map || raw['prefer_generated'] is! bool) {
      throw const FormatException('Bildauswahl im Werk-Sidecar ist ungültig.');
    }
    final store = MetadataImageStore(root);
    MetadataFieldState? readState(Object? value) =>
        value == null ? null : MetadataFieldState.fromJson(value);
    final cover = readState(raw['cover']);
    final generated = readState(raw['generated']);
    final backdrop = readState(raw['backdrop']);
    for (final state in [cover, generated, backdrop]) {
      if (state == null || !state.present) continue;
      final version = MetadataImageVersion.inState(state.value);
      if (version == null) {
        // Older unversioned folder pictures need no managed copy to recover.
        if (state.value is Map &&
            (state.value as Map).containsKey('unversioned_path')) {
          continue;
        }
        throw const FormatException(
          'Bildversion im Werk-Sidecar ist ungültig.',
        );
      }
      await store.verify(version);
    }
    final current = _database.metadataCoverDescriptor(workId);
    if (_database.metadataImageProof(workId, 'cover', current.path) == null) {
      final generatedVersion = MetadataImageVersion.inState(generated?.value);
      if (generatedVersion != null && current.generatedPath == null) {
        _database.setGeneratedCoverPath(workId, generatedVersion.path);
        _database.setMetadataImageProof(
          workId: workId,
          role: 'generated',
          selectedPath: generatedVersion.path,
          state: generated!,
        );
      }
      final selectedVersion = MetadataImageVersion.inState(cover?.value);
      if (raw['prefer_generated'] == true &&
          cover != null &&
          (current.generatedPath == null ||
              current.generatedPath == selectedVersion?.path) &&
          (!cover.present || selectedVersion != null)) {
        _database.setGeneratedCoverPath(workId, selectedVersion?.path);
        _database.setCoverPreference(workId, generated: true);
        _database.setMetadataImageProof(
          workId: workId,
          role: 'generated',
          selectedPath: selectedVersion?.path,
          state: cover,
        );
      }
      final selected = _database.metadataCoverDescriptor(workId).path;
      var selectedMatches = false;
      if (selectedVersion != null && selected != null) {
        try {
          final currentBytes = await store.readVaultImage(selected);
          selectedMatches =
              currentBytes.length == selectedVersion.bytes &&
              sha256.convert(currentBytes).toString() == selectedVersion.digest;
        } on FileSystemException {
          // A replaced folder picture must not inherit an old image proof.
        }
      }
      if (cover != null &&
          (selectedMatches || !cover.present && selected == null)) {
        _database.setMetadataImageProof(
          workId: workId,
          role: 'cover',
          selectedPath: selected,
          state: cover,
        );
      }
    }
    if (backdrop != null &&
        _database.metadataImageProof(
              workId,
              'backdrop',
              _database.metadataBackdropPath(workId),
            ) ==
            null) {
      final version = MetadataImageVersion.inState(backdrop.value);
      final currentPath = _database.metadataBackdropPath(workId);
      if ((currentPath == null || currentPath == version?.path) &&
          (version != null || !backdrop.present)) {
        _database.setBackdropPath(workId, version?.path);
        _database.setMetadataImageProof(
          workId: workId,
          role: 'backdrop',
          selectedPath: version?.path,
          state: backdrop,
        );
      }
    }
  }

  Future<void> _importAnnotationSidecars(
    String sourcePath,
    String workId,
  ) async {
    final sidecarDirectory = _personalDirectory(sourcePath);
    if (!await _workSidecarDirectory(sourcePath).exists()) return;
    var annotations = loadAnnotations(workId);
    final noteFile = File(p.join(sidecarDirectory.path, 'notes.md'));
    if (annotations.notes.isEmpty && await noteFile.exists()) {
      final source = await noteFile.readAsString();
      final notes = _parseNotes(source);
      if (notes.isEmpty && source.trim().isNotEmpty) {
        _database.saveWorkNote(
          workId,
          source.trim(),
          updatedAt: await noteFile.lastModified(),
        );
      } else {
        for (final note in notes) {
          _database.saveWorkNote(
            workId,
            note.markdown,
            id: note.id,
            updatedAt: note.createdAt,
          );
        }
      }
    }
    final metaFile = File(
      p.join(_workSidecarDirectory(sourcePath).path, 'meta.yaml'),
    );
    if (await metaFile.exists()) {
      final value = loadYaml(await metaFile.readAsString());
      if (value is Map) {
        importWorkProperties(workId, value['properties']);
        if (annotations.tags.isEmpty && value['tags'] is List) {
          _database.replaceWorkTags(
            workId,
            (value['tags'] as List).whereType<String>(),
          );
        }
        final title = value['title'];
        final author = value['author'];
        final authors = value['authors'];
        if (title is String &&
            title.trim().isNotEmpty &&
            (author is String || authors is List)) {
          final fieldOrigins = _readFieldOrigins(value['field_sources']);
          _database.updateWorkMetadata(
            workId: workId,
            title: title,
            authors: authors is List && authors.whereType<String>().isNotEmpty
                ? authors.whereType<String>().toList(growable: false)
                : [author as String],
            subtitle: value['subtitle'] as String?,
            alternateTitles: value['alternate_titles'] is List
                ? (value['alternate_titles'] as List)
                      .whereType<String>()
                      .toList(growable: false)
                : null,
            series: value['series'] as String?,
            seriesSequence: (value['series_sequence'] as num?)?.toDouble(),
            narrators: (value['narrators'] as List? ?? const [])
                .whereType<String>()
                .toList(growable: false),
            language: value['language'] as String?,
            description: value['description'] as String?,
            publisher: value['publisher'] as String?,
            publishedYear: (value['published_year'] as num?)?.round(),
            contentSensitivity: _readContentSensitivity(
              value['content_sensitivity'],
            ),
            contentStyle: value['content_style'] as String?,
            genres: value['genres'] is List
                ? (value['genres'] as List).whereType<String>().toList(
                    growable: false,
                  )
                : null,
            externalIds: value['external_ids'] is Map
                ? {
                    for (final entry in (value['external_ids'] as Map).entries)
                      if (entry.key is String && entry.value != null)
                        '${entry.key}': '${entry.value}',
                  }
                : null,
            source: WorkMetadataSource.sidecar,
            updatedAt: await metaFile.lastModified(),
            fieldOrigins: fieldOrigins,
          );
          final publicationStatus = value['publication_status'];
          final personalStatus = value['personal_status'];
          if (publicationStatus is String || personalStatus is String) {
            _database.setWorkStatuses(
              workId: workId,
              publicationStatus: publicationStatus is String
                  ? publicationStatus
                  : null,
              personalStatus: personalStatus is String ? personalStatus : null,
            );
          }
        }
        if (value['format_version'] == 5) {
          await _restoreSidecarImages(workId, value['images']);
        }
      }
    }
    annotations = loadAnnotations(workId);
    final bookmarksFile = File(p.join(sidecarDirectory.path, 'bookmarks.yaml'));
    if (annotations.bookmarks.isEmpty && await bookmarksFile.exists()) {
      final value = loadYaml(await bookmarksFile.readAsString());
      final bookmarks = value is Map ? value['bookmarks'] : null;
      if (bookmarks is List) {
        final tracksByPath = {
          for (final track in playbackTracks(workId))
            track.relativePath: track.fileId,
        };
        for (final item in bookmarks.whereType<Map>()) {
          final fileId = tracksByPath[item['file_path']];
          if (fileId == null) continue;
          final id = item['id'];
          if (id is String && !_database.canInsertMark(id)) continue;
          final label = item['label'];
          final note = item['note'];
          final createdAt = item['created_at'];
          final rawPosition = item['position'];
          if (rawPosition is Map) {
            try {
              final restored = MediaPosition.fromJson(
                rawPosition.cast<String, Object?>(),
              );
              _database.addMediaBookmark(
                id: id is String ? id : null,
                workId: workId,
                fileId: fileId,
                mediaPosition: restored.withFileId(fileId),
                label: label is String ? label : null,
                note: note is String ? note : null,
                createdAt: createdAt is String
                    ? DateTime.tryParse(createdAt)
                    : null,
              );
              continue;
            } catch (_) {
              // Fall back to the version-one time position below.
            }
          }
          final positionMs = item['position_ms'];
          if (positionMs is num) {
            _database.addBookmark(
              id: id is String ? id : null,
              workId: workId,
              fileId: fileId,
              position: Duration(milliseconds: positionMs.round()),
              label: label is String ? label : null,
              note: note is String ? note : null,
              createdAt: createdAt is String
                  ? DateTime.tryParse(createdAt)
                  : null,
            );
          }
        }
      }
    }
    annotations = loadAnnotations(workId);
    if (annotations.highlights.isEmpty && await bookmarksFile.exists()) {
      final value = loadYaml(await bookmarksFile.readAsString());
      final highlights = value is Map ? value['highlights'] : null;
      if (highlights is List) {
        final tracksByPath = {
          for (final track in playbackTracks(workId))
            track.relativePath: track.fileId,
        };
        for (final item in highlights.whereType<Map>()) {
          if (item['id'] is String &&
              !_database.canInsertMark(item['id'] as String)) {
            continue;
          }
          final fileId = tracksByPath[item['file_path']];
          final rawPosition = item['position'];
          final quote = item['quote'];
          if (fileId == null || rawPosition is! Map || quote is! String) {
            continue;
          }
          try {
            _database.addTextHighlight(
              id: item['id'] as String?,
              workId: workId,
              fileId: fileId,
              mediaPosition: MediaPosition.fromJson(
                rawPosition.cast<String, Object?>(),
              ).withFileId(fileId),
              quote: quote,
              color: item['color'] as String? ?? '#FFF176',
              note: item['note'] as String?,
              createdAt: item['created_at'] is String
                  ? DateTime.tryParse(item['created_at'] as String)
                  : null,
            );
          } on FormatException {
            // Ignore one malformed portable highlight.
          }
        }
      }
    }
  }

  static String? _readContentSensitivity(Object? value) {
    if (value is! String) return null;
    final normalized = value.trim();
    return FundusDatabase.supportedContentSensitivities.contains(normalized)
        ? normalized
        : null;
  }

  static Map<String, WorkMetadataOrigin> _readFieldOrigins(Object? value) {
    if (value is! Map) return const {};
    final result = <String, WorkMetadataOrigin>{};
    for (final entry in value.entries) {
      if (entry.key is! String || entry.value is! Map) continue;
      final raw = entry.value as Map;
      final sourceName = raw['source']?.toString();
      WorkMetadataSource? source;
      for (final candidate in WorkMetadataSource.values) {
        if (candidate.name == sourceName) source = candidate;
      }
      final updatedAt = DateTime.tryParse(raw['updated_at']?.toString() ?? '');
      if (source != null && updatedAt != null) {
        result[entry.key as String] = WorkMetadataOrigin(
          source: source,
          updatedAt: updatedAt.toUtc(),
        );
      }
    }
    return result;
  }

  Future<void> _importLanguage(
    AudiobookImportCandidate candidate,
    String workId,
  ) async {
    final workDirectory = _safeWorkDirectory(candidate.directory);
    final fundusMeta = File(p.join(workDirectory.path, '_fundus', 'meta.yaml'));
    if (await fundusMeta.exists()) {
      final value = loadYaml(await fundusMeta.readAsString());
      if (value is Map && value['language'] is String) {
        _database.setWorkLanguage(
          workId,
          value['language'] as String,
          source: WorkMetadataSource.sidecar,
          updatedAt: await fundusMeta.lastModified(),
        );
        return;
      }
    }

    final absLanguage = candidate.absMetadata?.language;
    if (absLanguage != null && absLanguage.trim().isNotEmpty) {
      _database.setWorkLanguage(
        workId,
        absLanguage,
        source: WorkMetadataSource.abs,
      );
      return;
    }

    final sourceFile = File(p.join(workDirectory.path, '_source.json'));
    if (await sourceFile.exists()) {
      final value = jsonDecode(await sourceFile.readAsString());
      if (value is Map) {
        final direct = value['language'];
        final metadata = value['metadata'];
        final nested = metadata is Map ? metadata['language'] : null;
        final language = direct is String
            ? direct
            : nested is String
            ? nested
            : null;
        if (language != null && language.trim().isNotEmpty) {
          _database.setWorkLanguage(
            workId,
            language,
            source: WorkMetadataSource.sidecar,
            updatedAt: await sourceFile.lastModified(),
          );
          return;
        }
      }
    }

    const extractor = EmbeddedCoverExtractor();
    for (final audio in candidate.audioFiles) {
      final file = File(audio.absolutePath);
      final metadata = await extractor.extractMetadata(file);
      final language =
          metadata.language ?? await extractor.extractLanguage(file);
      if (language == null || language.trim().isEmpty) continue;
      _database.setWorkLanguage(
        workId,
        language,
        source: WorkMetadataSource.embedded,
      );
      return;
    }
  }

  static String _serializeNotes(List<LibraryNote> notes) {
    if (notes.isEmpty) return '';
    return '${notes.map((note) {
      final local = note.createdAt.toLocal();
      final date = '${local.year.toString().padLeft(4, '0')}-'
          '${local.month.toString().padLeft(2, '0')}-'
          '${local.day.toString().padLeft(2, '0')} '
          '${local.hour.toString().padLeft(2, '0')}:'
          '${local.minute.toString().padLeft(2, '0')}';
      return '<!-- fundus-note: ${note.createdAt.toUtc().toIso8601String()} ${note.id} -->\n'
          '## $date\n\n${note.markdown.trim()}';
    }).join('\n\n')}\n';
  }

  static List<({String markdown, DateTime createdAt, String? id})> _parseNotes(
    String source,
  ) {
    final marker = RegExp(
      r'<!-- fundus-note: (\S+)(?: ([a-zA-Z0-9_-]{1,128}))? -->\s*\n## [^\n]*\n\s*',
    );
    final matches = marker.allMatches(source).toList(growable: false);
    if (matches.isEmpty) return const [];
    final notes = <({String markdown, DateTime createdAt, String? id})>[];
    for (var index = 0; index < matches.length; index++) {
      final match = matches[index];
      final createdAt = DateTime.tryParse(match.group(1)!.trim());
      if (createdAt == null) continue;
      final end = index + 1 < matches.length
          ? matches[index + 1].start
          : source.length;
      final markdown = source.substring(match.end, end).trim();
      if (markdown.isEmpty) continue;
      notes.add((markdown: markdown, createdAt: createdAt, id: match.group(2)));
    }
    return notes;
  }

  Directory _safeWorkDirectory(String sourcePath) {
    final path = p.normalize(
      p.joinAll([root.path, ...p.posix.split(sourcePath)]),
    );
    final normalizedRoot = p.normalize(root.path);
    if (path != normalizedRoot && !p.isWithin(normalizedRoot, path)) {
      throw StateError('Unsicherer Werkpfad im Bibliotheksindex: $sourcePath');
    }
    return Directory(path);
  }

  bool _singleFileSource(String sourcePath, Directory target) {
    final type = FileSystemEntity.typeSync(target.path);
    return type == FileSystemEntityType.file ||
        (type == FileSystemEntityType.notFound &&
            _database.isLocalFilePath(sourcePath));
  }

  Directory _portableWorkDirectory(String sourcePath) {
    final target = _safeWorkDirectory(sourcePath);
    return _singleFileSource(sourcePath, target) ? target.parent : target;
  }

  Directory _personalDirectory(String sourcePath) {
    final base = _workSidecarDirectory(sourcePath);
    return isPrimaryProfile
        ? base
        : Directory(p.join(base.path, 'profiles', profileId));
  }

  Directory _workSidecarDirectory(String sourcePath) {
    final target = _safeWorkDirectory(sourcePath);
    if (!_singleFileSource(sourcePath, target)) {
      return Directory(p.join(target.path, '_fundus'));
    }
    return Directory(
      p.join(target.parent.path, '_fundus', 'files', p.basename(target.path)),
    );
  }

  bool _usesPortableSidecars(String workId) =>
      !_closed &&
      _database.workSummary(workId)?.sourceId == FundusDatabase.localSourceId;

  static File _manifestFile(Directory root) =>
      File('${root.path}/$metadataDirectoryName/$manifestFileName');

  static File _databaseFile(Directory root) =>
      File('${root.path}/$metadataDirectoryName/$databaseFileName');

  static File _configurationFile(Directory root) =>
      File('${root.path}/$metadataDirectoryName/$configurationFileName');

  static final _uuidPattern = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$',
  );
}
