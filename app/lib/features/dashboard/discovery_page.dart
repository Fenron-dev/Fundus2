import 'dart:async';
import 'package:flutter/material.dart';
import 'package:fundus_design/fundus_design.dart'
    show FundusSpace, FundusOrigin;
import 'package:fundus_core/fundus_core.dart';
import '../../app/app_navigation.dart';
import '../../app/fundus_scope.dart';
import '../../data/discovery.dart';
import '../../data/media_type.dart';
import '../../data/work_view.dart';
import '../../media/playback_controller.dart';
import '../settings/settings_shell.dart';

part 'programme_editor.dart';
part 'programme_actions.dart';

const _days = [
  'Montag',
  'Dienstag',
  'Mittwoch',
  'Donnerstag',
  'Freitag',
  'Samstag',
  'Sonntag',
];

const _sections = {
  'picks': 'Vorschläge',
  'continue': 'Fortsetzen',
  'favourites': 'Favoriten',
  'lists': 'Listen',
  'played': 'Zuletzt gesehen',
  'recent': 'Zuletzt hinzugefügt',
  'types': 'Medientypen',
};

class DiscoveryPage extends StatelessWidget {
  const DiscoveryPage({super.key});
  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final vault = scope.library.library;
    if (vault == null) {
      return const Center(child: Text('Zuerst eine Bibliothek öffnen.'));
    }
    return _Manager(
      key: ObjectKey(vault),
      store: Discovery(scope.settings, vault),
    );
  }
}

class _Manager extends StatefulWidget {
  const _Manager({super.key, required this.store});
  final Discovery store;
  @override
  State<_Manager> createState() => _ManagerState();
}

class _ManagerState extends State<_Manager> {
  Programme? editing;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) FundusScope.of(context).reloadSavedViews();
    });
  }

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final store = widget.store;
    final hidden = store.hidden;
    final groups = store.groups;
    if (editing case final group?) {
      return ProgrammeEditor(
        group: group,
        store: store,
        done: () => setState(() => editing = null),
      );
    }
    return SettingsPage(
      title: 'Regale, Medienwelten & TV',
      subtitle:
          'Eigene Auswahl für dieses Profil auf diesem Gerät. Nur sichtbare Werke werden einbezogen.',
      children: [
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Neu anlegen',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              Wrap(
                spacing: FundusSpace.x3,
                runSpacing: FundusSpace.x1,
                children: [
                  for (final kind in GroupKind.values)
                    FilledButton.tonalIcon(
                      icon: const Icon(Icons.add),
                      label: Text(kind.label),
                      onPressed: () =>
                          setState(() => editing = Programme(kind)),
                    ),
                ],
              ),
              const Text(
                'Ein Regal folgt deinen Filtern. Eine Medienwelt verbindet Bücher, Filme und weitere Werke. Ein Sender spielt Videos in einer festen Rotation.',
              ),
            ],
          ),
        ),
        for (final group in groups)
          _GroupCard(
            key: ValueKey(group.id),
            group: group,
            onEdit: () => setState(() => editing = group),
            onDelete: () async {
              final ok = await showDialog<bool>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: Text('${group.kind.label} entfernen?'),
                  content: const Text(
                    'Die Werke und Offline-Kopien bleiben erhalten.',
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: const Text('Abbrechen'),
                    ),
                    FilledButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: const Text('Entfernen'),
                    ),
                  ],
                ),
              );
              if (ok != true || !mounted) return;
              if (group.kind == GroupKind.shelf) {
                await scope.offline.removeRule('shelf:smart/${group.id}');
              }
              await store.remove(group.id);
            },
          ),
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Startseite anpassen',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const Text(
                'Vorschläge beruhen auf Fortschritt, Favoriten und Bewertungen dieses Profils. Die Auswertung bleibt auf dem Gerät.',
              ),
              Wrap(
                spacing: FundusSpace.x3,
                children: [
                  for (final section in _sections.entries)
                    FilterChip(
                      label: Text(section.value),
                      selected: !hidden.contains(section.key),
                      onSelected: (value) {
                        if (value) {
                          hidden.remove(section.key);
                        } else {
                          hidden.add(section.key);
                        }
                        store.setHidden(hidden);
                      },
                    ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _GroupCard extends StatefulWidget {
  const _GroupCard({
    super.key,
    required this.group,
    required this.onEdit,
    required this.onDelete,
  });
  final Programme group;
  final VoidCallback onEdit, onDelete;
  @override
  State<_GroupCard> createState() => _GroupCardState();
}

class _GroupCardState extends State<_GroupCard> {
  int limit = 12;
  bool expand = false;
  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final group = widget.group;
    final works = group.resolve(scope.library.works, scope.savedViews);
    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${group.kind.label} · ${group.name}',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          Wrap(
            spacing: FundusSpace.x3,
            children: [
              TextButton(
                onPressed: () => setState(() => expand = !expand),
                child: Text(
                  expand ? 'Schließen' : '${works.length} Werke anzeigen',
                ),
              ),
              TextButton(
                onPressed: widget.onEdit,
                child: const Text('Bearbeiten'),
              ),
              IconButton(
                onPressed: widget.onDelete,
                icon: const Icon(Icons.delete_outline),
                tooltip: 'Auswahl entfernen',
              ),
            ],
          ),
          if (group.kind == GroupKind.channel && works.isNotEmpty)
            _Guide(group: group, works: works),
          if (group.kind == GroupKind.shelf && works.isNotEmpty)
            _OfflinePreview(group: group),
          if (group.kind == GroupKind.world && works.isNotEmpty) ...[
            LinearProgressIndicator(
              value: works.where((w) => w.finished).length / works.length,
            ),
            Text(
              '${works.where((w) => w.finished).length} von ${works.length} abgeschlossen',
            ),
            if (works.where((w) => !w.finished).firstOrNull case final next?)
              TextButton(
                onPressed: () => scope.navigation.go(WorkRoute(next.id)),
                child: Text('Weiter mit „${next.title}“'),
              ),
          ],
          if (expand) ...[
            for (final w in works.take(limit))
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(w.title),
                subtitle: Text(
                  [
                    w.mediaType?.label ?? w.kind,
                    if (w.summary.publishedYear != null)
                      '${w.summary.publishedYear}',
                    ?group.relations[w.id],
                    ?w.progressLabel,
                  ].join(' · '),
                ),
                trailing: w.finished
                    ? const Icon(Icons.check)
                    : const Icon(Icons.chevron_right),
                onTap: () => scope.navigation.go(WorkRoute(w.id)),
              ),
            if (works.length > limit)
              TextButton(
                onPressed: () => setState(() => limit += 25),
                child: const Text('Weitere anzeigen'),
              ),
          ],
        ],
      ),
    );
  }
}
