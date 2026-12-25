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
        (_wasBusy && !sync.isBusy)) {
      _peerKey = sync.peers.map((p) => p.serverId).join('|');
      _identity = scope.library.works;
      _revision = sync.journalRevision;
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
                              'Bibliothek · ${row.name}',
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
