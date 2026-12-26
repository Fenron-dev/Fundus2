part of 'fundus_library.dart';

typedef ContentSearchResult = ({
  List<ContentHit> hits,
  int skipped,
  bool limited,
});

/// A short-lived worker per open search view. No clear text is persisted.
/// Each query obtains a fresh read-only handle for the current profile.
class ContentSearchSession {
  ContentSearchSession(FundusLibrary vault) {
    final path = vault.root.path;
    final profile = vault.profileId;
    final manifest = vault.manifest;
    final ready = ReceivePort();
    _port = Isolate.spawn(_serve, (ready.sendPort, path, profile, manifest))
        .then((_) async => await ready.first as SendPort)
        .whenComplete(ready.close);
  }

  late final Future<SendPort> _port;
  int _generation = 0;
  bool _closed = false;
  ReceivePort? _messages;
  int get indexedFiles => _indexedFiles;
  int _indexedFiles = 0;

  void cancel() {
    _messages?.close();
    _messages = null;
    final generation = ++_generation;
    if (!_closed) unawaited(_port.then((port) => port.send(generation)));
  }

  Stream<ContentSearchResult> search(
    String text,
    Set<String> visible, {
    int limit = 200,
  }) async* {
    if (_closed) return;
    cancel();
    final generation = _generation;
    final worker = await _port;
    if (_closed || generation != _generation) return;
    final results = ReceivePort();
    _messages = results;
    worker.send((generation, text, visible, limit, results.sendPort));
    try {
      await for (final message in results) {
        if (_closed || generation != _generation) return;
        if (message is int) {
          _indexedFiles = message;
          return;
        }
        if (message is! ContentSearchResult) {
          throw StateError('Inhaltssuche fehlgeschlagen.');
        }
        yield message;
      }
    } finally {
      if (identical(_messages, results)) cancel();
    }
  }

  void close() {
    if (_closed) return;
    cancel();
    _closed = true;
    unawaited(_port.then((port) => port.send(null)));
  }

  static Future<void> _serve(
    (SendPort, String, String, LibraryManifest) init,
  ) async {
    final (reply, path, user, manifest) = init;
    final input = ReceivePort();
    final index = _TextIndex();
    var generation = 0;
    var active = Future<void>.value();
    reply.send(input.sendPort);
    await for (final event in input) {
      if (event == null) {
        generation++;
        break;
      }
      if (event is int) {
        generation = event;
        continue;
      }
      final (token, query, visible, limit, results) =
          event as (int, String, Set<String>, int, SendPort);
      generation = token;
      active = active.then((_) async {
        if (generation != token) return;
        FundusLibrary? reader;
        try {
          index.restrictTo(visible);
          final folder = Directory(path);
          reader = FundusLibrary._(
            root: folder,
            manifest: manifest,
            configuration: LibraryConfiguration(),
            openMode: LibraryOpenMode.readOnly,
            database: FundusDatabase.openFile(
              FundusLibrary._databaseFile(folder),
              readOnly: true,
              profileId: user,
            ),
          );
          final result = await reader._search(
            query,
            visible,
            limit,
            index: index,
            cancelled: () => generation != token,
            progress: results.send,
          );
          if (generation == token) results.send(result);
          results.send(index.parsed);
        } on Object {
          results.send('failed');
        } finally {
          reader?.close();
        }
      });
    }
    await active;
    index.close();
    input.close();
  }
}

/// Trigram full-text matching selects candidate chapters. The normal reflow
/// search still builds snippets and anchors and handles short search terms.
class _TextIndex {
  final _db = sqlite.sqlite3.openInMemory();
  final _files =
      <
        String,
        ({String work, String stamp, int size, List<TextChapter> chapters})
      >{};
  static const _budget = 8 * 1024 * 1024;
  int _size = 0;
  int parsed = 0;
  bool _fts = false;
  _TextIndex() {
    try {
      _db.execute(
        "CREATE VIRTUAL TABLE content USING fts5(path UNINDEXED,idx UNINDEXED,body,tokenize='trigram')",
      );
      _fts = true;
    } on sqlite.SqliteException {
      // Older OS SQLite versions can still reuse parsed chapters.
    }
  }

  void restrictTo(Set<String> visible) {
    for (final path
        in _files.keys
            .where((p) => !visible.contains(_files[p]!.work))
            .toList()) {
      _drop(path);
    }
  }

  void _drop(String path) {
    final item = _files.remove(path);
    if (item == null) return;
    _size -= item.size;
    if (_fts) _db.execute('DELETE FROM content WHERE path=?', [path]);
  }

  Future<List<TextChapter>> candidates(
    File file,
    String title,
    String work,
    String query,
  ) async {
    final stat = await file.stat();
    final stamp =
        '${stat.size}:${stat.modified.microsecondsSinceEpoch}:${stat.changed.microsecondsSinceEpoch}';
    final path = file.path;
    var cached = _files[path];
    if (cached == null || cached.stamp != stamp || cached.work != work) {
      _drop(path);
      final chapters = await FileTextSource.readOnWorker(path, title);
      parsed++;
      final size = chapters.fold<int>(
        0,
        (n, c) => n + c.title.length + c.document.totalCharacters,
      );
      if (size > _budget) return chapters;
      while (_size + size > _budget || _files.length >= 256) {
        _drop(_files.keys.first);
      }
      if (_fts) {
        _db.execute('BEGIN');
        try {
          for (final (i, chapter) in chapters.indexed) {
            final body = [
              chapter.title,
              ...chapter.document.paragraphs.map((p) => p.text),
            ].join('\n').toLowerCase();
            _db.execute('INSERT INTO content(path,idx,body) VALUES(?,?,?)', [
              path,
              i,
              body,
            ]);
          }
          _db.execute('COMMIT');
        } on sqlite.SqliteException {
          _db.execute('ROLLBACK');
          _fts = false;
        }
      }
      _files[path] = cached = (
        work: work,
        stamp: stamp,
        size: size,
        chapters: chapters,
      );
      _size += size;
    }
    if (!_fts || query.runes.length < 3 || query.contains('\u0000')) {
      return cached.chapters;
    }
    final phrase = '"${query.replaceAll('"', '""')}"';
    final matches = _db.select(
      'SELECT idx FROM content WHERE path=? AND body MATCH ? ORDER BY idx',
      [path, phrase],
    );
    return [for (final row in matches) cached.chapters[row['idx'] as int]];
  }

  void close() => _db.close();
}
