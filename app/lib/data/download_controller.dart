import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:fundus_client/fundus_client.dart';
import 'package:fundus_core/fundus_core.dart';
import 'package:fundus_design/fundus_design.dart';
import 'package:path/path.dart' as p;

import '../app/fundus_log.dart';
import '../app/app_settings.dart';
import '../media/peer_file_cache.dart';
import 'library_controller.dart';
import 'work_view.dart';

/// What a download is doing right now.
enum DownloadState { queued, running, done, failed, paused }

/// One work on its way to this device.
final class DownloadJob {
  const DownloadJob({
    required this.workId,
    required this.title,
    required this.state,
    this.done = 0,
    this.total = 0,
    this.bytesDone = 0,
    this.bytesTotal = 0,
    this.currentBytes = 0,
    this.fraction,
    this.failure,
    this.bytesPerSecond,
    this.bytesLeft,
  });

  final String workId;
  final String title;
  final DownloadState state;

  /// Files finished, and files in the work.
  final int done;
  final int total;

  /// Byte-weighted progress; falls back to file counts when sizes are absent.
  final int bytesDone;
  final int bytesTotal;
  final int currentBytes;

  /// How far the file being fetched has come, where the other side said how
  /// large it is.
  final double? fraction;
  final String? failure;

  /// How fast the current file is arriving, and how much of it is left.
  /// Null where the other side did not say how large it is.
  final double? bytesPerSecond;
  final int? bytesLeft;

  /// Roughly how long the file being fetched still needs.
  Duration? get remaining {
    final speed = bytesPerSecond;
    final left = bytesLeft;
    if (speed == null || left == null || speed <= 0) return null;
    return Duration(seconds: (left / speed).round());
  }

  DownloadJob copyWith({
    DownloadState? state,
    int? done,
    int? bytesDone,
    int? bytesTotal,
    int? currentBytes,
    double? fraction,
    String? failure,
    double? bytesPerSecond,
    int? bytesLeft,
  }) => DownloadJob(
    workId: workId,
    title: title,
    state: state ?? this.state,
    done: done ?? this.done,
    total: total,
    bytesDone: bytesDone ?? this.bytesDone,
    bytesTotal: bytesTotal ?? this.bytesTotal,
    currentBytes: currentBytes ?? this.currentBytes,
    fraction: fraction,
    failure: failure ?? this.failure,
    bytesPerSecond: bytesPerSecond ?? this.bytesPerSecond,
    bytesLeft: bytesLeft ?? this.bytesLeft,
  );

  /// Roughly how far along the whole work is.
  double get progress {
    if (bytesTotal > 0) {
      return ((bytesDone + (fraction ?? 0) * currentBytes) / bytesTotal).clamp(
        0,
        1,
      );
    }
    if (total == 0) return 0;
    return ((done + (fraction ?? 0)) / total).clamp(0, 1);
  }
}

/// Taking a work with you.
///
/// Streaming is the normal way to reach a work on another machine, and it
/// stops at the front door: a train, a plane, a cellar. A download is the
/// deliberate answer to that — not a cache that fills itself and fills up the
/// device, but a work someone said they wanted with them.
///
/// What it produces is not a second kind of work. The copy is recorded
/// against the file it is a copy *of*, and from then on every player and
/// reader opens it without knowing anything changed. Deleting it puts the
/// work back on the network. „Offline gesichert" is a state of a work, which
/// is exactly what the design says origin is.
class DownloadController extends ChangeNotifier {
  DownloadController({required this.library, required this.storageRoot}) {
    _boundHandle = library.library;
    library.addListener(_libraryChanged);
  }

  final LibraryController library;
  (int, int) Function()? downloadHours;
  Timer? _wake;
  static bool withinHours(int hour, int start, int end) =>
      start == end ||
      (start < end ? hour >= start && hour < end : hour >= start || hour < end);
  bool _allowed(DownloadJob job) {
    final (start, end) = downloadHours?.call() ?? (0, 0);
    return job.bytesTotal < 100 * 1024 * 1024 ||
        withinHours(DateTime.now().hour, start, end);
  }

  void reschedule() {
    _wake?.cancel();
    if (!_disposed) unawaited(_drain());
  }

  void _wakeAtStart() {
    _wake?.cancel();
    final now = DateTime.now();
    final hour = downloadHours?.call().$1 ?? 0;
    final start = DateTime(
      now.year,
      now.month,
      now.day + (now.hour >= hour ? 1 : 0),
      hour,
    );
    _wake = Timer(start.difference(now), reschedule);
  }

  /// Where copies are kept: one folder per peer library, beside the app's own
  /// state rather than in the media folders — nothing else should mistake
  /// them for a library.
  final Future<Directory> Function() storageRoot;
  FundusLibrary? _boundHandle;
  AppSettings? ownership;
  final _manual = <String>{};
  static String copyOwner(FundusLibrary vault, String workId) =>
      jsonEncode([vault.root.absolute.path, vault.profileKey, workId]);

  void _libraryChanged() {
    final current = library.library;
    if (identical(current, _boundHandle)) return;
    _boundHandle = current;
    _manual.clear();
    _generations.clear();
    _jobs.clear();
    _wanted.clear();
    _transferGuards.clear();
    notifyListeners();
  }

  final Map<String, DownloadJob> _jobs = {};
  final Map<String, Future<bool> Function()> _transferGuards = {};
  final Map<String, int> _generations = {};
  final Set<String> _removingFiles = {};
  var _generation = 0;

  /// Where a work's bytes come from, by the source it belongs to.
  FundusStreamProxy? Function(String sourceId)? proxyForSource;
  bool _running = false;

  List<DownloadJob> get jobs => _jobs.values.toList(growable: false);

  DownloadJob? jobFor(String workId) => _jobs[workId];

  /// Whether a work can be taken along at all.
  ///
  /// Only what is somewhere else: a work already on this disk has nothing to
  /// fetch, and a machine that is not answering has nothing to fetch from.
  bool canDownload(WorkView work) =>
      _proxyFor(work.id) != null &&
      !isSecured(work.id) &&
      (_jobs[work.id] == null || _jobs[work.id]!.state == DownloadState.done);

  /// The door for a work's files, if the machine holding them is answering.
  FundusStreamProxy? _proxyFor(String workId) {
    final vault = library.library;
    if (vault == null) return null;
    // Playback tracks can already be local offline copies while the next
    // file still belongs to the peer. Resolve the owning source, not track 1.
    final sourceId = vault.workSummary(workId)?.sourceId;
    return sourceId == null ? null : proxyForSource?.call(sourceId);
  }

  /// Whether every file of a work is already here.
  bool isSecured(String workId) {
    final vault = library.library;
    if (vault == null) return false;
    final files = vault.contentFiles(workId);
    return files.isNotEmpty &&
        files.every((file) => file.availability == 'offline_copy');
  }

  /// Whether at least one file is already present, even while the complete
  /// work is still being fetched. The downloads screen can therefore explain
  /// a partial download instead of looking empty.
  bool hasOfflineFiles(String workId) {
    final vault = library.library;
    if (vault == null) return false;
    return vault
        .contentFiles(workId)
        .any((file) => file.availability == 'offline_copy');
  }

  int offlineFileCount(String workId) {
    final vault = library.library;
    if (vault == null) return 0;
    return vault
        .contentFiles(workId)
        .where((file) => file.availability == 'offline_copy')
        .length;
  }

  /// Whether this controller is still in use.
  ///
  /// Measuring and fetching both run past the moment somebody closes a
  /// library, and a notification after that is an error rather than a
  /// message. Guarded here instead of at every call site.
  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    _wake?.cancel();
    library.removeListener(_libraryChanged);
    super.dispose();
  }

  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  /// How much room the copies take on this device, by media type.
  ///
  /// Measured rather than remembered: a file can be deleted from outside, and
  /// a number that says 6 GB when the folder is empty is worse than no
  /// number. Measuring means asking the file system for a few hundred sizes,
  /// so it happens when somebody looks at the list, not on every rebuild.
  Map<String, int> get storageByType => Map.unmodifiable(_storage);
  final Map<String, int> _storage = {};

  int get storedBytes =>
      _storage.values.fold(0, (total, value) => total + value);

  /// The measurement that is running, if one is.
  ///
  /// A second caller waits for the first rather than being told „busy" and
  /// left with an empty answer — which is what a plain flag would do, and
  /// what would make the number on screen depend on timing.
  Future<void>? _measuring;

  Future<void> measureStorage() =>
      _measuring ??= _measure().whenComplete(() => _measuring = null);

  Future<void> _measure() async {
    final vault = library.library;
    if (vault == null || _disposed) return;
    try {
      final sizes = <String, int>{};
      for (final work in library.works) {
        if (work.origin != FundusOrigin.offline) continue;
        var bytes = 0;
        for (final file in vault.contentFiles(work.id)) {
          final path = file.offlinePath;
          if (path == null) continue;
          try {
            bytes += await File(path).length();
          } on FileSystemException {
            // A copy somebody deleted from outside simply counts for nothing.
          }
        }
        if (bytes == 0) continue;
        final type = work.mediaType?.label ?? 'Nicht zugeordnet';
        sizes[type] = (sizes[type] ?? 0) + bytes;
      }
      _storage
        ..clear()
        ..addAll(sizes);
      notifyListeners();
    } on Object {
      // Ein Ordner, der sich gerade nicht lesen lässt, ist eine Zahl weniger,
      // kein Fehler.
    }
  }

  /// Queues a work and starts working through the queue.
  ///
  /// [only] names the files to fetch — the chapters somebody picked. Without
  /// it the whole work comes along, which is right for a film and wrong for
  /// a manga with four hundred chapters.
  Future<void> download(
    WorkView work, {
    Set<String>? only,
    Future<bool> Function()? mayTransfer,
  }) async {
    final vault = library.library;
    if (vault == null || _proxyFor(work.id) == null) return;
    if (mayTransfer == null) {
      final ids =
          only ?? vault.contentFiles(work.id).map((f) => f.fileId).toSet();
      _manual.addAll(ids);
      await ownership?.recordCopies(ids, null);
      if (!identical(vault, library.library) || _disposed) return;
    }
    final previous = _jobs[work.id];
    // A failed job is history, not a lock. Keeping it in the map used to make
    // the visible „Erneut“ action a no-op forever after the first timeout.
    if (previous?.state == DownloadState.running ||
        previous?.state == DownloadState.queued) {
      return;
    }
    if (previous != null) _jobs.remove(work.id);
    final files = [
      for (final file in vault.contentFiles(work.id))
        if (only == null || only.contains(file.fileId)) file,
    ];
    if (files.isEmpty) return;
    if (files.any((file) => _removingFiles.contains(file.fileId))) return;

    _wanted[work.id] = {for (final file in files) file.fileId};
    _generations[work.id] = ++_generation;
    if (mayTransfer == null) {
      _transferGuards.remove(work.id);
    } else {
      _transferGuards[work.id] = mayTransfer;
    }
    _jobs[work.id] = DownloadJob(
      workId: work.id,
      title: work.title,
      state: DownloadState.queued,
      total: files.length,
      bytesTotal: files.fold<int>(0, (sum, file) => sum + file.sizeBytes),
    );
    notifyListeners();
    unawaited(_drain());
  }

  /// Which files each job was told to fetch.
  final Map<String, Set<String>> _wanted = {};

  Future<void> retry(WorkView work) => download(
    work,
    only: _wanted[work.id],
    mayTransfer: _transferGuards[work.id],
  );

  Set<String> get queuedFileIds => {
    for (final job in _jobs.values)
      if (job.state == DownloadState.running ||
          job.state == DownloadState.queued)
        ...?_wanted[job.workId],
  };

  /// Throws a copy away and gives the work back to the network.
  Future<void> remove(String workId) async {
    cancel(workId);
    await removeFiles(workId);
  }

  /// Delete only exact managed cache paths, never an arbitrary offline_path
  /// from an imported index. Automatic cleanup additionally verifies revision
  /// markers and rechecks consent/confirmation immediately before deletion.
  Future<int> removeFiles(
    String workId, {
    Set<String>? only,
    bool verifyRevision = false,
    bool Function(String fileId)? mayRemove,
  }) async {
    final vault = library.library;
    if (vault == null || vault.isReadOnly) return 0;
    final work = vault.workSummary(workId);
    final source = vault
        .listSources()
        .where((source) => source.id == work?.sourceId)
        .firstOrNull;
    if (source?.kind != LibrarySourceKind.peer ||
        !FundusId.isSafe(source!.libraryId)) {
      return 0;
    }
    final storage = await storageRoot();
    final root = Directory(p.join(storage.path, 'offline'));
    final folder = Directory(p.join(root.path, source.libraryId));
    if (!identical(library.library, vault) || _disposed) return 0;
    var removed = 0;
    for (final file in [
      ...vault.contentFiles(workId),
      // Subtitles go with their video; with `only` they stay unless named.
      if (only == null) ...vault.companionFiles(workId),
    ]) {
      if (!identical(library.library, vault) || _disposed) break;
      if (only != null && !only.contains(file.fileId)) continue;
      if (!(mayRemove?.call(file.fileId) ?? true)) continue;
      if (!_removingFiles.add(file.fileId)) continue;
      try {
        final path = file.offlinePath;
        if (path != null) {
          final copy = File(path);
          final expected = p.join(
            folder.path,
            '${file.fileId}${p.extension(file.filename)}',
          );
          if (!FundusId.isSafe(file.fileId) ||
              !p.equals(
                p.normalize(copy.absolute.path),
                p.normalize(File(expected).absolute.path),
              ) ||
              await FileSystemEntity.type(root.path, followLinks: false) !=
                  FileSystemEntityType.directory ||
              await FileSystemEntity.type(folder.path, followLinks: false) !=
                  FileSystemEntityType.directory) {
            continue;
          }
          final type = await FileSystemEntity.type(
            copy.path,
            followLinks: false,
          );
          if (type != FileSystemEntityType.file &&
              type != FileSystemEntityType.notFound) {
            continue;
          }
          if (type == FileSystemEntityType.file) {
            final realStorage = await storage.resolveSymbolicLinks();
            final realRoot = await root.resolveSymbolicLinks();
            final realFolder = await folder.resolveSymbolicLinks();
            final realPath = await copy.resolveSymbolicLinks();
            if (!p.equals(realRoot, p.join(realStorage, 'offline')) ||
                !p.equals(realFolder, p.join(realRoot, source.libraryId)) ||
                !p.isWithin(realRoot, realPath)) {
              continue;
            }
            if (verifyRevision) {
              final marker = File('${copy.path}.meta');
              if (await marker.length() > 4096) continue;
              final value = jsonDecode(await marker.readAsString());
              final track = vault
                  .playbackTracks(workId)
                  .where((track) => track.fileId == file.fileId)
                  .firstOrNull;
              if (track == null ||
                  track.contentRevision.isEmpty ||
                  value is! Map ||
                  value['revision'] != track.contentRevision ||
                  value['length'] != await copy.length()) {
                continue;
              }
            }
            if (!identical(library.library, vault) ||
                _disposed ||
                queuedFileIds.contains(file.fileId) ||
                !(mayRemove?.call(file.fileId) ?? true)) {
              continue;
            }
            await copy.delete();
            removed++;
            final marker = File('${copy.path}.meta');
            if (await FileSystemEntity.type(marker.path, followLinks: false) ==
                FileSystemEntityType.file) {
              await marker.delete();
            }
          }
        }
        if (identical(library.library, vault)) {
          vault.clearOfflineCopy(file.fileId);
          _manual.remove(file.fileId);
          await ownership?.recordCopies([file.fileId], null);
        }
      } on FileSystemException {
        // Keep a failed/unverified copy registered.
      } on FormatException {
        // Invalid cache markers never authorize deletion.
      } finally {
        _removingFiles.remove(file.fileId);
      }
    }
    if (identical(library.library, vault)) library.refreshWork(workId);
    notifyListeners();
    unawaited(measureStorage());
    return removed;
  }

  /// Takes a work out of the queue. What is already fetched stays — half a
  /// download thrown away is a second download later.
  ///
  /// Auch ein laufender Auftrag lässt sich zurücknehmen. Vorher nicht: ein
  /// großer Film blockierte damit unkündbar die einzige Spur, über die alles
  /// andere geholt wird. Die begonnene Datei wird noch zu Ende geholt — sie
  /// abzubrechen hieße, sie später ganz neu zu holen —, danach hört der
  /// Auftrag auf.
  void cancel(String workId) {
    if (_jobs.remove(workId) == null) return;
    _wanted.remove(workId);
    _generations.remove(workId);
    _transferGuards.remove(workId);
    notifyListeners();
  }

  /// One at a time, on purpose.
  ///
  /// Four parallel downloads over one wireless connection are not four times
  /// as fast; they are four things half-finished, and they starve the
  /// streaming that is going on at the same time.
  Future<void> _drain() async {
    if (_running) return;
    _running = true;
    try {
      while (!_disposed) {
        final pending = _jobs.values.where(
          (job) => job.state == DownloadState.queued,
        );
        final next = pending.where(_allowed).firstOrNull;
        if (next == null) {
          if (pending.isNotEmpty) _wakeAtStart();
          return;
        }
        final generation = _generations[next.workId];
        try {
          await _fetch(next);
        } on Object catch (error) {
          if (_generations[next.workId] == generation) {
            _update(
              next.workId,
              (job) =>
                  job.copyWith(state: DownloadState.failed, failure: '$error'),
            );
          }
        }
      }
    } finally {
      _running = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// Schreibt am Auftrag fort, sofern es ihn noch gibt.
  ///
  /// Ein laufender Download wird von außen weggeräumt — „Offline-Kopie
  /// löschen" während er läuft, oder ein erneutes Anfordern desselben Werks.
  /// Die Fortschrittsmeldungen laufen derweil weiter und griffen mit `!` auf
  /// einen Eintrag zu, den es dann nicht mehr gab. Das warf mitten in der
  /// Rückmeldung, und der Fehlerbehandler daneben griff genauso zu — er wäre
  /// an derselben Stelle ein zweites Mal geflogen, diesmal unbehandelt.
  bool _update(String workId, DownloadJob Function(DownloadJob) change) {
    final current = _jobs[workId];
    if (current == null) return false;
    _jobs[workId] = change(current);
    return true;
  }

  Future<void> _fetch(DownloadJob job) async {
    final vault = library.library;
    final generation = _generations[job.workId];
    bool current() =>
        !_disposed &&
        identical(library.library, vault) &&
        _generations[job.workId] == generation &&
        _jobs.containsKey(job.workId);
    Future<bool> permitted() async =>
        current() &&
        _allowed(job) &&
        library.workById(job.workId) != null &&
        (await _transferGuards[job.workId]?.call() ?? true);
    final proxy = _proxyFor(job.workId);
    if (vault == null || proxy == null) {
      _jobs[job.workId] = job.copyWith(
        state: DownloadState.failed,
        failure: 'Es besteht keine Verbindung zur Gegenstelle.',
      );
      return;
    }

    _jobs[job.workId] = job.copyWith(state: DownloadState.running);
    notifyListeners();

    final room = Directory(
      p.join((await storageRoot()).path, 'offline', proxy.libraryId),
    );
    final cache = PeerFileCache(proxy: proxy, directory: room, download: true);
    var done = 0;
    var bytesDone = 0;

    final wanted = _wanted[job.workId];
    if (!current()) return;
    for (final file in vault.contentFiles(job.workId)) {
      if (!current()) return;
      if (wanted != null && !wanted.contains(file.fileId)) continue;
      if (file.availability == 'offline_copy' && file.offlinePath != null) {
        final copy = await FileStat.stat(file.offlinePath!);
        final present =
            copy.type == FileSystemEntityType.file &&
            (file.sizeBytes <= 0 || file.sizeBytes == copy.size);
        if (!current()) return;
        if (present) {
          done++;
          bytesDone += file.sizeBytes;
          continue;
        }
        vault.clearOfflineCopy(file.fileId);
      }
      // Tempo aus dem, was tatsächlich ankommt: ein gleitender Wert, damit
      // eine Sekunde Funkloch nicht als „noch 4 Stunden" durchschlägt.
      final started = Stopwatch()..start();
      int? resumedBytes;
      var lastReported = Duration.zero;
      try {
        final path = await cache.fileFor(
          _trackFor(vault.playbackTracks(job.workId), file.fileId),
          mayTransfer: permitted,
          maxBytes: _transferGuards.containsKey(job.workId)
              ? file.sizeBytes
              : null,
          onProgress: (fraction) {
            _update(
              job.workId,
              (current) => current.copyWith(
                done: done,
                bytesDone: bytesDone,
                currentBytes: file.sizeBytes,
                fraction: fraction,
              ),
            );
          },
          onBytes: (received, expected) {
            resumedBytes ??= received;
            final elapsed = started.elapsed;
            // Viermal je Sekunde reicht für etwas, das ein Mensch liest.
            if (elapsed - lastReported < const Duration(milliseconds: 250)) {
              return;
            }
            lastReported = elapsed;
            final seconds = elapsed.inMilliseconds / 1000;
            final expectedBytes = expected > 0 ? expected : file.sizeBytes;
            _update(
              job.workId,
              (current) => current.copyWith(
                bytesDone: bytesDone,
                currentBytes: file.sizeBytes,
                fraction: expectedBytes > 0
                    ? (received / expectedBytes).clamp(0, 1)
                    : null,
                bytesPerSecond: seconds <= 0
                    ? null
                    : (received - resumedBytes!) / seconds,
                bytesLeft: expectedBytes > 0 ? expectedBytes - received : null,
              ),
            );
            notifyListeners();
          },
        );
        // Erst prüfen, dann eintragen: wurde der Auftrag während des Holens
        // weggeräumt, darf die fertige Datei nicht doch noch als
        // Offline-Kopie gelten — sonst steht ein Werk als „mitgenommen" da,
        // dessen Löschung der Nutzer gerade angestoßen hat.
        if (!current()) return;
        vault.setOfflineCopy(fileId: file.fileId, path: path);
        if (_transferGuards.containsKey(job.workId) &&
            !_manual.contains(file.fileId)) {
          await ownership?.recordCopies([
            file.fileId,
          ], copyOwner(vault, job.workId));
          if (!current()) return;
        }
        done++;
        bytesDone += file.sizeBytes;
        _update(
          job.workId,
          (current) => current.copyWith(
            done: done,
            bytesDone: bytesDone,
            fraction: 0,
            currentBytes: 0,
          ),
        );
      } on Object catch (error) {
        if (!current()) return;
        _update(
          job.workId,
          (current) => current.copyWith(
            state: error is TransferPaused
                ? (_allowed(job) ? DownloadState.paused : DownloadState.queued)
                : DownloadState.failed,
            done: done,
            failure: 'Abgebrochen bei „${file.filename}": $error',
          ),
        );
        notifyListeners();
        return;
      }
    }

    await _fetchCompanions(vault, job.workId, cache, permitted, current);
    if (!current()) return;
    _update(
      job.workId,
      (current) => current.copyWith(
        state: DownloadState.done,
        done: done,
        bytesDone: bytesDone,
        currentBytes: 0,
      ),
    );
    library.refreshWork(job.workId);
    notifyListeners();
    unawaited(measureStorage());
  }

  static LibraryPlaybackTrack _trackFor(
    List<LibraryPlaybackTrack> tracks,
    String fileId,
  ) => tracks.firstWhere((track) => track.fileId == fileId);

  /// Subtitles come along on a best-effort basis: a film without its
  /// subtitle file still plays, so a failed one never fails the download.
  Future<void> _fetchCompanions(
    FundusLibrary vault,
    String workId,
    PeerFileCache cache,
    Future<bool> Function() permitted,
    bool Function() current,
  ) async {
    final subtitles = {
      for (final track in vault.playbackTracks(workId))
        for (final subtitle in track.subtitles)
          if (subtitle.isRemote) subtitle.fileId: subtitle,
    };
    for (final subtitle in subtitles.values) {
      if (!current()) return;
      try {
        final path = await cache.fileFor(
          LibraryPlaybackTrack(
            fileId: subtitle.fileId,
            relativePath: subtitle.relativePath,
            absolutePath: '',
            sourceId: subtitle.sourceId,
            title: subtitle.filename,
            index: 0,
            sizeBytes: subtitle.sizeBytes,
            contentRevision: subtitle.contentRevision,
          ),
          mayTransfer: permitted,
          maxBytes: subtitle.sizeBytes > 0 ? subtitle.sizeBytes : null,
        );
        if (!current()) return;
        vault.setOfflineCopy(fileId: subtitle.fileId, path: path);
      } on Object catch (error) {
        FundusLog.instance.warn('offline.subtitle.failed', {
          'error': error.runtimeType.toString(),
        });
      }
    }
  }
}
