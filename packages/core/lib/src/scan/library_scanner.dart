import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'audio_technical_metadata.dart';
import '../video/video_metadata.dart';
import '../video/video_duration.dart';

enum ScanEventKind { started, file, skipped, error, completed, cancelled }

final class ScannedFile {
  const ScannedFile({
    required this.absolutePath,
    required this.relativePath,
    required this.filename,
    required this.extension,
    required this.size,
    required this.modifiedAt,
    required this.mimeType,
    this.audioMetadata,
    this.videoEpisode,
    this.videoLength,
    this.unchanged = false,
  });

  final String absolutePath;
  final String relativePath;
  final String filename;
  final String extension;
  final int size;
  final DateTime modifiedAt;
  final String? mimeType;
  final AudioTechnicalMetadata? audioMetadata;
  final VideoEpisodeIdentity? videoEpisode;
  final Duration? videoLength;

  /// The index already holds this file with this size and time.
  ///
  /// Nothing was read from it beyond what `stat` returned, so
  /// [audioMetadata] and [videoEpisode] are absent even where the file has
  /// them — the stored row is where they live.
  final bool unchanged;
}

/// Answers whether the index already knows a file exactly as it is on disk.
typedef ScannedFileStamp =
    bool Function(String relativePath, int size, DateTime modifiedAt);

final class ScanEvent {
  const ScanEvent({
    required this.kind,
    required this.visitedFiles,
    this.file,
    this.path,
    this.error,
  });

  final ScanEventKind kind;
  final int visitedFiles;
  final ScannedFile? file;
  final String? path;
  final Object? error;
}

final class ScanCancellationToken {
  bool _cancelled = false;

  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
}

/// Walks a vault and reports what is in it.
///
/// `base` rather than `final`: the one failure mode worth modelling in a test
/// is a folder that refuses to answer, and that cannot be arranged on a real
/// file system without depending on who is running the test.
base class LibraryScanner {
  LibraryScanner({
    this.ignoredDirectoryNames = const {
      '.library',
      '.chapters',
      '_fundus',
      '.staging',
      '.git',
      '@eaDir',
      '#recycle',
      r'$RECYCLE.BIN',
      '.AppleDB',
      '.AppleDesktop',
      '.AppleDouble',
      '.TemporaryItems',
      '.DocumentRevisions-V100',
      '.Spotlight-V100',
      '.Trashes',
      '.fseventsd',
    },
    this.ignoredFileNames = const {'.DS_Store', 'Thumbs.db'},
    this.ignoredPaths = const {},
    this.filesAtOnce = 16,
    this.directoriesAtOnce = 4,
  });

  final Set<String> ignoredDirectoryNames;
  final Set<String> ignoredFileNames;

  /// Vault-relative files or directories to skip, normalized with `/`.
  final Set<String> ignoredPaths;

  /// Wie viele Dateien einer Ablage gleichzeitig gefragt werden.
  ///
  /// Auf der eigenen Platte ist das gleich, dort kostet eine Frage nichts.
  /// Über eine Netzfreigabe kostet jede Frage einen Weg hin und zurück —
  /// gemessen elf Millisekunden, und bei zehntausend Dateien sind das zwei
  /// Minuten, in denen nichts passiert außer Warten. Gleichzeitig gefragt,
  /// wartet man einmal statt sechzehnmal.
  final int filesAtOnce;
  final int directoriesAtOnce;

  /// Walks [root] and reports every file it finds.
  ///
  /// [isUnchanged] turns a scan into a check: a file the index already holds
  /// with the same size and time is reported with [ScannedFile.unchanged] set
  /// and is never opened. Reading headers out of every audio file is what
  /// makes a full pass take minutes; skipping it for the files nobody touched
  /// is what makes „ich habe eine Serie hinzugefügt" cost seconds.
  ///
  /// [subtree] limits the walk to one folder below [root]. Deletions can then
  /// only be judged inside it, which is why the library scopes the missing
  /// mark to the same path.
  Stream<ScanEvent> scan(
    Directory root, {
    ScanCancellationToken? cancellationToken,
    ScannedFileStamp? isUnchanged,
    String? subtree,
  }) async* {
    final rootPath = p.normalize(root.absolute.path);
    var visited = 0;
    yield ScanEvent(
      kind: ScanEventKind.started,
      visitedFiles: visited,
      path: rootPath,
    );

    if (!await root.exists()) {
      yield ScanEvent(
        kind: ScanEventKind.error,
        visitedFiles: visited,
        path: rootPath,
        error: FileSystemException('Bibliothek existiert nicht.', rootPath),
      );
      return;
    }

    final start = subtree == null || subtree.trim().isEmpty
        ? root.absolute
        : Directory(
            p.normalize(p.join(rootPath, p.joinAll(p.posix.split(subtree)))),
          );
    // On Windows a Directory created from a path containing '/' preserves
    // that spelling in .path, while p.normalize uses '\\'. Both refer to the
    // same vault; comparing the raw strings rejected even a full-root scan.
    final startPath = p.normalize(start.absolute.path);
    if (!p.equals(startPath, rootPath) && !p.isWithin(rootPath, startPath)) {
      yield ScanEvent(
        kind: ScanEventKind.error,
        visitedFiles: 0,
        error: ArgumentError('Der Scan-Ordner muss im Vault liegen.'),
      );
      return;
    }
    if (!p.equals(startPath, rootPath) && !await start.exists()) {
      yield ScanEvent(kind: ScanEventKind.completed, visitedFiles: visited);
      return;
    }
    final pending = <Directory>[start];
    final visitedDirectories = <String>{};
    final visitedFiles = <String>{};
    while (pending.isNotEmpty) {
      if (cancellationToken?.isCancelled ?? false) {
        yield ScanEvent(kind: ScanEventKind.cancelled, visitedFiles: visited);
        return;
      }

      final directories = <Directory>[];
      final limit = directoriesAtOnce < 1 ? 1 : directoriesAtOnce;
      while (pending.isNotEmpty && directories.length < limit) {
        final candidate = pending.removeLast();
        if (visitedDirectories.add(p.normalize(candidate.absolute.path))) {
          directories.add(candidate);
        }
      }
      final listings = await Future.wait([
        for (final directory in directories) _list(directory),
      ]);
      for (var index = 0; index < directories.length; index++) {
        final directory = directories[index];
        final directoryPath = p.normalize(directory.absolute.path);
        final listing = listings[index];
        if (listing.error != null) {
          yield ScanEvent(
            kind: ScanEventKind.error,
            visitedFiles: visited,
            path: directoryPath,
            error: listing.error,
          );
          continue;
        }

        // Erst wird die Ablage gelesen, dann werden ihre Dateien gefragt. Vorher
        // war beides ineinander: jede Datei einzeln, und zwischen zwei Fragen
        // stand die Freigabe still.
        final files = <File>[];
        try {
          for (final entity in listing.entries) {
            if (cancellationToken?.isCancelled ?? false) {
              yield ScanEvent(
                kind: ScanEventKind.cancelled,
                visitedFiles: visited,
              );
              return;
            }
            final name = p.basename(entity.path);
            final relative = p.posix.joinAll(
              p.split(p.relative(entity.absolute.path, from: rootPath)),
            );
            if (_isIgnoredPath(relative)) continue;
            if (entity is Directory) {
              if (!_isIgnoredDirectory(name)) pending.add(entity);
              continue;
            }
            if (entity is! File ||
                ignoredFileNames.contains(name) ||
                name.startsWith('._')) {
              continue;
            }
            files.add(entity);
          }
        } catch (error) {
          yield ScanEvent(
            kind: ScanEventKind.error,
            visitedFiles: visited,
            path: directory.path,
            error: error,
          );
          continue;
        }

        final batch = filesAtOnce < 1 ? 1 : filesAtOnce;
        for (var offset = 0; offset < files.length; offset += batch) {
          if (cancellationToken?.isCancelled ?? false) {
            yield ScanEvent(
              kind: ScanEventKind.cancelled,
              visitedFiles: visited,
            );
            return;
          }
          final looked = await Future.wait([
            for (final entity in files.skip(offset).take(batch))
              _look(entity, rootPath: rootPath, isUnchanged: isUnchanged),
          ]);
          // Gemeldet wird nacheinander und in der Reihenfolge der Ablage: wer
          // die Ereignisse liest, soll von der Gleichzeitigkeit nichts merken.
          for (final result in looked) {
            if (result.error case final failure?) {
              yield ScanEvent(
                kind: ScanEventKind.error,
                visitedFiles: visited,
                path: result.path,
                error: failure,
              );
              continue;
            }
            final file = result.file;
            if (file == null) {
              yield ScanEvent(
                kind: ScanEventKind.skipped,
                visitedFiles: visited,
                path: result.path,
              );
              continue;
            }
            // SMB providers can return an entry more than once while
            // generated files are changing during a scan.
            if (!visitedFiles.add(file.relativePath)) continue;
            visited++;
            yield ScanEvent(
              kind: ScanEventKind.file,
              visitedFiles: visited,
              file: file,
            );
          }
        }
      }
    }

    yield ScanEvent(kind: ScanEventKind.completed, visitedFiles: visited);
  }

  /// Sieht sich eine Datei an, ohne etwas zu melden.
  Future<({List<FileSystemEntity> entries, Object? error})> _list(
    Directory directory,
  ) async {
    try {
      return (
        entries: await directory.list(followLinks: false).toList(),
        error: null,
      );
    } on Object catch (error) {
      return (entries: <FileSystemEntity>[], error: error);
    }
  }

  ///
  /// Alles, was hier passiert, kann neben anderen Dateien passieren; gemeldet
  /// wird danach, einzeln und der Reihe nach.
  Future<({String path, ScannedFile? file, Object? error})> _look(
    File entity, {
    required String rootPath,
    ScannedFileStamp? isUnchanged,
  }) async {
    final path = entity.path;
    try {
      final name = p.basename(path);
      final stat = await entity.stat();
      final extension = p.extension(name).toLowerCase().replaceFirst('.', '');
      final relative = p.relative(entity.absolute.path, from: rootPath);
      if (relative == '..' || relative.startsWith('../')) {
        return (path: path, file: null, error: null);
      }
      final portableRelative = p.posix.joinAll(p.split(relative));
      final known =
          isUnchanged?.call(portableRelative, stat.size, stat.modified) ??
          false;
      return (
        path: path,
        file: ScannedFile(
          absolutePath: entity.absolute.path,
          relativePath: portableRelative,
          filename: name,
          extension: extension,
          size: stat.size,
          modifiedAt: stat.modified,
          mimeType: _mimeTypes[extension],
          unchanged: known,
          videoLength: known || !_videoExtensions.contains(extension)
              ? null
              : videoDuration(entity),
          videoEpisode: known || !_videoExtensions.contains(extension)
              ? null
              : parseVideoEpisode(name),
          audioMetadata: known
              ? null
              : await AudioTechnicalMetadataProbe.inspect(
                  entity,
                  extension,
                  stat.size,
                ),
        ),
        error: null,
      );
    } catch (error) {
      return (path: path, file: null, error: error);
    }
  }

  bool _isIgnoredDirectory(String name) {
    final normalized = name.toLowerCase();
    if (normalized.startsWith('.trash-')) return true;
    return ignoredDirectoryNames.any(
      (ignored) => ignored.toLowerCase() == normalized,
    );
  }

  bool _isIgnoredPath(String relative) => ignoredPaths.any(
    (ignored) => relative == ignored || relative.startsWith('$ignored/'),
  );
}

const _mimeTypes = <String, String>{
  'm4b': 'audio/mp4',
  'm4a': 'audio/mp4',
  'mp3': 'audio/mpeg',
  'flac': 'audio/flac',
  'ogg': 'audio/ogg',
  'opus': 'audio/opus',
  'wav': 'audio/wav',
  'mp4': 'video/mp4',
  'm4v': 'video/x-m4v',
  'mkv': 'video/x-matroska',
  'webm': 'video/webm',
  'mov': 'video/quicktime',
  'avi': 'video/x-msvideo',
  'wmv': 'video/x-ms-wmv',
  'flv': 'video/x-flv',
  'ts': 'video/mp2t',
  'm2ts': 'video/mp2t',
  'pdf': 'application/pdf',
  'epub': 'application/epub+zip',
  'zip': 'application/zip',
  'cbz': 'application/vnd.comicbook+zip',
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'png': 'image/png',
  'webp': 'image/webp',
};

const _videoExtensions = {
  'mp4',
  'm4v',
  'mkv',
  'webm',
  'mov',
  'avi',
  'wmv',
  'flv',
  'ts',
  'm2ts',
};
