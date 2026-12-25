part of 'discovery_page.dart';

class ProgrammeEditor extends StatefulWidget {
  const ProgrammeEditor({
    super.key,
    required this.group,
    required this.store,
    required this.done,
  });
  final Programme group;
  final Discovery store;
  final VoidCallback done;
  @override
  State<ProgrammeEditor> createState() => _ProgrammeEditorState();
}

class _ProgrammeEditorState extends State<ProgrammeEditor> {
  String search = '';
  String? error;
  Programme get group => widget.group;
  Widget _field(
    String label,
    String value,
    ValueChanged<String> update, {
    bool number = false,
    Key? key,
  }) => Padding(
    padding: const EdgeInsets.only(top: FundusSpace.x4),
    child: TextFormField(
      key: key,
      initialValue: value,
      decoration: InputDecoration(labelText: label),
      keyboardType: number ? TextInputType.number : TextInputType.text,
      onChanged: (v) => setState(() => update(v)),
    ),
  );
  Widget _menu(
    String label,
    String current,
    Map<String, String> items,
    ValueChanged<String> update,
  ) => DropdownButtonFormField<String>(
    decoration: InputDecoration(labelText: label),
    key: ValueKey('$label/$current'),
    initialValue: items.containsKey(current) ? current : null,
    isExpanded: true,
    items: [
      for (final e in items.entries)
        DropdownMenuItem(
          value: e.key,
          child: Text(e.value, overflow: TextOverflow.ellipsis),
        ),
    ],
    onChanged: (v) {
      if (v != null) setState(() => update(v));
    },
  );
  Widget _option(String label, bool value, ValueChanged<bool> update) =>
      FilterChip(
        label: Text(label),
        selected: value,
        onSelected: (v) => setState(() => update(v)),
      );
  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final visible = scope.library.works;
    final matches = group.resolve(visible, scope.savedViews);
    final world = group.kind == GroupKind.world;
    final tv = group.kind == GroupKind.channel;
    return SettingsPage(
      title: '${group.kind.label} bearbeiten',
      subtitle: 'Die Vorschau folgt der aktuellen Auswahl.',
      children: [
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _field('Name', group.name, (v) => group.name = v),
              _option(
                'Auf der Startseite anzeigen',
                group.pinned,
                (v) => group.pinned = v,
              ),
              if (world) ...[
                _menu('Reihenfolge', group.order, {
                  'manual': 'Eigene Reihenfolge',
                  'year': 'Erscheinungsjahr',
                  'story': 'Chronologie der Handlung',
                }, (v) => group.order = v),
                _field('Werk hinzufügen …', search, (v) => search = v),
                for (final work
                    in visible
                        .where(
                          (w) =>
                              !group.members.contains(w.id) &&
                              '${w.title} ${w.subtitle}'.toLowerCase().contains(
                                search.toLowerCase(),
                              ),
                        )
                        .take(6))
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(work.title),
                    subtitle: Text(work.mediaType?.label ?? work.kind),
                    trailing: const Icon(Icons.add),
                    onTap: () => setState(() => group.members.add(work.id)),
                  ),
                for (final work in matches)
                  Column(
                    key: ValueKey(work.id),
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Divider(),
                      Text(
                        work.title,
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      Wrap(
                        children: [
                          if (group.order == 'manual')
                            for (final direction in [-1, 1])
                              IconButton(
                                tooltip: direction < 0
                                    ? 'Nach oben'
                                    : 'Nach unten',
                                icon: Icon(
                                  direction < 0
                                      ? Icons.arrow_upward
                                      : Icons.arrow_downward,
                                ),
                                onPressed: () {
                                  final i = matches.indexOf(work) + direction;
                                  if (i < 0 || i >= matches.length) return;
                                  final a = group.members.indexOf(work.id),
                                      b = group.members.indexOf(matches[i].id);
                                  setState(() {
                                    group.members[a] = matches[i].id;
                                    group.members[b] = work.id;
                                  });
                                },
                              ),
                          IconButton(
                            tooltip: 'Aus Medienwelt nehmen',
                            icon: const Icon(Icons.remove_circle_outline),
                            onPressed: () => setState(() {
                              group.members.remove(work.id);
                              group.chronology.remove(work.id);
                              group.relations.remove(work.id);
                            }),
                          ),
                        ],
                      ),
                      _field(
                        'Bezug, etwa Vorgeschichte oder Verfilmung',
                        group.relations[work.id] ?? '',
                        (v) => group.relations[work.id] = v,
                      ),
                      _field(
                        'Position in der Handlung',
                        '${group.chronology[work.id] ?? ""}',
                        (v) {
                          final n = int.tryParse(v);
                          if (n == null) {
                            group.chronology.remove(work.id);
                          } else {
                            group.chronology[work.id] = n;
                          }
                        },
                        number: true,
                      ),
                    ],
                  ),
              ] else ...[
                _menu('Quelle', group.source, {
                  '': 'Alle sichtbaren Quellen',
                  for (final s in scope.library.sources) s.id: s.displayName,
                }, (v) => group.source = v),
                _menu(
                  'Regeln verbinden',
                  group.any ? 'any' : 'all',
                  {
                    'all': 'Alle Bedingungen (UND)',
                    'any': 'Mindestens eine (ODER)',
                  },
                  (v) => group.any = v == 'any',
                ),
                _menu('Medientyp', group.type, {
                  '': 'Alle',
                  for (final t in MediaTypes.all)
                    if ((!tv || t.showsVideo) &&
                        (!t.protected || scope.protection.isUnlocked))
                      t.id: t.label,
                }, (v) => group.type = v),
                _field(
                  'Genres oder Tags, durch Komma getrennt',
                  group.tag,
                  (v) => group.tag = v,
                ),
                Row(
                  children: [
                    Expanded(
                      child: _field(
                        'Ab Jahr',
                        '${group.fromYear ?? ""}',
                        (v) => group.fromYear = int.tryParse(v),
                        number: true,
                      ),
                    ),
                    const SizedBox(width: FundusSpace.x3),
                    Expanded(
                      child: _field(
                        'Bis Jahr',
                        '${group.toYear ?? ""}',
                        (v) => group.toYear = int.tryParse(v),
                        number: true,
                      ),
                    ),
                  ],
                ),
                Wrap(
                  spacing: FundusSpace.x3,
                  children: [
                    _option(
                      'Favoriten',
                      group.favourite,
                      (v) => group.favourite = v,
                    ),
                    _option(
                      'Nicht abgeschlossen',
                      group.unfinished,
                      (v) => group.unfinished = v,
                    ),
                    _option(
                      'Nicht begonnen',
                      group.unstarted,
                      (v) => group.unstarted = v,
                    ),
                  ],
                ),
                if (scope.savedViews.isNotEmpty) ...[
                  const Text('Gespeicherte Filter'),
                  Wrap(
                    spacing: FundusSpace.x3,
                    children: [
                      for (final view in scope.savedViews)
                        _option(view.name, group.saved.contains(view.id), (
                          value,
                        ) {
                          if (value) {
                            group.saved.add(view.id);
                          } else {
                            group.saved.remove(view.id);
                          }
                        }),
                    ],
                  ),
                ],
                if (tv) ...[
                  _menu(
                    'Folgen pro Wechsel',
                    '${group.rotation}',
                    {for (var i = 1; i <= 10; i++) '$i': '$i'},
                    (v) => group.rotation = int.parse(v),
                  ),
                  _menu(
                    'Start der Rotation am 01.01.2020 (Ortszeit)',
                    '${group.startHour}',
                    {for (var i = 0; i < 24; i++) '$i': '$i Uhr'},
                    (v) => group.startHour = int.parse(v),
                  ),
                  _option(
                    'Serien und Filme mischen',
                    group.shuffled,
                    (v) => group.shuffled = v,
                  ),
                ],
              ],
            ],
          ),
        ),
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${matches.length} passende Werke',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              if (!world)
                for (final w in matches.take(6)) Text(w.title),
              if (error != null)
                Text(
                  error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              Wrap(
                spacing: FundusSpace.x3,
                children: [
                  FilledButton(
                    onPressed: () async {
                      group.name = group.name.trim();
                      if (group.name.isEmpty ||
                          group.name.length > 80 ||
                          (group.fromYear ?? 0) > (group.toYear ?? 9999) ||
                          (world && group.members.isEmpty)) {
                        setState(
                          () => error =
                              'Namen, Jahresbereich und Auswahl prüfen.',
                        );
                        return;
                      }
                      await widget.store.save(group);
                      if (mounted) widget.done();
                    },
                    child: const Text('Speichern'),
                  ),
                  TextButton(
                    onPressed: widget.done,
                    child: const Text('Abbrechen'),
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
