import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:fundus_core/fundus_core.dart';

import '../app/fundus_log.dart';
import 'work_view.dart';

enum LibraryStatus { idle, opening, ready, scanning, failed }

/// The one way the interface reaches the catalogue.
///
/// Every list, filter, sort and search is a query against the local index —
/// there is no HTTP in the scroll path, and no screen knows whether a work
/// came from this disk or from a peer. When peer catalogues are mirrored in,
/// they land in these same tables and nothing above this class changes.
class LibraryController extends ChangeNotifier {
  LibraryController();

  FundusLibrary? _library;
  ScanCancellationToken? _scanToken;

  LibraryStatus _status = LibraryStatus.idle;
  Future<void> _openQueue = Future<void>.value();
  bool _recovering = false;
  bool _disposed = false;
  int _openGeneration = 0;
  String? _error;
  List<WorkView> _works = const [];
  Map<String, int> _byId = const {};
  String profileName = 'Standard';
  Future<void> switchProfile(String id) async {
    final old = _library;
    if (old == null || _status != LibraryStatus.ready || _recovering) {
      throw StateError('Die Bibliothek ist beschäftigt.');
    }
    final names = await old.profiles();
    if (!names.containsKey(id) || !identical(old, _library)) {
      throw StateError('Profil nicht verfügbar.');
    }
    if (id == old.profileId) {
      profileName = names[id]!;
      notifyListeners();
      return;
    }
    final next = await FundusLibrary.open(old.root, profileId: id);
    try {
      final snapshot = await next.catalogueSnapshot();
      if (_disposed ||
          !identical(old, _library) ||
          _status != LibraryStatus.ready) {
        throw StateError('Bibliothek gewechselt.');
      }
      _install(snapshot.works, snapshot.publicTags, snapshot.sources);
    } catch (_) {
      await next.shutdown();
      rethrow;
    }
    _library = next;
    profileName = names[id]!;
    notifyListeners();
    await old.shutdown();
  }

  List<LibrarySource> _sources = const [];
  LibraryIndexEvent? _scanProgress;
  LibraryIndexEvent? _lastResult;
  List<MetadataImportConflict> _metadataConflicts = const [];
  DateTime? _lastCheckedAt;
  bool _lastScanWasFull = false;
  Map<String, int> _lastRootCounts = const {};
  Map<String, int> _worksPerMediaType = const {};
  Map<String, int> _worksPerSource = const {};
  Map<String, Map<String, int>> _worksPerSourceMediaType = const {};
  Map<String, int> _worksPerMediaRoot = const {};
  int _unassignedWorks = 0;

  /// Works this must not hand out at all.
  ///
  /// Set by the scope from the protection mode. It sits here rather than in
  /// each screen because this is the one funnel every list, count, search and
  /// „Fortsetzen" comes through — a rule applied in twelve places is a rule
  /// that will be forgotten in one of them.
  bool Function(WorkView work)? hides;
  bool includeProtectedTags = true;
  void Function(FundusLibrary replacement)? onHandleRecovered;
  Future<void> Function(Set<String> workIds)? prepareContentSubscriptions;

  LibraryStatus get status => _status;
  String? get error => _error;
  List<WorkView> get works => _works;

  /// Filter before handing events or counts to any UI, including snoozed and
  /// hidden history. Never expose titles from the unfiltered portable store.
  List<ContentUpdateEvent> get contentUpdates {
    final visible = _works
        .where((work) => !(hides?.call(work) ?? false))
        .map((work) => work.id)
        .toSet();
    return _library?.contentUpdates
            .where((event) => visible.contains(event.file.workId))
            .toList(growable: false) ??
        const [];
  }

  Future<void> setContentSubscription(String workId, bool subscribed) async {
    final library = _library;
    if (library == null || workById(workId) == null) return;
    if (subscribed) await prepareContentSubscriptions?.call({workId});
    if (!identical(_library, library)) return;
    await library.setContentSubscription(workId, subscribed);
    if (!_disposed && identical(_library, library)) notifyListeners();
  }

  Future<void> subscribeStartedContentWorks() async {
    final library = _library;
    if (library == null) return;
    final ids = {
      for (final work in _works)
        if (work.hasProgress) work.id,
    };
    await prepareContentSubscriptions?.call(ids);
    if (!identical(_library, library)) return;
    await library.subscribeContentWorks(ids);
    if (!_disposed && identical(_library, library)) notifyListeners();
  }

  Future<void> setContentUpdateDisposition(
    String id,
    ContentUpdateDisposition disposition,
  ) async {
    final library = _library;
    if (library == null || !contentUpdates.any((event) => event.id == id)) {
      return;
    }
    await library.setContentUpdateDisposition(id, disposition);
    if (!_disposed && identical(_library, library)) notifyListeners();
  }

  /// How many works each media type holds, and how many belong to no type.
  ///
  /// Worked out when the list changes rather than when something asks. The
  /// navigation column asks on every build, and every build used to walk the
  /// whole catalogue twice — with the interface rebuilding on any change at
  /// all, that is two passes over every work for a moved slider.
  Map<String, int> get worksPerMediaType => _worksPerMediaType;

  Map<String, int> get worksPerSource => _worksPerSource;

  /// Visible local works, classified by exactly the scanner's root rules.
  Map<String, int> get worksPerMediaRoot => _worksPerMediaRoot;

  /// Counts used by the expandable source shelf in the navigation. The inner
  /// map is deliberately derived from the already filtered work list, so
  /// protected or locally hidden sources never leak a count into navigation.
  Map<String, Map<String, int>> get worksPerSourceMediaType =>
      _worksPerSourceMediaType;
  int get unassignedWorkCount => _unassignedWorks;
  List<LibrarySource> get sources => _sources;
  LibraryIndexEvent? get scanProgress => _scanProgress;

  /// What the last finished pass found, for the one line that reports it.
  LibraryIndexEvent? get lastResult => _lastResult;
  List<MetadataImportConflict> get metadataConflicts => _metadataConflicts;
  DateTime? get lastCheckedAt => _lastCheckedAt;
  bool get lastScanWasFull => _lastScanWasFull;
  FundusLibrary? get library => _library;

  /// Top-level folders the last scan walked past because no media area claims
  /// their name.
  ///
  /// The scanner only indexes below configured folders, so an area called
  /// "Anime" or a "Webnovels" folder later renamed to "Light Novels" simply
  /// yields nothing. Silence would be the worst answer; these folders are
  /// offered for assignment instead.
  Map<String, int> get unassignedFolders {
    final library = _library;
    if (library == null || _lastRootCounts.isEmpty) return const {};
    final known = library.configuredRootNames;
    return {
      for (final entry in _lastRootCounts.entries)
        if (entry.value > 0 &&
            !known.contains(entry.key.toLowerCase()) &&
            !_ignoredFolders.contains(entry.key.toLowerCase()))
          entry.key: entry.value,
    };
  }

  static const _ignoredFolders = {
    '.library',
    '_fundus',
    '(root)',
    '.ds_store',
    '\$recycle.bin',
    'system volume information',
  };

  /// Assigns a folder to a media area and reads the library in again — the
  /// choice is stored with the vault, not with this device.
  Future<void> assignFolder(
    String folder,
    String configurationKind, {
    bool sensitive = false,
    String? displayName,
  }) async {
    final library = _library;
    if (library == null) return;
    await library.assignMediaRoot(
      folder: folder,
      kind: configurationKind,
      sensitive: sensitive,
      displayName: displayName,
    );
    await scan();
  }

  bool get isOpen => _library != null;
  bool get isScanning => _status == LibraryStatus.scanning;

  String get displayName {
    final source = _sources.where((s) => s.isVault).firstOrNull;
    if (source != null && source.displayName.isNotEmpty) {
      return source.displayName;
    }
    final path = _library?.root.path;
    return path == null
        ? 'Keine Bibliothek'
        : path.split(Platform.pathSeparator).last;
  }

  String get locationLabel {
    final path = _library?.root.path;
    if (path == null) return '';
    return '$path · ${_works.length} Werke';
  }

  /// Opens an existing vault, or creates one in an empty folder.
  /// How long to wait for a folder to answer before giving up on it.
  ///
  /// A vault on a network share that is not mounted does not fail — it
  /// blocks, in a native call, for as long as the operating system feels
  /// like. Waiting forever looks exactly like working, which is the worst
  /// thing an opening library can look like.
  static const reachTimeout = Duration(seconds: 6);

  Future<void> open(Directory root, {bool createIfMissing = false}) {
    // A shell-vault connection and a user tapping a recent vault can arrive
    // at the same time. Serialising them prevents the second open from
    // closing the database while the first mirror is still using it.
    final operation = _openQueue.then(
      (_) => _openNow(root, createIfMissing: createIfMissing),
    );
    _openQueue = operation.catchError((_) {});
    return operation;
  }

  Future<void> _openNow(Directory root, {required bool createIfMissing}) async {
    final generation = ++_openGeneration;
    bool stale() => _disposed || generation != _openGeneration;
    void failed() {
      unawaited(_library?.shutdown());
      _library = null;
      _works = const [];
      _raw = {};
      _publicTags = {};
      _sources = const [];
      _countWorks();
    }

    _status = LibraryStatus.opening;
    _error = null;
    // Conflicts belong to the vault that produced them. Never offer one after
    // the user has switched to a different library (or an open has failed).
    _metadataConflicts = const [];
    notifyListeners();
    try {
      final answers = await _answers(root);
      if (stale()) return;
      if (!answers && !createIfMissing) {
        failed();
        _error = _unreachableMessage(root);
        _status = LibraryStatus.failed;
        notifyListeners();
        return;
      }
      // Re-opening the same vault is a no-op. In particular, tapping a peer
      // twice must not close the live database just to create an identical
      // second handle.
      if (_library != null &&
          _library!.root.path == root.path &&
          _library!.isUsable) {
        _metadataConflicts = await _library!.loadPendingMetadataConflicts();
        await _reloadInBackground();
        if (stale()) return;
        _status = LibraryStatus.ready;
        notifyListeners();
        return;
      }
      final opened =
          await (createIfMissing
                  ? FundusLibrary.create(root)
                  : FundusLibrary.open(root))
              .timeout(reachTimeout);
      // `close()` may have been requested while the filesystem was opening.
      // Do not install a handle after that request; close only the newly
      // opened instance and leave the controller empty.
      if (_disposed || generation != _openGeneration) {
        opened.close();
        return;
      }
      await _library?.shutdown();
      if (stale()) {
        await opened.shutdown();
        return;
      }
      _works = const [];
      _raw = {};
      _byId = const {};
      _library = opened;
      profileName = 'Standard';
      try {
        profileName =
            (await opened.profiles())[opened.profileId] ?? profileName;
      } on Object {
        /* optional profile labels */
      }
      _metadataConflicts = await opened.loadPendingMetadataConflicts();
      await _reloadInBackground();
      if (stale()) return;
      _status = LibraryStatus.ready;
    } on TimeoutException {
      if (stale()) return;
      failed();
      _error = _unreachableMessage(root);
      _status = LibraryStatus.failed;
    } on Object catch (failure) {
      if (stale()) return;
      failed();
      _error = failure is FileSystemException
          ? failure.message
          : failure.toString();
      _status = LibraryStatus.failed;
    }
    notifyListeners();
  }

  /// Whether the folder answers at all, within a bounded wait.
  ///
  /// The wait is what matters: the call itself may still be sitting in the
  /// kernel afterwards, but this side has stopped pretending to work.
  Future<bool> _answers(Directory root) async {
    try {
      return await root.exists().timeout(reachTimeout);
    } on Object {
      return false;
    }
  }

  /// Says the one thing worth saying, and the likeliest reason.
  static String _unreachableMessage(Directory root) =>
      'Der Ordner „${root.path}" antwortet nicht. Liegt er auf einer '
      'Netzfreigabe, muss die erst verbunden sein — im Finder einmal '
      'öffnen genügt.';

  void close() {
    _openGeneration++;
    _scanToken?.cancel();
    unawaited(_library?.shutdown());
    _library = null;
    _raw = {};
    _publicTags = {};
    _works = const [];
    _countWorks();
    _sources = const [];
    _metadataConflicts = const [];
    _status = LibraryStatus.idle;
    notifyListeners();
  }

  /// Indexes the vault. The scan is interruptible and resumable — with a
  /// hundred thousand files it has to be.
  ///
  /// [full] re-reads everything; without it this is a check that only touches
  /// what changed. [subtree] narrows it to one folder.
  Future<void> scan({bool full = false, String? subtree}) async {
    final library = _library;
    if (library == null || _status == LibraryStatus.scanning) return;
    final token = ScanCancellationToken();
    _scanToken = token;
    _status = LibraryStatus.scanning;
    _scanProgress = null;
    _lastScanWasFull = full;
    notifyListeners();
    final span = FundusLog.instance.start('library.scan', {
      'full': full,
      'folder': ?subtree,
    });
    try {
      // A file counter that moves faster than an eye can read it is not
      // worth a rebuild of the whole interface. Every file still counts; the
      // screens hear about it four times a second, and always at the end.
      var told = DateTime.now();
      await for (final event in library.index(
        cancellationToken: token,
        full: full,
        subtree: subtree,
      )) {
        _scanProgress = event;
        if (event.rootCounts.isNotEmpty) _lastRootCounts = event.rootCounts;
        final settled =
            event.phase == LibraryIndexPhase.completed ||
            event.phase == LibraryIndexPhase.cancelled;
        if (settled) {
          _lastResult = event.phase == LibraryIndexPhase.completed
              ? event
              : null;
          if (event.phase == LibraryIndexPhase.completed &&
              event.metadataConflicts.isNotEmpty) {
            final merged = {
              for (final conflict in _metadataConflicts)
                '${conflict.workId}:${conflict.sourcePath}': conflict,
            };
            for (final conflict in event.metadataConflicts) {
              merged['${conflict.workId}:${conflict.sourcePath}'] = conflict;
            }
            _metadataConflicts = merged.values.toList();
            await library.savePendingMetadataConflicts(_metadataConflicts);
          }
          await _reloadInBackground();
        }
        final now = DateTime.now();
        if (!settled &&
            now.difference(told) < const Duration(milliseconds: 250)) {
          continue;
        }
        told = now;
        notifyListeners();
      }
      _status = LibraryStatus.ready;
      _lastCheckedAt = DateTime.now();
      span.done({
        'files': _lastResult?.fileCount ?? 0,
        'changed_files': _lastResult?.changedFileCount ?? 0,
        'changed_works': _lastResult?.changedWorkCount ?? 0,
      });
    } on Object catch (failure) {
      span.failed(failure);
      _error = failure.toString();
      _status = LibraryStatus.failed;
    } finally {
      _scanToken = null;
      notifyListeners();
    }
  }

  /// Whether now is a bad moment to walk the whole folder.
  ///
  /// Set by the scope from what is open. A check is cheap next to a full
  /// re-read and still not free — over a network share it is thousands of
  /// round trips — and doing it under a playing film is the one place where
  /// the cost lands on something somebody is watching.
  bool Function()? busyElsewhere;

  /// Looks for changes without being asked.
  ///
  /// A library nobody touched costs one walk of the tree; there is no reason
  /// to make someone press a button to find out that a series they copied in
  /// half an hour ago exists. It stays quiet when a scan is already running,
  /// when something is being played or read, and when the last check is
  /// recent.
  ///
  /// „Recent" is deliberately long. On a desktop, every return of window
  /// focus counts as coming back to the app — clicking away to the Finder and
  /// back would otherwise start a walk of the whole vault, which is exactly
  /// the interruption this was supposed to save people.
  Future<void> checkForChanges({bool force = false}) async {
    if (_library == null || _status == LibraryStatus.scanning) return;
    if (!force) {
      if (busyElsewhere?.call() ?? false) {
        FundusLog.instance.write(LogLevel.debug, 'library.check.deferred');
        return;
      }
      if (_lastCheckedAt != null &&
          DateTime.now().difference(_lastCheckedAt!) < recheckAfter) {
        return;
      }
    }
    await scan();
  }

  /// How long a check stays good enough that another one is not worth it.
  static const recheckAfter = Duration(minutes: 30);

  void cancelScan() => _scanToken?.cancel();

  Future<void> resolveMetadataConflict(
    MetadataImportConflict conflict,
    Iterable<String> importedFields,
  ) async {
    final library = _library;
    if (library == null) return;
    if (importedFields.isNotEmpty) {
      await library.resolveMetadataImportConflict(conflict, importedFields);
      refreshWork(conflict.workId);
    }
    await dismissMetadataConflict(conflict);
  }

  /// Takes over metadata and watched marks from a Plex database that was
  /// read beforehand. Deviations from decisions made here join the conflicts
  /// waiting for review, exactly like a sidecar's after a scan.
  Future<PlexImportReport?> importFromPlex(
    List<PlexItem> items, {
    bool watchState = true,
  }) async {
    final library = _library;
    if (library == null || library.isReadOnly) return null;
    final report = await library.importPlexLibrary(
      items,
      watchState: watchState,
    );
    if (report.conflicts.isNotEmpty) {
      final merged = {
        for (final conflict in _metadataConflicts)
          '${conflict.workId}:${conflict.sourcePath}': conflict,
        for (final conflict in report.conflicts)
          '${conflict.workId}:${conflict.sourcePath}': conflict,
      };
      _metadataConflicts = merged.values.toList(growable: false);
      await library.savePendingMetadataConflicts(_metadataConflicts);
    }
    await _reloadInBackground();
    notifyListeners();
    return report;
  }

  Future<void> dismissMetadataConflict(MetadataImportConflict conflict) async {
    _metadataConflicts = _metadataConflicts
        .where((candidate) => !identical(candidate, conflict))
        .toList(growable: false);
    notifyListeners();
    await _library?.savePendingMetadataConflicts(_metadataConflicts);
  }

  /// Reads the whole catalogue again. For after a scan, and little else.
  void refresh() {
    if (_library == null) return;
    _catalogueVersion++;
    _reload();
    notifyListeners();
  }

  /// Brings one work up to date, and leaves the rest of the catalogue alone.
  ///
  /// Playing or reading something changes exactly one row — its position, its
  /// „zuletzt geöffnet". Refreshing the whole list for that meant re-reading
  /// twelve thousand works, which on a vault over a network share is several
  /// seconds of database pages between pressing play and anything happening.
  void refreshWork(String workId) {
    _editsDuringRead?.add(workId);
    final library = _library;
    if (library == null) return;
    final index = _byId[workId] ?? -1;
    final summary = library.workSummary(workId);
    if (summary != null) {
      _raw[workId] = summary;
    } else {
      _raw.remove(workId);
    }
    if (summary == null) {
      if (index < 0) return;
      final rest = [..._works]..removeAt(index);
      _works = List.unmodifiable(rest);
      _countWorks();
      notifyListeners();
      return;
    }
    final visibleSummary = includeProtectedTags
        ? summary
        : summary.withPictures(
            coverPath: summary.coverPath,
            backdropPath: summary.backdropPath,
            tags: summary.tags
                .where((tag) => !library.isTagProtected(tag))
                .toList(),
          );
    final view = WorkView.fromSummary(visibleSummary);
    if (hides?.call(view) ?? false) {
      if (index < 0) return;
      final rest = [..._works]..removeAt(index);
      _works = List.unmodifiable(rest);
      _countWorks();
      notifyListeners();
      return;
    }
    final recount =
        index < 0 ||
        _works[index].kind != view.kind ||
        _works[index].summary.sourceId != view.summary.sourceId ||
        _works[index].summary.sourcePath != view.summary.sourcePath;
    final next = [..._works];
    if (index < 0) {
      next.add(view);
    } else {
      next[index] = view;
    }
    _works = List.unmodifiable(next);
    if (recount) _countWorks();
    notifyListeners();
  }

  WorkView? workById(String id) {
    final index = _byId[id];
    return index == null || index >= _works.length ? null : _works[index];
  }

  /// Reopens a failed active handle without changing the user's selection.
  /// Retain the old handle until a replacement is actually available.
  Future<bool> recover({bool force = false}) async {
    final previous = _library;
    if (_disposed || _recovering || previous == null || isScanning) {
      return false;
    }
    if (!force && previous.isUsable) return true;
    _recovering = true;
    try {
      if (!await _answers(previous.root)) return false;
      final opened = await FundusLibrary.open(
        previous.root,
        profileId: previous.profileId,
      ).timeout(reachTimeout);
      if (_disposed || !identical(_library, previous)) {
        await opened.shutdown();
        return false;
      }
      _library = opened;
      await previous.shutdown();
      onHandleRecovered?.call(opened);
      await _reloadInBackground();
      _status = LibraryStatus.ready;
      _error = null;
      FundusLog.instance.info('library.recovered');
      notifyListeners();
      return true;
    } on Object catch (error) {
      FundusLog.instance.warn('library.recovery', {
        'error_type': error.runtimeType.toString(),
      });
      return false;
    } finally {
      _recovering = false;
    }
  }

  int _catalogueVersion = 0;
  Set<String>? _editsDuringRead;
  Map<String, LibraryWorkSummary> _raw = {};
  Set<String> _publicTags = {};

  /// Lock immediately using the most recent snapshot, without SMB I/O.
  void applyVisibility() {
    if (_library == null) return;
    _install(_raw.values.toList(), _publicTags, _sources);
    notifyListeners();
  }

  Future<void> _reloadInBackground() async {
    final vault = _library;
    if (vault == null) return;
    final version = ++_catalogueVersion;
    final changes = _editsDuringRead = <String>{};
    try {
      final data = await vault.catalogueSnapshot();
      if (_disposed ||
          !identical(vault, _library) ||
          version != _catalogueVersion) {
        return;
      }
      if (changes.isEmpty) {
        _install(data.works, data.publicTags, data.sources);
      } else {
        final updated = {for (final row in data.works) row.id: row};
        for (final id in changes) {
          final current = vault.workSummary(id);
          if (current == null) {
            updated.remove(id);
          } else {
            updated[id] = current;
          }
        }
        _install(
          updated.values.toList(),
          vault.listTags().toSet(),
          data.sources,
        );
      }
    } finally {
      if (identical(_editsDuringRead, changes)) _editsDuringRead = null;
    }
  }

  Future<void> refreshAsync() async {
    await _reloadInBackground();
    if (!_disposed) notifyListeners();
  }

  void _reload() {
    _catalogueVersion++;
    final library = _library;
    if (library == null) return;
    // `includeMissing` on purpose: a file that is gone is a state to show, not
    // a row to hide — the origin mark says "nicht erreichbar" and the work
    // keeps its notes, rating and progress.
    _install(
      library.listWorks(includeMissing: true),
      library.listTags().toSet(),
      library.listSources(),
    );
  }

  void _install(
    List<LibraryWorkSummary> summaries,
    Set<String> tags,
    List<LibrarySource> sources,
  ) {
    _raw = {for (final work in summaries) work.id: work};
    _publicTags = tags;
    final gate = hides;
    final publicTags = includeProtectedTags ? null : tags;
    _works = summaries
        .map(
          (work) => publicTags == null
              ? work
              : work.withPictures(
                  coverPath: work.coverPath,
                  backdropPath: work.backdropPath,
                  tags: work.tags.where(publicTags.contains).toList(),
                ),
        )
        .map(WorkView.fromSummary)
        .where((work) => gate == null || !gate(work))
        .toList(growable: false);
    _sources = sources;
    _scanProgress = null;
    _countWorks();
  }

  void _countWorks() {
    _byId = {for (var i = 0; i < _works.length; i++) _works[i].id: i};
    final byType = <String, int>{};
    final bySource = <String, int>{};
    final bySourceType = <String, Map<String, int>>{};
    final byRoot = <String, int>{};
    final configuration = _library?.configuration;
    final areas = configuration == null
        ? null
        : MediaAreaMap(configuration.mediaRoots);
    var unassigned = 0;
    for (final work in _works) {
      final type = work.mediaType;
      if (type == null) {
        unassigned++;
      } else {
        byType[type.id] = (byType[type.id] ?? 0) + 1;
      }
      final source = work.summary.sourceId;
      if (source == FundusDatabase.localSourceId) {
        final root = areas?.locateFile(work.summary.sourcePath)?.configuredRoot;
        if (root != null) byRoot[root] = (byRoot[root] ?? 0) + 1;
      }
      bySource[source] = (bySource[source] ?? 0) + 1;
      final typeCounts = bySourceType.putIfAbsent(
        source,
        () => <String, int>{},
      );
      if (type != null) typeCounts[type.id] = (typeCounts[type.id] ?? 0) + 1;
    }
    _worksPerMediaType = Map.unmodifiable(byType);
    _worksPerMediaRoot = Map.unmodifiable(byRoot);
    _worksPerSource = Map.unmodifiable(bySource);
    _worksPerSourceMediaType = Map<String, Map<String, int>>.unmodifiable({
      for (final entry in bySourceType.entries)
        entry.key: Map<String, int>.unmodifiable(entry.value),
    });
    _unassignedWorks = unassigned;
  }

  @override
  void dispose() {
    _disposed = true;
    _scanToken?.cancel();
    unawaited(_library?.shutdown());
    super.dispose();
  }
}
