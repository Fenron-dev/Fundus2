import 'dart:async';
import 'package:flutter/material.dart';
import 'package:fundus_core/fundus_core.dart';
import 'package:fundus_design/fundus_design.dart';
import '../../app/fundus_scope.dart';

class PersonalHistoryButton extends StatelessWidget {
  const PersonalHistoryButton({super.key, required this.workId});
  final String workId;

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final library = scope.library.library;
    if (library == null) return const SizedBox.shrink();
    return OutlinedButton.icon(
      icon: const Icon(Icons.restore),
      label: const Text('Stände und Marken'),
      onPressed: () => showDialog<void>(
        context: context,
        builder: (_) => _History(scope: scope, vault: library, id: workId),
      ),
    );
  }
}

class _History extends StatefulWidget {
  const _History({required this.scope, required this.vault, required this.id});
  final FundusScopeState scope;
  final FundusLibrary vault;
  final String id;
  @override
  State<_History> createState() => _HistoryState();
}

class _HistoryState extends State<_History> {
  bool busy = false;
  String? message;
  late final _updates = Listenable.merge([
    widget.scope.protection,
    widget.scope.library,
  ]);
  bool get available {
    final scope = widget.scope;
    final work = scope.library.workById(widget.id);
    return identical(scope.library.library, widget.vault) &&
        work != null &&
        !scope.protection.hides(work);
  }

  Future<void> restore({
    LibraryPlaybackRevision? position,
    String? mark,
  }) async {
    final scope = widget.scope;
    final vault = widget.vault;
    if (!available || busy || vault.isReadOnly) return;
    final revision = vault.loadProgress(widget.id)?.revision;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          mark == null ? 'Früheren Stand übernehmen?' : 'Marke zurückholen?',
        ),
        content: Text(
          mark == null
              ? 'Der bisherige Stand bleibt im Verlauf. Der nächste Abgleich überträgt die neue Position.'
              : 'Die Marke wird als neuer Eintrag angelegt.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Abbrechen'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Wiederherstellen'),
          ),
        ],
      ),
    );
    if (!mounted || ok != true || !available) return;
    setState(() {
      busy = true;
      message = null;
    });
    try {
      if (position != null) {
        if (vault.loadProgress(widget.id)?.revision != revision ||
            !vault
                .playbackTracks(widget.id)
                .any((t) => t.fileId == position.fileId)) {
          setState(
            () => message =
                'Stand oder Datei hat sich geändert. Bitte nochmals prüfen.',
          );
          return;
        }
        final saved = vault.saveMediaProgress(
          workId: widget.id,
          fileId: position.fileId!,
          position: position.position,
          expectedRevision: revision ?? 0,
          finished: position.finished,
          deviceId: scope.settings.deviceKey,
          deviceName: scope.settings.deviceName,
          checkpoint: true,
        );
        await vault.persistProgressCheckpoint(saved);
      } else {
        await vault.recoverMark(widget.id, mark!);
      }
      if (!mounted || !available) return;
      scope.library.refreshWork(widget.id);
      unawaited(scope.sync.pushWork(widget.id));
      message = 'Wiederhergestellt.';
    } on Object {
      message =
          'Wiederherstellung nicht vollständig. Bitte Datei und Schreibzugriff prüfen.';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  String stamp(DateTime date) => date.toLocal().toString().substring(0, 16);

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _updates,
    builder: (context, _) {
      final vault = widget.vault;
      final visible = available;
      final positions = visible
          ? vault.listProgressRevisions(widget.id)
          : <LibraryPlaybackRevision>[];
      final marks = visible
          ? vault.recoverableMarks(widget.id)
          : <({String id, String text, DateTime deletedAt})>[];
      final writable = visible && !busy && !vault.isReadOnly;
      return AlertDialog(
        title: const Text('Stände und Marken'),
        content: SizedBox(
          width: MediaQuery.sizeOf(context).width * .8,
          height: MediaQuery.sizeOf(context).height * .55,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (busy) const LinearProgressIndicator(),
              if (message != null && visible) Text(message!),
              if (!visible)
                const Text('Dieses Werk ist nicht mehr verfügbar.')
              else if (positions.isEmpty && marks.isEmpty)
                const Text(
                  'Noch keine gespeicherten Stände oder gelöschten Marken in diesem Profil.',
                )
              else
                Expanded(
                  child: ListView.separated(
                    itemCount: marks.length + positions.length,
                    separatorBuilder: (_, _) =>
                        const Divider(height: FundusSpace.x2),
                    itemBuilder: (context, index) {
                      if (index < marks.length) {
                        final mark = marks[index];
                        return ListTile(
                          leading: const Icon(Icons.bookmark_remove_outlined),
                          title: Text(
                            mark.text,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text('Gelöscht · ${stamp(mark.deletedAt)}'),
                          trailing: IconButton(
                            icon: const Icon(Icons.restore),
                            tooltip: 'Marke zurückholen',
                            onPressed: writable
                                ? () => restore(mark: mark.id)
                                : null,
                          ),
                        );
                      }
                      final row = positions[index - marks.length];
                      final device = row.deviceName.isEmpty
                          ? row.deviceId
                          : row.deviceName;
                      return ListTile(
                        leading: Icon(
                          row.checkpoint ? Icons.flag_outlined : Icons.schedule,
                        ),
                        title: Text(
                          '${row.position.displayValue}${row.finished ? " · Fertig" : ""}',
                        ),
                        subtitle: Text('${stamp(row.createdAt)} · $device'),
                        trailing: IconButton(
                          icon: const Icon(Icons.restore),
                          tooltip: 'Stand übernehmen',
                          onPressed: writable && row.fileId != null
                              ? () => restore(position: row)
                              : null,
                        ),
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Schließen'),
          ),
        ],
      );
    },
  );
}
