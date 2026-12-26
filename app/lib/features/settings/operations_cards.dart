import 'dart:async';
import 'package:flutter/material.dart';
import 'package:fundus_design/fundus_design.dart' show FundusSpace;
import '../../app/app_navigation.dart';
import '../../app/fundus_scope.dart';
import '../../data/sync_controller.dart';
import 'settings_shell.dart';

String _date(DateTime? at) =>
    at == null ? 'noch nie' : at.toLocal().toString().substring(0, 16);

class ServerOverview extends StatefulWidget {
  const ServerOverview({super.key});
  @override
  State<ServerOverview> createState() => _ServerOverviewState();
}

class _ServerOverviewState extends State<ServerOverview> {
  late final Timer _poll;
  @override
  void initState() {
    super.initState();
    _poll = Timer.periodic(const Duration(seconds: 3), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _poll.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final host = scope.host;
    final activity = host.activity;
    final online = host.pairedDevices
        .where((d) => activity.active(d.id))
        .map((d) => d.name);
    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Serverübersicht',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          Text(
            host.isRunning
                ? 'Server läuft'
                : host.isBusy
                ? 'Server startet'
                : 'Server aus',
          ),
          if (host.failure != null) Text(host.failure!),
          if (host.isRunning) ...[
            Text(
              'Aktiv in den letzten zwei Minuten · ${online.isEmpty ? "keine Geräte" : online.join(", ")}',
            ),
            Text(
              '${activity.activeTransfers} laufende Medienübertragungen · ${(activity.bytesServed / 1048576).toStringAsFixed(1)} MB gesendet',
            ),
            Text(
              '${activity.requests} Anfragen · ${activity.errors} Fehler seit dem Start',
            ),
            Text('Letzte Abgleichanfrage · ${_date(activity.lastSyncRequest)}'),
            const Text(
              'Während der Wiedergabe werden Offline-Downloads auf je 1 MiB/s gedrosselt. Das Gerätelimit gilt für alle Medienübertragungen zusammen.',
            ),
            for (final device in host.pairedDevices) ...[
              const Divider(),
              Text(device.name, style: Theme.of(context).textTheme.titleSmall),
              Text(
                activity.active(device.id)
                    ? 'Online · ${activity.streamsFor(device.id)} Streams · ${activity.downloadsFor(device.id)} Downloads'
                    : 'Letzter Kontakt · ${_date(activity.lastSeen(device.id))}',
              ),
              if (activity.statusFor(device.id) case final report?)
                Text(
                  '${report.playing ? "Wiedergabe aktiv" : "Keine öffentliche Wiedergabe"} · ${(report.bytes / 1048576).toStringAsFixed(1)} MiB offline · ${_date(report.at)}',
                )
              else
                const Text('Kein aktueller Gerätestatus freigegeben.'),
              DropdownButtonFormField<int>(
                key: ValueKey(
                  '${device.id}/${scope.settings.deviceLimit(device.id)}',
                ),
                initialValue: scope.settings.deviceLimit(device.id),
                decoration: InputDecoration(
                  labelText:
                      'Limit · ${(activity.bytesFor(device.id) / 1048576).toStringAsFixed(1)} MiB gesendet',
                ),
                items: [
                  for (final n in {
                    0,
                    1,
                    2,
                    4,
                    8,
                    16,
                    32,
                    64,
                    scope.settings.deviceLimit(device.id),
                  })
                    DropdownMenuItem(
                      value: n,
                      child: Text(n == 0 ? 'Ohne Limit' : '$n MiB/s'),
                    ),
                ],
                onChanged: (v) {
                  if (v != null) {
                    unawaited(scope.settings.setDeviceLimit(device.id, v));
                  }
                },
              ),
            ],
            for (final entry in host.libraries.where((l) => l.shared))
              Text(
                '${entry.name} · ${entry.available ? "erreichbar" : "nicht erreichbar"}',
              ),
          ],
          TextButton(
            onPressed: () => scope.navigation.go(
              const SettingsRoute(category: 'synchronisation'),
            ),
            child: const Text('Geräte und Freigaben'),
          ),
        ],
      ),
    );
  }
}

class TransferCard extends StatefulWidget {
  const TransferCard({super.key});
  @override
  State<TransferCard> createState() => _TransferCardState();
}

class _TransferCardState extends State<TransferCard> {
  Future<List<TransferStatus>>? _data;
  String? _peerKey;
  Object? _identity;
  int? _revision;
  int? _transferRevision;
  bool _wasBusy = false;
  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final sync = scope.sync;
    final vault = scope.library.library;
    if (vault == null) return const SizedBox.shrink();
    final backup = scope.settings.backupState(vault.manifest.libraryId);
    final verified = DateTime.tryParse('${backup['verified']}');
    if (_peerKey != sync.peers.map((p) => p.serverId).join('|') ||
        _identity != scope.library.works ||
        _revision != sync.journalRevision ||
        _transferRevision != sync.transferRevision ||
        (_wasBusy && !sync.isBusy)) {
      _peerKey = sync.peers.map((p) => p.serverId).join('|');
      _identity = scope.library.works;
      _revision = sync.journalRevision;
      _transferRevision = sync.transferRevision;
      _data = sync.transferStatus();
    }
    _wasBusy = sync.isBusy;
    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Bereit für den Gerätewechsel?',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          Text('Zuletzt geprüfte Sicherung · ${_date(verified)}'),
          const Text(
            'Mediendateien separat kopieren. Lokale Profile, Favoriten und abgehakte Folgen mit der Sicherung übertragen.',
          ),
          if (!vault.isPrimaryProfile)
            const Text('Für den Geräteabgleich zum Standardprofil wechseln.')
          else
            FutureBuilder<List<TransferStatus>>(
              future: _data,
              builder: (context, snapshot) {
                if (snapshot.hasError) {
                  return const Text('Stand konnte nicht geprüft werden.');
                }
                if (snapshot.connectionState != ConnectionState.done) {
                  return const Text('Prüfe lokale Änderungen …');
                }
                final rows = snapshot.requireData;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (rows.isEmpty)
                      const Text(
                        'Kein gekoppeltes Gerät. Die Sicherung auf dem Zielgerät wiederherstellen.',
                      ),
                    for (final row in rows)
                      Padding(
                        padding: const EdgeInsets.only(top: FundusSpace.x4),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${row.peer.name} · ${row.name}',
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                            Text(
                              'Letzter vollständiger Abgleich · ${_date(row.confirmed)}',
                            ),
                            Text(
                              row.current
                                  ? 'Sichtbare Stände und Anmerkungen bestätigt'
                                  : '${row.pending} sichtbare Werke seit Prüfbeginn geändert oder noch offen',
                            ),
                            Text(
                              'Letzter Kontakt · ${_date(row.contact)} · Revision ${row.cursor}',
                            ),
                            Text(
                              '${row.queued.length} zum Senden · ${row.choices.length} Entscheidungen · ${row.missing} fehlende Werke',
                            ),
                            if (row.denied || row.blocked.isNotEmpty)
                              const Text(
                                'Zugriff verweigert. Freigabe prüfen und anschließend erneut versuchen.',
                              ),
                            TextButton.icon(
                              icon: const Icon(Icons.compare_arrows),
                              label: const Text('Geräte vergleichen'),
                              onPressed: sync.isBusy
                                  ? null
                                  : () async {
                                      await Navigator.of(context).push(
                                        MaterialPageRoute<void>(
                                          builder: (_) =>
                                              _ComparePage(scope, row),
                                        ),
                                      );
                                      if (mounted) {
                                        setState(
                                          () => _data = sync.transferStatus(),
                                        );
                                      }
                                    },
                            ),
                            if (row.needsRetry)
                              TextButton.icon(
                                onPressed: sync.isBusy
                                    ? null
                                    : () async {
                                        await sync.retryTransfer(row);
                                        if (mounted) {
                                          setState(
                                            () => _data = sync.transferStatus(),
                                          );
                                        }
                                      },
                                icon: const Icon(Icons.refresh),
                                label: Text(
                                  row.indexFailed
                                      ? 'Bibliothek erneut abrufen'
                                      : 'Fehlgeschlagene Übertragungen wiederholen',
                                ),
                              ),
                          ],
                        ),
                      ),
                  ],
                );
              },
            ),
          Wrap(
            spacing: FundusSpace.x3,
            children: [
              if (vault.isPrimaryProfile && sync.peers.isNotEmpty)
                TextButton(
                  onPressed: sync.isBusy ? null : sync.syncAll,
                  child: const Text('Jetzt vollständig abgleichen'),
                ),
              TextButton(
                onPressed: () => scope.navigation.go(
                  const SettingsRoute(category: 'wartung'),
                ),
                child: const Text('Zur Sicherung'),
              ),
              TextButton(
                onPressed: () => setState(() => _data = sync.transferStatus()),
                child: const Text('Stand prüfen'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ComparePage extends StatefulWidget {
  const _ComparePage(this.scope, this.status);
  final FundusScopeState scope;
  final TransferStatus status;
  @override
  State<_ComparePage> createState() => _ComparePageState();
}

class _ComparePageState extends State<_ComparePage> {
  late final vault = widget.scope.library.library;
  late final unlocked = widget.scope.protection.isUnlocked;
  List<DeviceDifference> rows = [];
  bool busy = false;
  String? message;
  bool get valid =>
      identical(vault, widget.scope.library.library) &&
      unlocked == widget.scope.protection.isUnlocked &&
      widget.scope.sync.peers.any(
        (p) =>
            p.serverId == widget.status.peer.serverId &&
            p.token == widget.status.peer.token,
      );
  @override
  void initState() {
    super.initState();
    _run();
  }

  Future<void> _reviewMark(DeviceDifference row) async {
    if (!valid || busy) return;
    final scope = widget.scope;
    setState(() {
      busy = true;
      message = null;
    });
    bool visible() => valid && scope.library.workById(row.id) != null;
    var resolved = false;
    try {
      final item = await scope.sync.firstMarkConflict(widget.status, row.id);
      if (!mounted || !visible()) return;
      if (item == null) {
        message = 'Keine widersprüchlichen Marken gefunden.';
        return;
      }
      final deletion = item.localDeleted || item.remoteDeleted;
      final keep = await showDialog<bool>(
        context: context,
        builder: (ctx) => ListenableBuilder(
          listenable: Listenable.merge([
            scope.protection,
            scope.library,
            scope.settings,
          ]),
          builder: (_, _) => AlertDialog(
            title: const Text('Marke prüfen'),
            content: SingleChildScrollView(
              child: Text(
                !visible()
                    ? 'Zugriff geändert.'
                    : '${row.title}\n\n${item.description}\n\n${deletion ? "Auf einem Gerät wurde die Marke gelöscht, auf dem anderen geändert. Die geänderte Fassung kann als neue Marke erhalten bleiben." : "Die Marke wurde unterschiedlich geändert. Beide Fassungen können getrennt erhalten bleiben."}',
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Abbrechen'),
              ),
              if (visible() && deletion)
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('Löschung übernehmen'),
                ),
              if (visible())
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: Text(
                    deletion ? 'Als neue Marke behalten' : 'Beide behalten',
                  ),
                ),
            ],
          ),
        ),
      );
      if (!mounted || keep == null || !visible()) return;
      resolved = await scope.sync.decideMark(widget.status, item, keep: keep);
      if (!resolved) {
        message = 'Die Marke hat sich geändert. Bitte nochmals prüfen.';
      }
    } on Object {
      message =
          'Marke konnte nicht geprüft werden. Verbindung und Freigabe prüfen.';
    } finally {
      if (mounted) setState(() => busy = false);
    }
    if (resolved && mounted && visible()) await _run(sync: row);
  }

  Future<void> _run({DeviceDifference? sync, bool catalogue = false}) async {
    if (!valid || busy) return;
    setState(() {
      busy = true;
      message = null;
    });
    final controller = widget.scope.sync;
    final target = widget.status;
    try {
      if (catalogue) await controller.refreshCatalogue?.call(target.peer);
      if (sync != null && valid) {
        await controller.syncWith(
          target.peer,
          onlyLibrary: target.id,
          onlyWorks: {sync.id},
        );
        message = controller.failure;
      }
      if (!mounted || !valid) return;
      final current = (await controller.transferStatus()).firstWhere(
        (s) => s.id == target.id && s.peer.serverId == target.peer.serverId,
      );
      rows = await controller.compare(current);
    } on Object {
      message = 'Vergleich fehlgeschlagen. Verbindung und Freigabe prüfen.';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scope = widget.scope;
    return Scaffold(
      appBar: AppBar(
        title: Text('Vergleich · ${widget.status.name}'),
        actions: [
          IconButton(
            tooltip: 'Neu prüfen',
            onPressed: busy ? null : () => _run(),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: Listenable.merge([
          scope.library,
          scope.protection,
          scope.settings,
        ]),
        builder: (context, _) {
          if (!valid) {
            return const Center(
              child: Text('Zugriff geändert. Vergleich erneut öffnen.'),
            );
          }
          if (busy) return const Center(child: CircularProgressIndicator());
          return Column(
            children: [
              if (message != null) Text(message!),
              if (rows.any((r) => r.catalogue) &&
                  scope.sync.refreshCatalogue != null &&
                  vault!.listSources().any(
                    (s) =>
                        s.libraryId == widget.status.id &&
                        s.baseUrl == widget.status.peer.baseUrl,
                  ))
                TextButton(
                  onPressed: () => _run(catalogue: true),
                  child: const Text('Katalog aktualisieren'),
                ),
              if (rows.isEmpty && message == null)
                const Expanded(
                  child: Center(
                    child: Text('Keine sichtbaren Unterschiede gefunden.'),
                  ),
                ),
              if (rows.isNotEmpty)
                Expanded(
                  child: ListView.builder(
                    itemCount: rows.length,
                    itemBuilder: (context, i) {
                      final row = rows[i];
                      final work = scope.library.workById(row.id);
                      if (work == null &&
                          (!row.catalogue ||
                              vault!.workSummary(row.id) != null)) {
                        return const SizedBox.shrink();
                      }
                      return ListTile(
                        title: Text(row.title),
                        subtitle: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(row.labels.join(' · ')),
                            Wrap(
                              children: [
                                if (row.personal && work != null)
                                  TextButton(
                                    onPressed: () => _run(sync: row),
                                    child: const Text('Dieses Werk abgleichen'),
                                  ),
                                if (row.marksChanged && work != null)
                                  TextButton(
                                    onPressed: () => _reviewMark(row),
                                    child: const Text('Markenkonflikte prüfen'),
                                  ),
                                if (row.downloads.isNotEmpty && work != null)
                                  TextButton(
                                    onPressed: () async {
                                      await scope.downloads.download(
                                        work,
                                        only: row.downloads,
                                      );
                                      if (mounted) {
                                        setState(
                                          () => message =
                                              'Offline-Auftrag unter Downloads prüfen.',
                                        );
                                      }
                                    },
                                    child: const Text('Fehlende Dateien laden'),
                                  ),
                                if (work != null)
                                  TextButton(
                                    onPressed: () {
                                      Navigator.of(context).pop();
                                      scope.navigation.go(WorkRoute(row.id));
                                    },
                                    child: const Text('Werk öffnen'),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}
