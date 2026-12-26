part of 'fundus_library.dart';

const _maxBackupBytes = 2 * 1024 * 1024 * 1024;
const _payload = 'fundus-backup.zip';
const _inventory = '.library/backup-inventory-v1.json';

Map<String, int> _backupCounts(sqlite.Database db) => {
  for (final table in const [
    'works',
    'files',
    'work_files',
    'progress',
    'bookmarks',
    'notes',
  ])
    table: db.select('SELECT count(*) FROM $table').single.values.single as int,
};

Future<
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
_probeBackup(File archive, String? password, Directory? compareWith) async {
  final restored = await _restoreBackup(
    archive,
    Directory.systemTemp,
    password,
  );
  try {
    final db = sqlite.sqlite3.open(
      FundusLibrary._databaseFile(restored).path,
      mode: sqlite.OpenMode.readOnly,
    );
    try {
      final counts = _backupCounts(db);
      int? missingMedia;
      int compared = 0, different = 0;
      if (compareWith != null) {
        final saved = await LibraryManifest.read(
          FundusLibrary._manifestFile(restored),
        );
        final current = await LibraryManifest.read(
          FundusLibrary._manifestFile(compareWith),
        );
        if (saved.libraryId == current.libraryId && db.userVersion >= 8) {
          // Use only paths obtained from the live vault, never paths supplied
          // by the archive. No media paths or excerpts leave this worker.
          final live = sqlite.sqlite3.open(
            FundusLibrary._databaseFile(compareWith).path,
            mode: sqlite.OpenMode.readOnly,
          );
          try {
            final root = await compareWith.resolveSymbolicLinks();
            final paths = {
              for (final row in live.select(
                "SELECT id,path FROM files WHERE source_id='local'",
              ))
                row['id']: row['path'] as String,
            };
            var missing = 0;
            for (final item in db.select(
              "SELECT DISTINCT f.id,f.size FROM files f JOIN work_files wf ON wf.file_id=f.id WHERE wf.role='content' AND f.source_id='local'",
            )) {
              final path = paths[item['id']];
              if (path == null) {
                missing++;
                continue;
              }
              final media = File(p.join(root, path));
              try {
                if (!p.isWithin(root, await media.resolveSymbolicLinks()) ||
                    await media.length() != item['size']) {
                  missing++;
                }
              } on FileSystemException {
                missing++;
              }
            }
            missingMedia = missing;
            const query = '''SELECT w.id,w.title,
              (SELECT COUNT(*) FROM notes n WHERE n.work_id=w.id) AS notes,
              (SELECT COUNT(*) FROM bookmarks b WHERE b.work_id=w.id) AS marks,
              (SELECT COUNT(*) FROM progress r WHERE r.work_id=w.id) AS positions
              FROM works w''';
            for (final sample in db.select('$query ORDER BY w.id LIMIT 25')) {
              final row = live.select('$query WHERE w.id=?', [sample['id']]);
              compared++;
              if (row.isEmpty ||
                  jsonEncode(row.single.values.toList()) !=
                      jsonEncode(sample.values.toList())) {
                different++;
              }
            }
          } finally {
            live.close();
          }
        }
      }
      final sidecars = await restored
          .list(recursive: true, followLinks: false)
          .where((e) => e is File && p.split(e.path).contains('_fundus'))
          .length;
      return (
        works: counts['works']!,
        files: counts['files']!,
        notes: counts['notes']!,
        bookmarks: counts['bookmarks']!,
        positions: counts['progress']!,
        sidecars: sidecars,
        missingMedia: missingMedia,
        compared: compared,
        different: different,
      );
    } finally {
      db.close();
    }
  } finally {
    await restored.delete(recursive: true);
  }
}

Future<void> _snapshotBackup(
  Directory root,
  File target,
  String? password,
) async {
  final sourceFolder = await root.resolveSymbolicLinks();
  final destination = await target.parent.resolveSymbolicLinks();
  if (p.equals(sourceFolder, destination) ||
      p.isWithin(sourceFolder, destination)) {
    throw const FormatException(
      'Sicherung außerhalb der Bibliothek speichern.',
    );
  }
  for (final file in [
    FundusLibrary._databaseFile(root),
    FundusLibrary._manifestFile(root),
  ]) {
    if (!p.isWithin(sourceFolder, await file.resolveSymbolicLinks()) ||
        await FileSystemEntity.isLink(file.path)) {
      throw const FormatException('Verlinkte Bibliotheksdaten prüfen.');
    }
  }
  final staging = await Directory.systemTemp.createTemp('fundus-backup-');
  try {
    final snapshot = File(p.join(staging.path, 'index.db'));
    final db = FundusDatabase.openFile(
      FundusLibrary._databaseFile(root),
      readOnly: true,
    );
    try {
      db.snapshotTo(snapshot.path);
    } finally {
      db.close();
    }
    final copy = FundusLibrary._(
      root: root,
      manifest: await LibraryManifest.read(FundusLibrary._manifestFile(root)),
      configuration: LibraryConfiguration(),
      openMode: LibraryOpenMode.readOnly,
      database: FundusDatabase.openFile(snapshot, readOnly: true),
    );
    final roots = <String>{'.library', '_fundus'};
    try {
      for (final work in copy._database.listWorks(includeMissing: true)) {
        if (work.sourceId == FundusDatabase.localSourceId) {
          roots.add(
            p.relative(
              copy._workSidecarDirectory(work.sourcePath).path,
              from: root.path,
            ),
          );
        }
      }
    } finally {
      copy.close();
    }
    await _packBackup(
      root.path,
      roots,
      snapshot.path,
      staging.path,
      target.path,
      password,
    );
  } finally {
    await staging.delete(recursive: true);
  }
}

Future<void> _packBackup(
  String rootPath,
  Set<String> roots,
  String snapshotPath,
  String stagingPath,
  String targetPath,
  String? password,
) async {
  final root = Directory(rootPath);
  final canonicalRoot = await root.resolveSymbolicLinks();
  final staging = Directory(stagingPath);
  final snapshot = File(snapshotPath);
  final target = File(targetPath);
  if (password != null && password.trim().length < 12) {
    throw const FormatException(
      'Mindestens zwölf Zeichen als Sicherungspasswort verwenden.',
    );
  }
  final zip = ZipFileEncoder();
  final packed = File(p.join(staging.path, 'backup.zip'));
  zip.create(packed.path);
  try {
    await zip.addFile(snapshot, '.library/index.db');
    final added = <String>{'.library/index.db', _inventory};
    final lengths = <String, int>{'.library/index.db': await snapshot.length()};
    for (final relative in roots) {
      final directory = Directory(p.join(root.path, relative));
      final type = await FileSystemEntity.type(
        directory.path,
        followLinks: false,
      );
      if (type == FileSystemEntityType.notFound) continue;
      if (type != FileSystemEntityType.directory ||
          !p.isWithin(canonicalRoot, await directory.resolveSymbolicLinks())) {
        throw const FormatException('Verlinkten Metadatenordner prüfen.');
      }
      await for (final entity in directory.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        final name = p
            .relative(entity.path, from: root.path)
            .replaceAll('\\', '/');
        if (!added.add(name) ||
            name.endsWith('-wal') ||
            name.endsWith('-shm') ||
            name.endsWith('.part')) {
          continue;
        }
        lengths[name] = await entity.length();
        await zip.addFile(entity, name);
      }
    }
    final db = sqlite.sqlite3.open(
      snapshot.path,
      mode: sqlite.OpenMode.readOnly,
    );
    try {
      final manifest = await LibraryManifest.read(
        FundusLibrary._manifestFile(root),
      );
      final inventory = File(p.join(staging.path, 'inventory.json'));
      await inventory.writeAsString(
        jsonEncode({
          'library': manifest.libraryId,
          'schema': db.userVersion,
          'counts': _backupCounts(db),
          'lengths': lengths,
        }),
      );
      await zip.addFile(inventory, _inventory);
    } finally {
      db.close();
    }
  } finally {
    zip.close();
  }

  // An encrypted outer ZIP hides the original paths as well as file contents.
  var source = packed;
  if (password != null) {
    source = File(p.join(staging.path, 'encrypted.zip'));
    final outer = ZipFileEncoder(password: password)..create(source.path);
    try {
      await outer.addFile(packed, _payload);
    } finally {
      outer.close();
    }
  }
  final partial = File('${target.path}.${FundusId.generate()}.part');
  try {
    await source.copy(partial.path);
    // Verify the exact bytes that are about to replace the previous backup.
    final checked = await _restoreBackup(partial, staging, password);
    await checked.delete(recursive: true);
    await partial.rename(target.path);
  } finally {
    if (await partial.exists()) await partial.delete();
  }
}

Future<void> _extractFile(ArchiveFile entry, File target) async {
  if (await target.exists()) {
    throw const FormatException('Doppelter Sicherungspfad.');
  }
  await target.parent.create(recursive: true);
  final output = OutputFileStream(target.path);
  try {
    entry.writeContent(output);
  } finally {
    output.close();
  }
  if (await target.length() != entry.size) {
    throw const FormatException('Unvollständige Datei.');
  }
  if (entry.crc32 != null) {
    final actual = await target.openRead().fold<int>(
      0,
      (crc, bytes) => getCrc32(bytes, crc),
    );
    if (actual != entry.crc32) {
      throw const FormatException('Fehler beim Prüfen der Sicherung.');
    }
  }
}

/// Restores into a newly created child directory only. Existing vaults and
/// media are never overwritten. Move/copy the original media folders into
/// this vault afterwards, retaining their relative paths.
Future<Directory> _restoreBackup(
  File backup,
  Directory parent,
  String? password,
) async {
  final restored = await parent.createTemp('fundus-restored-');
  InputFileStream? input;
  try {
    if (await backup.length() > _maxBackupBytes) {
      throw const FormatException('Die Sicherung ist zu groß.');
    }
    input = InputFileStream(backup.path);
    var archive = ZipDecoder().decodeStream(
      input,
      verify: true,
      password: password,
    );
    if (archive.length == 1 && archive.first.name == _payload) {
      final payload = archive.first;
      if (password == null ||
          !payload.isFile ||
          payload.isSymbolicLink ||
          payload.size > _maxBackupBytes) {
        throw const FormatException('Bitte das Sicherungspasswort prüfen.');
      }
      final inner = File(p.join(restored.path, _payload));
      await _extractFile(payload, inner);
      input.close();
      input = InputFileStream(inner.path);
      archive = ZipDecoder().decodeStream(input, verify: true);
    } else if (password != null) {
      throw const FormatException(
        'Unverschlüsselte Sicherung ohne Passwort öffnen.',
      );
    }
    if (archive.length > 100000) {
      throw const FormatException('Die Sicherung enthält zu viele Einträge.');
    }
    var size = 0;
    final names = <String>{};
    final lengths = <String, int>{};
    for (final entry in archive) {
      final name = entry.name.replaceAll('\\', '/');
      if (p.posix.normalize(name) != name) {
        throw const FormatException('Ungültiger Sicherungspfad.');
      }
      size += entry.size;
      final allowed =
          name.startsWith('.library/') ||
          name.startsWith('_fundus/') ||
          name.contains('/_fundus/');
      if (!allowed ||
          p.posix.isAbsolute(name) ||
          name.split('/').contains('..') ||
          name.contains(':') ||
          entry.isSymbolicLink ||
          !names.add(name) ||
          size > _maxBackupBytes) {
        throw const FormatException(
          'Die Sicherung enthält ungültige Einträge oder ist zu groß.',
        );
      }
      if (!entry.isFile) continue;
      final target = File(p.joinAll([restored.path, ...p.posix.split(name)]));
      if (!p.isWithin(restored.path, target.path)) {
        throw const FormatException('Ungültiger Sicherungspfad.');
      }
      await _extractFile(entry, target);
      if (name != _inventory) lengths[name] = entry.size;
    }
    input.close();
    input = null;
    final inner = File(p.join(restored.path, _payload));
    if (await inner.exists()) await inner.delete();
    final manifest = await LibraryManifest.read(
      FundusLibrary._manifestFile(restored),
    );
    if (manifest.compatibility().mode == LibraryOpenMode.incompatible) {
      throw const FormatException(
        'Die Sicherung benötigt eine neuere Fundus-Version.',
      );
    }
    final db = sqlite.sqlite3.open(
      FundusLibrary._databaseFile(restored).path,
      mode: sqlite.OpenMode.readOnly,
    );
    try {
      final tables = db
          .select("SELECT name FROM sqlite_master WHERE type='table'")
          .map((r) => r['name'])
          .toSet();
      if (db.userVersion < 1 ||
          db.userVersion > FundusDatabase.schemaVersion ||
          !tables.containsAll([
            'works',
            'files',
            'work_files',
            'progress',
            'notes',
            'bookmarks',
          ]) ||
          (db.userVersion >= 8 && !tables.contains('sources')) ||
          db.select('PRAGMA integrity_check').single.values.single != 'ok' ||
          db.select('PRAGMA foreign_key_check').isNotEmpty) {
        throw const FormatException(
          'Die gesicherte Datenbank ist beschädigt oder zu neu.',
        );
      }
      final inventory = File(
        p.join(restored.path, '.library', p.posix.basename(_inventory)),
      );
      if (await inventory.exists()) {
        final data = jsonDecode(await inventory.readAsString());
        bool matches(Object? recorded, Map<String, int> actual) =>
            recorded is Map &&
            recorded.length == actual.length &&
            actual.entries.every((e) => recorded[e.key] == e.value);
        if (data is! Map ||
            data['library'] != manifest.libraryId ||
            data['schema'] != db.userVersion ||
            !matches(data['counts'], _backupCounts(db)) ||
            !matches(data['lengths'], lengths)) {
          throw const FormatException(
            'Sicherung stimmt nicht mit ihrem Inventar überein.',
          );
        }
        await inventory.delete();
      }
    } finally {
      db.close();
    }
    return restored;
  } on Object {
    input?.close();
    input = null;
    await restored.delete(recursive: true);
    rethrow;
  } finally {
    input?.close();
  }
}

Future<Directory> _shareCopy(
  Directory root,
  Directory parent,
  Set<String> workIds,
) async {
  final base = await root.resolveSymbolicLinks();
  final dest = await parent.resolveSymbolicLinks();
  if (workIds.isEmpty || p.equals(base, dest) || p.isWithin(base, dest)) {
    throw const FormatException(
      'Andere Zielbibliothek oder Auswahl erforderlich.',
    );
  }
  final out = await parent.createTemp('Fundus-Kopie-');
  try {
    final source = FundusDatabase.openFile(
      FundusLibrary._databaseFile(root),
      readOnly: true,
    );
    final copied = <String>{};
    try {
      for (final id in workIds) {
        final work = source.workSummary(id);
        if (work == null ||
            work.isHhh ||
            !work.available ||
            work.sourceId != FundusDatabase.localSourceId) {
          throw const FormatException(
            'Das Werk ist nicht für die Weitergabe verfügbar.',
          );
        }
        final files = source.playbackTracks(id);
        if (files.isEmpty) throw const FormatException('Mediendatei fehlt.');
        for (final track in files) {
          final name = p.normalize(track.path);
          final input = File(p.join(root.path, name));
          final path = await input.resolveSymbolicLinks();
          if (!p.isWithin(base, path) ||
              !p.equals(p.join(base, name), path) ||
              p
                  .split(name)
                  .any((s) => s == '_fundus' || s == '.library' || s == '..') ||
              track.sourceId != FundusDatabase.localSourceId) {
            throw const FormatException(
              'Nur lokale Mediendateien können kopiert werden.',
            );
          }
          if (!copied.add(name)) continue;
          final target = File(p.join(out.path, name));
          if (!p.isWithin(out.path, target.path) || await target.exists()) {
            throw const FormatException('Mehrdeutiger Dateiname.');
          }
          await target.parent.create(recursive: true);
          await input.copy(target.path);
          if (await input.length() != await target.length()) {
            throw const FormatException('Unvollständige Kopie.');
          }
        }
      }
    } finally {
      source.close();
    }
    final fresh = await FundusLibrary.create(out);
    try {
      await fresh.index().drain<void>();
      if (fresh.listWorks().isEmpty) {
        throw const FormatException('Keine lesbaren Werke.');
      }
    } finally {
      await fresh.shutdown();
    }
    return out;
  } on Object {
    await out.delete(recursive: true);
    rethrow;
  }
}
