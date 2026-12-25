part of 'settings_screen.dart';

class _Protection extends StatefulWidget {
  const _Protection();

  @override
  State<_Protection> createState() => _ProtectionState();
}

class _ProtectionState extends State<_Protection> {
  final _pinController = TextEditingController();
  final _unlockController = TextEditingController();
  String? _complaint;

  @override
  void dispose() {
    _pinController.dispose();
    _unlockController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final protection = scope.protection;
    final theme = Theme.of(context);
    final tokens = context.fundus;

    return SettingsPage(
      title: 'Schutzmodus',
      subtitle:
          'Gilt für dieses Gerät. Die PIN liegt hier und nicht in der '
          'Bibliothek — ein Bibliotheksordner wird geteilt, ein Schlüssel '
          'nicht.',
      children: [
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Was verdeckt wird', style: theme.textTheme.titleMedium),
              const SizedBox(height: FundusSpace.x3),
              RadioGroup<ProtectionMode>(
                groupValue: protection.mode,
                onChanged: (value) {
                  if (!protection.canChangeProtection || value == null) return;
                  unawaited(protection.setMode(value));
                },
                child: Column(
                  children: [
                    for (final mode in ProtectionMode.values)
                      if (mode != ProtectionMode.blur)
                        RadioListTile<ProtectionMode>(
                          contentPadding: EdgeInsets.zero,
                          enabled: protection.canChangeProtection,
                          value: mode,
                          title: Text(mode.label),
                          subtitle: Text(
                            mode.description,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: tokens.textMuted,
                            ),
                          ),
                        ),
                  ],
                ),
              ),
              DropdownButtonFormField<int>(
                initialValue: scope.settings.lockAfterMinutes,
                isExpanded: true,
                decoration: const InputDecoration(
                  labelText: 'Automatisch sperren',
                ),
                items: [
                  for (final n in [-1, 0, 1, 5, 15, 30])
                    DropdownMenuItem(
                      value: n,
                      child: Text(switch (n) {
                        -1 => 'Beim Beenden',
                        0 => 'Im Hintergrund',
                        1 => 'Nach einer Minute Inaktivität',
                        _ => 'Nach $n Minuten Inaktivität',
                      }),
                    ),
                ],
                onChanged: !protection.canChangeProtection
                    ? null
                    : (n) {
                        if (n != null) unawaited(scope.setPrivacyTimeout(n));
                      },
              ),
              const Text(
                'Beim Sperren werden geschützte Inhalte geschlossen. Andere Audiowiedergaben laufen weiter.',
              ),
              if (!protection.canChangeProtection)
                const Text(
                  'Zum Ändern zuerst unten mit der bisherigen PIN entsperren.',
                ),
            ],
          ),
        ),
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('PIN', style: theme.textTheme.titleMedium),
              const SizedBox(height: FundusSpace.x2),
              Text(
                protection.hasPin
                    ? 'Eine PIN ist gesetzt. Eine neue ersetzt sie; ein '
                          'leeres Feld nimmt sie weg.'
                    : 'Ohne PIN lässt sich der Schutz nur ein- und '
                          'ausschalten, nicht öffnen.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: tokens.textMuted,
                ),
              ),
              const SizedBox(height: FundusSpace.x4),
              Row(
                children: [
                  SizedBox(
                    width: 180,
                    child: TextField(
                      controller: _pinController,
                      enabled: protection.canChangeProtection,
                      obscureText: true,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(labelText: 'Neue PIN'),
                    ),
                  ),
                  const SizedBox(width: FundusSpace.x4),
                  FilledButton(
                    onPressed: !protection.canChangeProtection
                        ? null
                        : () async {
                            await protection.setPin(_pinController.text);
                            _pinController.clear();
                            setState(() => _complaint = null);
                          },
                    child: const Text('Übernehmen'),
                  ),
                  if (protection.hasPin) ...[
                    const SizedBox(width: FundusSpace.x3),
                    TextButton(
                      onPressed: !protection.canChangeProtection
                          ? null
                          : () => unawaited(protection.setPin('')),
                      child: const Text('PIN entfernen'),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
        if (protection.hasPin)
          SettingsCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Für diese Sitzung',
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                    Text(
                      protection.canChangeProtection ? 'Entsperrt' : 'Gesperrt',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: protection.canChangeProtection
                            ? tokens.success
                            : tokens.textFaint,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: FundusSpace.x2),
                Text(
                  'Beim nächsten Start ist wieder zu — das ist der Sinn.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: tokens.textMuted,
                  ),
                ),
                const SizedBox(height: FundusSpace.x4),
                if (protection.canChangeProtection)
                  OutlinedButton.icon(
                    onPressed: protection.lock,
                    icon: Icon(FundusIcons.protected, size: FundusIcons.sizeSm),
                    label: const Text('Jetzt sperren'),
                  )
                else
                  Row(
                    children: [
                      SizedBox(
                        width: 180,
                        child: TextField(
                          controller: _unlockController,
                          obscureText: true,
                          keyboardType: TextInputType.number,
                          onSubmitted: (_) => _unlock(protection),
                          decoration: const InputDecoration(labelText: 'PIN'),
                        ),
                      ),
                      const SizedBox(width: FundusSpace.x4),
                      FilledButton(
                        onPressed: () => _unlock(protection),
                        child: const Text('Entsperren'),
                      ),
                    ],
                  ),
                if (_complaint case final complaint?) ...[
                  const SizedBox(height: FundusSpace.x3),
                  Text(
                    complaint,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: tokens.danger,
                    ),
                  ),
                ],
              ],
            ),
          ),
      ],
    );
  }

  Future<void> _unlock(ProtectionController protection) async {
    final opened = await protection.unlock(_unlockController.text);
    if (!mounted) return;
    setState(
      () => _complaint = opened
          ? null
          : protection.isLockedOut
          ? 'Zu viele Fehlversuche. Bitte später erneut versuchen.'
          : 'Die PIN stimmt nicht.',
    );
    if (opened) _unlockController.clear();
  }
}

/// What a reader starts with.
///
/// A work that has been read keeps its own setting — someone who reads one
/// series right to left does not want that for everything — so what is set
/// here is the starting point for works that have not been opened yet. It
/// lives in the vault, beside the per-work settings it stands in for.
class _Reader extends StatefulWidget {
  const _Reader();

  @override
  State<_Reader> createState() => _ReaderState();
}

class _ReaderState extends State<_Reader> {
  PublicationReaderProfile? _pages;
  ReflowReaderProfile? _text;
  bool _loading = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_loading) unawaited(_load());
  }

  Future<void> _load() async {
    final vault = FundusScope.of(context).library.library;
    if (vault == null) {
      setState(() => _loading = false);
      return;
    }
    final pages = await vault.loadReaderProfile();
    final text = await vault.loadTextProfile();
    if (!mounted) return;
    setState(() {
      _pages = pages;
      _text = text;
      _loading = false;
    });
  }

  Future<void> _savePages(PublicationReaderProfile value) async {
    setState(() => _pages = value);
    await FundusScope.of(context).library.library?.saveReaderProfile(value);
  }

  Future<void> _saveText(ReflowReaderProfile value) async {
    setState(() => _text = value);
    await FundusScope.of(context).library.library?.saveTextProfile(value);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = context.fundus;
    final pages = _pages;
    final text = _text;

    return SettingsPage(
      title: 'Reader',
      subtitle:
          'Womit ein Werk aufgeht, das noch nie geöffnet wurde. Ein gelesenes '
          'Werk behält, was dort eingestellt wurde.',
      children: [
        if (_loading)
          const SettingsCard(child: LinearProgressIndicator())
        else if (pages == null || text == null)
          SettingsCard(
            child: Text(
              'Ohne geöffnete Bibliothek gibt es nichts einzustellen — die '
              'Voreinstellungen liegen bei der Bibliothek.',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: tokens.textMuted,
              ),
            ),
          )
        else ...[
          SettingsCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Comics, Manga und Dokumente',
                  style: theme.textTheme.titleMedium,
                ),
                const SizedBox(height: FundusSpace.x4),
                _Choices(
                  label: 'Anzeige',
                  children: [
                    for (final layout in PublicationReaderLayout.values)
                      ChoiceChip(
                        selected: pages.layout == layout,
                        onSelected: (_) =>
                            _savePages(pages.copyWith(layout: layout)),
                        label: Text(layout.label),
                      ),
                  ],
                ),
                _Choices(
                  label: 'Leserichtung',
                  children: [
                    for (final direction in PublicationReadingDirection.values)
                      ChoiceChip(
                        selected: pages.readingDirection == direction,
                        onSelected: (_) => _savePages(
                          pages.copyWith(readingDirection: direction),
                        ),
                        label: Text(direction.label),
                      ),
                  ],
                ),
                _Choices(
                  label: 'Größe',
                  children: [
                    for (final scale in PublicationPageScale.values)
                      ChoiceChip(
                        selected: pages.pageScale == scale,
                        onSelected: (_) =>
                            _savePages(pages.copyWith(pageScale: scale)),
                        label: Text(scale.label),
                      ),
                  ],
                ),
                Text('Maximale Bildbreite', style: theme.textTheme.labelLarge),
                Slider(
                  value: pages.readerWidth,
                  min: .4,
                  max: 1,
                  divisions: 6,
                  label: '${(pages.readerWidth * 100).round()} %',
                  onChanged: (value) =>
                      _savePages(pages.copyWith(readerWidth: value)),
                ),
                _Choices(
                  label: 'Seitliches Tippen',
                  children: [
                    for (final navigation in PublicationTapNavigation.values)
                      ChoiceChip(
                        selected: pages.tapNavigation == navigation,
                        onSelected: (_) => _savePages(
                          pages.copyWith(tapNavigation: navigation),
                        ),
                        label: Text(navigation.label),
                      ),
                  ],
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: pages.firstPageIsCover,
                  onChanged: (value) =>
                      _savePages(pages.copyWith(firstPageIsCover: value)),
                  title: const Text('Erste Seite ist das Cover'),
                  subtitle: Text(
                    'Sonst steht sie in der ersten Doppelseite.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: tokens.textMuted,
                    ),
                  ),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: pages.invertTapZones,
                  onChanged: (value) =>
                      _savePages(pages.copyWith(invertTapZones: value)),
                  title: const Text('Tippbereiche vertauschen'),
                  subtitle: Text(
                    'Für Linkshänder oder für Leserichtungen, die sich falsch '
                    'anfühlen.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: tokens.textMuted,
                    ),
                  ),
                ),
              ],
            ),
          ),
          SettingsCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Bücher und Light Novels',
                  style: theme.textTheme.titleMedium,
                ),
                const SizedBox(height: FundusSpace.x4),
                _Choices(
                  label: 'Schrift',
                  children: [
                    for (final family in ReflowFontFamily.values)
                      ChoiceChip(
                        selected: text.fontFamily == family,
                        onSelected: (_) =>
                            _saveText(text.copyWith(fontFamily: family)),
                        label: Text(_fontLabel(family)),
                      ),
                  ],
                ),
                _Choices(
                  label: 'Grund',
                  children: [
                    for (final ground in ReflowTheme.values)
                      ChoiceChip(
                        selected: text.theme == ground,
                        onSelected: (_) =>
                            _saveText(text.copyWith(theme: ground)),
                        label: Text(_groundLabel(ground)),
                      ),
                  ],
                ),
                const SizedBox(height: FundusSpace.x3),
                Text('Schriftgröße', style: theme.textTheme.labelLarge),
                Slider(
                  value: text.fontSize,
                  min: 13,
                  max: 32,
                  divisions: 19,
                  label: '${text.fontSize.round()} pt',
                  onChanged: (value) =>
                      setState(() => _text = text.copyWith(fontSize: value)),
                  onChangeEnd: (value) =>
                      _saveText(text.copyWith(fontSize: value)),
                ),
                Text('Zeilenabstand', style: theme.textTheme.labelLarge),
                Slider(
                  value: text.lineHeight,
                  min: 1.2,
                  max: 2.2,
                  divisions: 10,
                  label: text.lineHeight.toStringAsFixed(2),
                  onChanged: (value) =>
                      setState(() => _text = text.copyWith(lineHeight: value)),
                  onChangeEnd: (value) =>
                      _saveText(text.copyWith(lineHeight: value)),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  static String _fontLabel(ReflowFontFamily family) => switch (family) {
    ReflowFontFamily.system => 'System',
    ReflowFontFamily.serif => 'Serif',
    ReflowFontFamily.sansSerif => 'Serifenlos',
    ReflowFontFamily.monospace => 'Feste Breite',
  };

  static String _groundLabel(ReflowTheme ground) => switch (ground) {
    ReflowTheme.followApp => 'Wie die App',
    ReflowTheme.paper => 'Papier',
    ReflowTheme.sepia => 'Sepia',
    ReflowTheme.night => 'Nacht',
  };
}

/// A labelled row of choices, as the reader's own sheet lays them out.
class _Choices extends StatelessWidget {
  const _Choices({required this.label, required this.children});

  final String label;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: FundusSpace.x4),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: FundusSpace.x2),
        Wrap(
          spacing: FundusSpace.x2,
          runSpacing: FundusSpace.x2,
          children: children,
        ),
      ],
    ),
  );
}

/// Saved views — a filter given a name.
///
/// What is saved is what is *filtered*: the area, the origin, the sort and
/// the search text. Not „Ordnen nach": that is a toggle people flip while
/// looking at something, not part of what they were looking for. The views
/// live in the vault, so they are the same on every device that opens it.
class _Search extends StatefulWidget {
  const _Search();

  @override
  State<_Search> createState() => _SearchState();
}

class _SearchState extends State<_Search> {
  final _nameController = TextEditingController();
  List<LibrarySavedView>? _views;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_views == null) unawaited(_load());
  }

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final vault = FundusScope.of(context).library.library;
    final views = await vault?.loadSavedViews() ?? const <LibrarySavedView>[];
    if (!mounted) return;
    setState(() => _views = views);
  }

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final theme = Theme.of(context);
    final tokens = context.fundus;
    final views = _views;
    final filter = scope.filter;

    return SettingsPage(
      title: 'Suche & Filter',
      subtitle:
          'Eine Ansicht ist ein Filter mit einem Namen. Sie liegt bei der '
          'Bibliothek, gilt also auf jedem Gerät, das sie öffnet.',
      children: [
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Aktuelle Ansicht sichern',
                style: theme.textTheme.titleMedium,
              ),
              const SizedBox(height: FundusSpace.x2),
              Text(
                _describe(filter),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: tokens.textMuted,
                ),
              ),
              const SizedBox(height: FundusSpace.x4),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _nameController,
                      decoration: const InputDecoration(
                        labelText: 'Name der Ansicht',
                      ),
                    ),
                  ),
                  const SizedBox(width: FundusSpace.x4),
                  FilledButton(
                    onPressed: () async {
                      final name = _nameController.text.trim();
                      if (name.isEmpty) return;
                      final vault = scope.library.library;
                      if (vault == null) return;
                      final saved = await vault.saveView(
                        name,
                        scope.filter.toQuery(),
                      );
                      _nameController.clear();
                      if (!mounted) return;
                      setState(() => _views = saved);
                    },
                    child: const Text('Sichern'),
                  ),
                ],
              ),
            ],
          ),
        ),
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Gespeicherte Ansichten',
                style: theme.textTheme.titleMedium,
              ),
              const SizedBox(height: FundusSpace.x3),
              if (views == null)
                const LinearProgressIndicator()
              else if (views.isEmpty)
                Text(
                  'Noch keine. Stelle in der Bibliothek ein, was du sehen '
                  'willst, und sichere es hier unter einem Namen.',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: tokens.textFaint,
                  ),
                )
              else
                for (final view in views)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      FundusIcons.filter,
                      size: FundusIcons.sizeMd,
                      color: tokens.textMuted,
                    ),
                    title: Text(view.name),
                    subtitle: Text(
                      _describeQuery(view.query),
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: tokens.textFaint,
                      ),
                    ),
                    onTap: () => scope.applySavedView(view),
                    trailing: IconButton(
                      onPressed: () async {
                        final vault = scope.library.library;
                        if (vault == null) return;
                        final left = await vault.deleteSavedView(view.id);
                        if (!mounted) return;
                        setState(() => _views = left);
                      },
                      icon: Icon(FundusIcons.close, size: FundusIcons.sizeMd),
                      tooltip: 'Ansicht löschen',
                    ),
                  ),
            ],
          ),
        ),
      ],
    );
  }

  static String _describe(WorkFilter filter) {
    final parts = <String>[
      if (filter.mediaTypeId case final id?)
        MediaTypes.byId(id)?.label ?? id
      else
        'Alle Werke',
      if (filter.text.isNotEmpty) 'Suche „${filter.text}"',
      if (filter.origins.isNotEmpty)
        filter.origins.map((origin) => origin.label).join(', '),
      filter.sort.label,
    ];
    return parts.join(' · ');
  }

  static String _describeQuery(LibraryWorkQuery query) {
    final parts = <String>[
      if (query.text.isNotEmpty) 'Suche „${query.text}"',
      if (query.kinds.isNotEmpty)
        MediaTypes.all
            .where(
              (type) => type.workKinds.intersection(query.kinds).isNotEmpty,
            )
            .map((type) => type.label)
            .join(', ')
            .toString(),
      if (query.offlineOnly) 'Offline gesichert',
    ];
    return parts.isEmpty ? 'Alles' : parts.join(' · ');
  }
}

/// What the shared side costs and what to do about it.
///
/// „Wartung" here means the two things that actually accumulate: the copies
/// fetched for reading, and the index of a paired library. Neither holds
/// anything irreplaceable — that is the point of showing them together with
/// a way to throw them away.
/// A category nothing claims.
///
/// Every area in the catalogue has a page now, so this is reached only by an
/// address that was mistyped or one that used to exist. Saying so beats a
/// blank screen.
class _Unknown extends StatelessWidget {
  const _Unknown({required this.category});

  final String category;

  @override
  Widget build(BuildContext context) => SettingsPage(
    title: 'Einstellungen',
    subtitle: 'Den Bereich „$category" gibt es nicht.',
    children: const [],
  );
}
