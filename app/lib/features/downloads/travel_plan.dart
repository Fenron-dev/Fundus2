import 'dart:io';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:fundus_core/fundus_core.dart';
import 'package:fundus_design/fundus_design.dart' show FundusSpace;
import '../../app/fundus_scope.dart';
import '../../app/offline_conditions.dart';
import '../../media/phonon_model_store.dart';
import '../../media/text_reader_controller.dart';

class TravelButton extends StatelessWidget {
  const TravelButton({super.key});
  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    return Wrap(
      alignment: WrapAlignment.center,
      children: [
        TextButton.icon(
          icon: const Icon(Icons.luggage),
          label: const Text('Reise vorbereiten'),
          onPressed: scope.library.library == null
              ? null
              : () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(builder: (_) => _TravelPage(scope)),
                ),
        ),
        TextButton.icon(
          icon: const Icon(Icons.schedule),
          label: Text(
            scope.settings.downloadStart == scope.settings.downloadEnd
                ? 'Downloadzeiten'
                : 'Downloads · ${scope.settings.downloadStart}–${scope.settings.downloadEnd} Uhr',
          ),
          onPressed: () async {
            int start = scope.settings.downloadStart,
                end = scope.settings.downloadEnd;
            final save = await showDialog<bool>(
              context: context,
              builder: (ctx) => StatefulBuilder(
                builder: (_, update) => AlertDialog(
                  title: const Text('Downloadzeiten'),
                  content: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text(
                        'Für Aufträge ab 100 MiB, solange Fundus läuft. Gleiche Uhrzeiten erlauben Downloads rund um die Uhr.',
                      ),
                      for (final first in [true, false])
                        DropdownButton<int>(
                          isExpanded: true,
                          value: first ? start : end,
                          items: [
                            for (var i = 0; i < 24; i++)
                              DropdownMenuItem(
                                value: i,
                                child: Text('${first ? "Von" : "Bis"} $i Uhr'),
                              ),
                          ],
                          onChanged: (v) => update(() {
                            if (first) {
                              start = v!;
                            } else {
                              end = v!;
                            }
                          }),
                        ),
                    ],
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: const Text('Abbrechen'),
                    ),
                    FilledButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: const Text('Übernehmen'),
                    ),
                  ],
                ),
              ),
            );
            if (save == true && scope.mounted) {
              await scope.settings.setDownloadHours(start, end);
              scope.downloads.reschedule();
            }
          },
        ),
      ],
    );
  }
}

typedef TripItem = ({
  String id,
  Set<String> missing,
  int bytes,
  int seconds,
  int subtitles,
  bool online,
  bool fits,
  String position,
  List<String> warnings,
});

Future<List<TripItem>> planTrip(
  FundusLibrary vault,
  List<String> ids,
  int hours,
  int budget,
) => vault.inspect((reader) async {
  final result = <TripItem>[];
  int remaining = hours * 3600;
  Future<bool> present(String? path, int size) async {
    if (path == null || path.isEmpty) return false;
    final stat = await FileStat.stat(path);
    return stat.type == FileSystemEntityType.file &&
        stat.size > 0 &&
        (size <= 0 || stat.size == size);
  }

  for (final id in ids) {
    final work = reader.workSummary(id);
    if (work == null) continue;
    final remote = work.sourceId != FundusDatabase.localSourceId;
    final tracks = reader.playbackTracks(id);
    final files = reader.contentFiles(id);
    final indexed = {for (final f in files) f.fileId: f};
    final progress = reader.loadProgress(id);
    final from = tracks.indexWhere((t) => t.fileId == progress?.fileId);
    final missing = <String>{}, warnings = <String>[];
    if (progress != null && from < 0) {
      warnings.add('Datei der letzten Position fehlt');
    }
    if (tracks.isEmpty) warnings.add('Keine abspielbare Datei');
    var bytes = 0, seconds = 0, subtitles = 0;
    var unknown = false, unavailable = false;
    for (final (index, track) in tracks.indexed.skip(max(0, from))) {
      if (seconds > 0 && seconds >= remaining) break;
      final f = indexed[track.fileId];
      final path = f?.offlinePath ?? track.absolutePath;
      if (!await present(path, track.sizeBytes)) {
        missing.add(track.fileId);
        if (track.sizeBytes <= 0) unknown = true;
        bytes += max(0, track.sizeBytes);
        if (!remote) unavailable = true;
      }
      final offset =
          index == from && progress?.position.kind == MediaPositionKind.time
          ? progress!.position.numericValue?.floor() ?? 0
          : 0;
      seconds += max(0, (track.duration?.inSeconds ?? 0) - offset);
    }
    final localSubs = {
      for (final t in tracks)
        for (final sub in t.subtitles) sub.fileId: sub.absolutePath,
    };
    for (final file in reader.companionFiles(id)) {
      if (!await present(
        file.offlinePath ?? localSubs[file.fileId],
        file.sizeBytes,
      )) {
        subtitles++;
        if (file.sizeBytes <= 0) unknown = true;
        bytes += max(0, file.sizeBytes);
        if (!remote) unavailable = true;
      }
    }
    if (unavailable) warnings.add('Lokale Datei nicht erreichbar');
    if (unknown) warnings.add('Dateigröße unbekannt');
    if (bytes > budget) warnings.add('Speicherbudget reicht nicht');
    if (seconds == 0) warnings.add('Laufzeit nicht bestimmbar');
    if (subtitles > 0 && tracks.isNotEmpty && missing.isEmpty) {
      missing.add(tracks.first.fileId);
    }
    final fits =
        !unavailable && !unknown && bytes <= budget && tracks.isNotEmpty;
    if (fits) {
      budget -= bytes;
      remaining = max(0, remaining - seconds);
    }
    result.add((
      id: id,
      missing: missing,
      bytes: bytes,
      seconds: seconds,
      subtitles: subtitles,
      online: remote,
      fits: fits,
      position: progress?.position.displayValue ?? 'Noch kein Stand',
      warnings: warnings,
    ));
    if (remaining == 0) break;
  }
  return result;
});

class _TravelPage extends StatefulWidget {
  const _TravelPage(this.scope);
  final FundusScopeState scope;
  @override
  State<_TravelPage> createState() => _TravelState();
}

class _TravelState extends State<_TravelPage> {
  late final scope = widget.scope;
  late final vault = scope.library.library!;
  int hours = 4, mib = 2048;
  String query = '';
  final selection = <String>{};
  List<TripItem>? plan;
  bool busy = false;
  String? note;
  int? free;
  bool get valid =>
      identical(scope.library.library, vault) &&
      selection.every((id) => scope.library.workById(id) != null);
  Future<void> check() async {
    if (!valid || busy) return;
    setState(() {
      busy = true;
      note = null;
      plan = null;
    });
    try {
      final disk = await readFreeBytes(
        (await scope.downloads.storageRoot()).path,
      );
      free = disk;
      final limit = mib * 1048576;
      final rows = await planTrip(
        vault,
        selection.toList(),
        hours,
        disk == null ? limit : min(limit, max(0, disk - freeSpaceReserveBytes)),
      );
      if (!mounted || !valid) return;
      final checked = <String, bool>{};
      for (final r in rows) {
        final w = scope.library.workById(r.id);
        if (w == null || !TextReaderController.handles(w)) continue;
        final model =
            scope.settings
                .speechProfileFor(
                  r.id,
                  scope.settings.speechLanguageOverride(r.id) ??
                      w.summary.language ??
                      '',
                )
                ?.modelDirectory ??
            scope.settings.phononModelDirectory ??
            scope.speechModels.installed;
        if (model != null && !checked.containsKey(model)) {
          try {
            if (Platform.isMacOS) await scope.vaultAccess.unlock(model);
            await PhononModelStore.validateCpuModelDirectory(model);
            if (PhononModelStore.isFundusImportedModel(model)) {
              await PhononModelStore.verifyIntegrity(model);
            }
            checked[model] = true;
          } on Object {
            checked[model] = false;
          }
        }
        r.warnings.add(
          checked[model] == true
              ? 'Sprachmodell lokal geprüft'
              : 'Vorlesemodell fehlt oder nicht prüfbar',
        );
      }
      if (valid) plan = rows;
    } on Object {
      note = 'Prüfung unterbrochen. Zugriff und Dateien prüfen.';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Reise vorbereiten')),
    body: ListenableBuilder(
      listenable: scope.library,
      builder: (_, child) {
        if (!valid) {
          return const Center(
            child: Text(
              'Bibliothek oder Sichtbarkeit geändert. Planung erneut öffnen.',
            ),
          );
        }
        final works = scope.library.works
            .where((w) => w.title.toLowerCase().contains(query))
            .toList();
        final ready =
            plan
                ?.where((r) => r.fits && r.missing.isEmpty)
                .fold<int>(0, (n, r) => n + r.seconds) ??
            0;
        final pending =
            plan
                ?.where((r) => r.online && r.fits && r.missing.isNotEmpty)
                .toList() ??
            [];
        return Padding(
          padding: const EdgeInsets.all(FundusSpace.x4),
          child: Column(
            children: [
              Wrap(
                spacing: FundusSpace.x4,
                children: [
                  DropdownButton<int>(
                    value: hours,
                    items: [
                      for (final n in [1, 2, 4, 6, 8, 12, 24, 48])
                        DropdownMenuItem(value: n, child: Text('$n Stunden')),
                    ],
                    onChanged: busy
                        ? null
                        : (n) => setState(() {
                            hours = n!;
                            plan = null;
                          }),
                  ),
                  DropdownButton<int>(
                    value: mib,
                    items: [
                      for (final n in [
                        256,
                        512,
                        1024,
                        2048,
                        4096,
                        8192,
                        16384,
                        32768,
                      ])
                        DropdownMenuItem(value: n, child: Text('$n MiB frei')),
                    ],
                    onChanged: busy
                        ? null
                        : (n) => setState(() {
                            mib = n!;
                            plan = null;
                          }),
                  ),
                  FilledButton(
                    onPressed: busy || selection.isEmpty ? null : check,
                    child: Text('Auswahl prüfen (${selection.length})'),
                  ),
                ],
              ),
              if (note != null) Text(note!),
              if (busy) const LinearProgressIndicator(),
              if (plan == null) ...[
                TextField(
                  decoration: const InputDecoration(
                    labelText: 'In gewünschter Reihenfolge auswählen',
                  ),
                  onChanged: (v) =>
                      setState(() => query = v.trim().toLowerCase()),
                ),
                Expanded(
                  child: ListView.builder(
                    itemCount: works.length,
                    itemBuilder: (_, i) {
                      final work = works[i];
                      return CheckboxListTile(
                        value: selection.contains(work.id),
                        title: Text(work.title),
                        subtitle: Text(work.subtitle),
                        onChanged: busy
                            ? null
                            : (v) => setState(() {
                                if (v == true) {
                                  selection.add(work.id);
                                } else {
                                  selection.remove(work.id);
                                }
                              }),
                      );
                    },
                  ),
                ),
              ] else ...[
                Text(
                  'Offline geprüft · ${ready ~/ 3600} h ${ready ~/ 60 % 60} min von $hours h',
                ),
                Text(
                  free == null
                      ? 'Es gilt das gewählte Speicherbudget.'
                      : '${free! ~/ 1048576} MiB frei · 200 MiB bleiben reserviert',
                ),
                Expanded(
                  child: ListView.builder(
                    itemCount: plan!.length,
                    itemBuilder: (_, i) {
                      final r = plan![i];
                      return ListTile(
                        title: Text(scope.library.workById(r.id)!.title),
                        subtitle: Text(
                          [
                            r.position,
                            '${r.seconds ~/ 60} min',
                            '${(r.bytes / 1048576).toStringAsFixed(1)} MiB nachzuladen',
                            '${r.subtitles} fehlende Untertitel',
                            ...r.warnings,
                          ].join(' · '),
                        ),
                      );
                    },
                  ),
                ),
                Wrap(
                  children: [
                    TextButton(
                      onPressed: () => setState(() => plan = null),
                      child: const Text('Auswahl ändern'),
                    ),
                    if (pending.isNotEmpty)
                      FilledButton(
                        onPressed: busy
                            ? null
                            : () async {
                                setState(() => busy = true);
                                try {
                                  for (final row in pending) {
                                    if (!mounted || !valid) return;
                                    await scope.downloads.download(
                                      scope.library.workById(row.id)!,
                                      only: row.missing,
                                      mayTransfer: () async {
                                        if (!identical(
                                          vault,
                                          scope.library.library,
                                        )) {
                                          return false;
                                        }
                                        final left = await readFreeBytes(
                                          (await scope.downloads.storageRoot())
                                              .path,
                                        );
                                        return left == null ||
                                            left > freeSpaceReserveBytes;
                                      },
                                    );
                                  }
                                  note =
                                      'Aufträge in Downloads prüfen und nach Abschluss erneut testen.';
                                } finally {
                                  if (mounted) setState(() => busy = false);
                                }
                              },
                        child: const Text('Fehlende Medien laden'),
                      ),
                  ],
                ),
              ],
            ],
          ),
        );
      },
    ),
  );
}
