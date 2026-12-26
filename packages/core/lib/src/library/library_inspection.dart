part of 'fundus_library.dart';

final class ContentHit {
  const ContentHit(this.workId, this.kind, this.snippet, [this.position]);
  final String workId, kind, snippet;
  final MediaPosition? position;
}

final class LibraryFinding {
  const LibraryFinding(
    this.workId,
    this.category,
    this.message, {
    this.otherId,
  });
  final String workId, category, message;
  final String? otherId;
}

extension LibraryInspection on FundusLibrary {
  /// Only immutable inputs cross the isolate boundary. Never send a live
  /// SQLite connection, and never write caches when examining a library.
  Future<T> inspect<T>(FutureOr<T> Function(FundusLibrary) action) {
    final path = root.path;
    final user = profileId;
    final info = manifest;
    return Isolate.run(() async {
      final folder = Directory(path);
      final reader = FundusLibrary._(
        root: folder,
        manifest: info,
        configuration: LibraryConfiguration(),
        openMode: LibraryOpenMode.readOnly,
        database: FundusDatabase.openFile(
          FundusLibrary._databaseFile(folder),
          readOnly: true,
          profileId: user,
        ),
      );
      try {
        return await action(reader);
      } finally {
        reader.close();
      }
    });
  }

  Future<({List<ContentHit> hits, int skipped, bool limited})> searchContent(
    String text,
    Set<String> visible, {
    int limit = 200,
  }) {
    return inspect((vault) => vault._search(text, visible, limit));
  }

  Future<ContentSearchResult> _search(
    String text,
    Set<String> visible,
    int limit, {
    _TextIndex? index,
    bool Function()? cancelled,
    void Function(ContentSearchResult)? progress,
  }) async {
    final vault = this;
    final query = text.trim().toLowerCase();
    var skipped = 0;
    final hits = <ContentHit>[];
    if (query.isEmpty || limit < 1) {
      return (hits: hits, skipped: 0, limited: false);
    }
    void match(String id, String kind, String body, [MediaPosition? at]) {
      if (hits.length >= limit) return;
      final index = body.toLowerCase().indexOf(query);
      if (index < 0) return;
      final start = (index - 50).clamp(0, body.length);
      final end = (index + query.length + 88).clamp(0, body.length);
      hits.add(
        ContentHit(
          id,
          kind,
          body.substring(start, end).replaceAll(RegExp(r'\s+'), ' '),
          at,
        ),
      );
    }

    final candidates = vault._database.annotationWorkIds().intersection(
      visible,
    );
    for (final id in candidates) {
      if (hits.length >= limit) break;
      final annotations = vault.loadAnnotations(id);
      for (final note in annotations.notes) {
        match(id, 'Notiz', note.markdown);
      }
      for (final mark in annotations.bookmarks) {
        match(
          id,
          'Lesezeichen',
          [?mark.label, ?mark.note, ?mark.mediaPosition.label].join(' · '),
          mark.mediaPosition.withFileId(mark.fileId),
        );
      }
      for (final mark in annotations.highlights) {
        match(
          id,
          'Markierung',
          [mark.quote, ?mark.note].join(' · '),
          mark.mediaPosition.withFileId(mark.fileId),
        );
      }
    }
    final canonical = await vault.root.resolveSymbolicLinks();
    final ids = visible.toList();
    var emitted = 0;
    void publish() {
      if (progress != null && emitted != hits.length) {
        progress((
          hits: List<ContentHit>.of(hits),
          skipped: skipped,
          limited: false,
        ));
        emitted = hits.length;
      }
    }

    publish();
    for (var start = 0; start < ids.length; start += 400) {
      if (hits.length >= limit || cancelled?.call() == true) break;
      final tracks = vault._database.searchFiles(
        ids.skip(start).take(400).toList(),
      );
      for (final track in tracks) {
        final id = track.workId;
        if (cancelled?.call() == true) break;
        if (hits.length >= limit) break;
        MediaPosition time(Duration t) => MediaPosition(
          kind: MediaPositionKind.time,
          fileId: track.fileId,
          numericValue: t.inMilliseconds / 1000,
        );
        final extension = p.extension(track.title).toLowerCase();
        final book = {
          '.epub',
          '.txt',
          '.md',
          '.markdown',
          '.htm',
          '.html',
        }.contains(extension);
        if (!book &&
            {
              '.mp3',
              '.m4a',
              '.m4b',
              '.flac',
              '.ogg',
              '.opus',
              '.mp4',
              '.mkv',
              '.wav',
            }.contains(extension)) {
          match(
            id,
            'Folge',
            p.basenameWithoutExtension(track.title),
            time(Duration.zero),
          );
        }
        if (track.path == null) continue;
        if (!book && !{'.mp3', '.m4a', '.m4b', '.mp4'}.contains(extension)) {
          continue;
        }
        try {
          final file = File(p.join(vault.root.path, track.path!));
          if (!p.isWithin(canonical, await file.resolveSymbolicLinks())) {
            skipped++;
            continue;
          }
          if (book) {
            if (await file.length() > 128 * 1024 * 1024) {
              skipped++;
              continue;
            }
            final chapters = index == null
                ? await FileTextSource.readOnWorker(file.path, track.title)
                : await index.candidates(file, track.title, id, query);
            for (final chapter in chapters) {
              if (cancelled?.call() == true) break;
              final doc = chapter.document;
              if (doc.paragraphs.isEmpty) continue;
              MediaPosition at(int index, double offset) => doc.positionFor(
                paragraphIndex: index,
                innerOffset: offset,
                fileId: track.fileId,
                chapterId: chapter.id,
              );
              match(id, 'Kapitel', chapter.title, at(0, 0));
              for (final result in doc.search(
                query,
                limit: limit - hits.length,
              )) {
                hits.add(
                  ContentHit(
                    id,
                    'Buchtext',
                    result.snippet,
                    at(result.paragraphIndex, result.innerOffset),
                  ),
                );
              }
              if (hits.length >= limit) break;
            }
          } else {
            for (final c
                in await const EmbeddedCoverExtractor().extractChapters(file)) {
              match(id, 'Kapitel', c.title, time(c.position));
            }
          }
        } on Object {
          skipped++;
        }
        publish();
      }
      publish();
      if (cancelled != null) await Future<void>.delayed(Duration.zero);
    }
    return (hits: hits, skipped: skipped, limited: hits.length >= limit);
  }

  Future<Map<String, List<LibraryPlaybackTrack>>> channelTracks(
    Set<String> ids,
  ) => inspect((vault) async {
    final result = <String, List<LibraryPlaybackTrack>>{};
    final root = await vault.root.resolveSymbolicLinks();
    for (final id in ids) {
      final items = <LibraryPlaybackTrack>[];
      for (final track in vault.playbackTracks(id)) {
        if (!track.isRemote && !await File(track.absolutePath).exists()) {
          continue;
        }
        if (track.isRemote || track.duration != null) {
          items.add(track);
          continue;
        }
        final file = File(track.absolutePath);
        Duration? time;
        try {
          if (p.isWithin(root, await file.resolveSymbolicLinks())) {
            time = videoDuration(file);
          }
        } on FileSystemException {
          /* report unknown duration in guide */
        }
        items.add(
          LibraryPlaybackTrack(
            fileId: track.fileId,
            relativePath: track.relativePath,
            absolutePath: track.absolutePath,
            title: track.title,
            index: track.index,
            duration: time,
            episode: track.episode,
            sizeBytes: track.sizeBytes,
            contentRevision: track.contentRevision,
            subtitles: track.subtitles,
            sourceId: track.sourceId,
          ),
        );
      }
      result[id] = items;
    }
    return result;
  });

  Future<List<LibraryFinding>> checkLibrary(
    Set<String> visible, {
    bool compareFiles = true,
  }) => inspect((vault) async {
    final results = <LibraryFinding>[];
    final grouped = <int, List<({String id, File file})>>{};
    final titles = <String, String>{};
    final external = <String, String>{};
    final series = <String, Map<int, String>>{};
    final missing = vault._database.missingContentFiles();
    final root = await vault.root.resolveSymbolicLinks();
    for (final work in vault.listWorks(includeMissing: true)) {
      final id = work.id;
      if (!visible.contains(id)) continue;
      void add(String kind, String message, [String? other]) =>
          results.add(LibraryFinding(id, kind, message, otherId: other));
      for (final file in missing[id] ?? const <String>[]) {
        add('Verwaister Eintrag', 'Datei fehlt · $file');
      }
      if (work.fileCount == 0 || work.status == 'missing') {
        add('Fehlendes Werk', 'Keine erreichbare Inhaltsdatei im Index.');
      }
      if (work.title.trim().isEmpty ||
          (work.author.trim().isEmpty &&
              work.authors.isEmpty &&
              {'audiobook', 'book', 'ebook'}.contains(work.kind))) {
        add('Metadaten', 'Titel oder Urheber fehlt.');
      }
      final key = [
        work.kind,
        work.title,
        work.author,
        work.seriesSequence,
      ].join('|').toLowerCase();
      if (titles.containsKey(key)) {
        add(
          'Mögliche Dublette',
          'Gleicher Titel, Typ, Urheber und Band.',
          titles[key],
        );
      }
      titles[key] = id;
      for (final entry in work.externalIds.entries) {
        if (entry.value.trim().isEmpty) continue;
        final key = '${entry.key}:${entry.value}';
        if (external.containsKey(key)) {
          add(
            'Metadaten',
            'Dieselbe externe Kennung für mehrere Werke · ${entry.key}',
            external[key],
          );
        }
        external[key] = id;
      }
      final seq = work.seriesSequence;
      if (seq != null &&
          seq > 0 &&
          seq == seq.round() &&
          work.series?.isNotEmpty == true) {
        final volumes = series.putIfAbsent(
          '${work.kind}|${work.series}',
          () => {},
        );
        if (volumes.containsKey(seq.toInt())) {
          add(
            'Metadaten',
            'Doppelte Bandnummer ${seq.toInt()}',
            volumes[seq.toInt()],
          );
        }
        volumes[seq.toInt()] = id;
      }
      if (work.sourceId == FundusDatabase.localSourceId) {
        try {
          final file = File(
            p.join(
              vault._workSidecarDirectory(work.sourcePath).path,
              'meta.yaml',
            ),
          );
          if (await file.exists()) {
            if (!p.isWithin(root, await file.resolveSymbolicLinks()) ||
                await file.length() > 4 * 1024 * 1024) {
              add(
                'Begleitdatei',
                'meta.yaml liegt außerhalb der Bibliothek oder ist größer als 4 MiB.',
              );
            } else {
              final meta = loadYaml(await file.readAsString());
              if (meta is! Map ||
                  (meta['title'] != null && meta['title'] is! String)) {
                add('Begleitdatei', 'Ungültiger Aufbau von meta.yaml.');
              }
            }
          }
        } on Object {
          add(
            'Begleitdatei',
            'meta.yaml ist nicht lesbar oder enthält fehlerhaftes YAML.',
          );
        }
      }
      final annotations = vault.loadAnnotations(id);
      final fileIds = vault.contentFiles(id).map((f) => f.fileId).toSet();
      final orphans =
          [
                ...annotations.bookmarks.map((e) => e.fileId),
                ...annotations.highlights.map((e) => e.fileId),
                ...annotations.ratings.map((e) => e.fileId),
                vault.loadProgress(id)?.fileId,
              ]
              .whereType<String>()
              .where((s) => s.isNotEmpty && !fileIds.contains(s))
              .length;
      if (orphans > 0) {
        add('Zuordnung', 'Stände oder Marken ohne passende Datei · $orphans');
      }
      final episodes = <int, Set<int>>{};
      for (final track in vault.playbackTracks(id)) {
        final episode = track.episode;
        if (episode != null && !episode.special) {
          final numbers = episodes.putIfAbsent(episode.season, () => {});
          final end = (episode.episodeEnd ?? episode.episode).clamp(
            episode.episode,
            episode.episode + 500,
          );
          for (var n = episode.episode; n <= end; n++) {
            if (!numbers.add(n)) {
              add(
                'Metadaten',
                'Staffel ${episode.season} · Folge $n mehrfach vorhanden.',
              );
            }
          }
        }
        if (track.isRemote || work.sourceId != FundusDatabase.localSourceId) {
          continue;
        }
        final file = File(track.absolutePath);
        try {
          if (!p.isWithin(root, await file.resolveSymbolicLinks())) {
            add(
              'Pfad prüfen',
              'Verweis außerhalb der Bibliothek · ${track.title}',
            );
            continue;
          }
          final length = await file.length();
          if (length == 0) {
            add('Dateischaden', 'Leere Datei · ${track.title}');
            continue;
          }
          if (length != track.sizeBytes && track.sizeBytes > 0) {
            add(
              'Größe geändert',
              'Index und Datei weichen ab · ${track.title}',
            );
          }
          if (compareFiles) (grouped[length] ??= []).add((id: id, file: file));
          if ({
            '.cbz',
            '.epub',
            '.zip',
          }.contains(p.extension(file.path).toLowerCase())) {
            final input = InputFileStream(file.path);
            try {
              final archive = ZipDecoder().decodeStream(input);
              if (archive.isEmpty) throw const FormatException();
              if (compareFiles) {
                var expanded = 0;
                for (final entry in archive.where((e) => e.isFile)) {
                  expanded += entry.size;
                  if (entry.size > 32 * 1024 * 1024 ||
                      expanded > 512 * 1024 * 1024) {
                    add(
                      'Teilprüfung',
                      'Archiv über der Prüfgrenze · ${track.title}',
                    );
                    break;
                  }
                  if (entry.crc32 != null &&
                      getCrc32(entry.content) != entry.crc32) {
                    throw const FormatException();
                  }
                  entry.clear();
                }
              }
            } on Object {
              add(
                'Dateischaden',
                'Archiv nicht lesbar oder Prüfsumme falsch · ${track.title}',
              );
            } finally {
              input.close();
            }
          }
        } on FileSystemException {
          add('Nicht erreichbar', track.title);
        }
      }
      for (final e in episodes.entries) {
        for (final gap in _gaps(e.value, first: 1)) {
          add('Fehlende Folgen', 'Staffel ${e.key} · $gap');
        }
      }
    }
    for (final entry in series.values) {
      for (final gap in _gaps(entry.keys)) {
        results.add(LibraryFinding(entry.values.first, 'Fehlende Bände', gap));
      }
    }
    for (final files in grouped.values.where((g) => g.length > 1)) {
      final fingerprints = <String, ({String id, File file})>{};
      for (final item in files) {
        try {
          final digest = (await sha256.bind(item.file.openRead()).first)
              .toString();
          final same = fingerprints[digest];
          if (same != null && same.file.path != item.file.path) {
            results.add(
              LibraryFinding(
                item.id,
                'Identischer Inhalt',
                '${p.basename(item.file.path)} · ${p.basename(same.file.path)}',
                otherId: same.id,
              ),
            );
          }
          fingerprints[digest] = item;
        } on FileSystemException {
          results.add(
            LibraryFinding(item.id, 'Nicht lesbar', p.basename(item.file.path)),
          );
        }
      }
    }
    return results;
  });
}

Iterable<String> _gaps(Iterable<int> values, {int? first}) sync* {
  final numbers = values.toList()..sort();
  if (numbers.isEmpty) return;
  var expected = first ?? numbers.first;
  for (final n in numbers) {
    if (n > expected) {
      yield n == expected + 1
          ? '$expected fehlt'
          : '$expected bis ${n - 1} fehlen';
    }
    expected = n + 1;
  }
}
