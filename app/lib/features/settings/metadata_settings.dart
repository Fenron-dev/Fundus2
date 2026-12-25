part of 'settings_screen.dart';

/// The protected shelf.
///
/// Two separate things, deliberately: whether protected works are hidden,
/// and whether this session is unlocked. The first is a setting; the second
/// happens once and lapses when the app closes, because a lock that stays
/// open is a decoration.
/// Wo die Zugangsdaten der Metadatendienste stehen.
///
/// Bisher gab es sie nur im Abgleich-Dialog eines einzelnen Werks, und auch
/// dort erst, nachdem man den richtigen Dienst ausgewählt hatte. Wer einen
/// Schlüssel hinterlegen wollte, suchte ihn in den Einstellungen — und fand
/// nichts. Ein Zugangsdatum gehört dorthin, wo man es sucht.
/// Eigene Eigenschaften und die Schlagwörter der Bibliothek.
///
/// Die Definition steht getrennt vom Wert: „Erscheinungsland" heißt einmal,
/// wie es heißt, und nicht an jedem Werk neu — und lässt sich umbenennen, ohne
/// tausend Werke anzufassen. Eingetragen wird der Wert dann am Werk selbst.
class _Properties extends StatefulWidget {
  const _Properties();

  @override
  State<_Properties> createState() => _PropertiesState();
}

class _PropertiesState extends State<_Properties> {
  String? _mediaKind;

  Future<void> _edit(
    FundusLibrary library,
    WorkPropertyDefinition? existing,
  ) async {
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) =>
          _PropertyDialog(library: library, existing: existing),
    );
    if (saved == true && mounted) setState(() {});
  }

  Future<void> _editRole(FundusLibrary library, PersonRole? existing) async {
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) => _RoleDialog(library: library, existing: existing),
    );
    if (saved == true && mounted) setState(() {});
  }

  Future<void> _delete(
    FundusLibrary library,
    WorkPropertyDefinition definition,
  ) async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('„${definition.name}" entfernen?'),
        content: const Text(
          'Die Eigenschaft verschwindet samt allem, was an den Werken dazu '
          'eingetragen ist. Das lässt sich nicht zurückholen.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Abbrechen'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Entfernen'),
          ),
        ],
      ),
    );
    if (sure != true) return;
    await library.deletePropertyDefinition(definition.id);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final library = scope.library.library;
    final theme = Theme.of(context);
    final tokens = context.fundus;

    if (library == null) {
      return const SettingsPage(
        title: 'Eigenschaften & Schlagwörter',
        subtitle: 'Dafür muss eine Bibliothek geöffnet sein.',
        children: [],
      );
    }

    final definitions = library.listPropertyDefinitions(mediaKind: _mediaKind);
    // Geschützte sind dabei, weil das hier die Stelle ist, an der man sie
    // kennzeichnet — aber nur, solange das Schloss offen ist.
    final unlocked = scope.protection.isUnlocked;
    final tags = library.listTags(includeProtected: unlocked);

    return SettingsPage(
      title: 'Eigenschaften & Schlagwörter',
      subtitle:
          'Eigene Felder je Medienart, und was davon zum geschützten Bereich '
          'gehört. Die Werte selbst stehen am Werk.',
      children: [
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Eigene Eigenschaften',
                      style: theme.textTheme.titleMedium,
                    ),
                  ),
                  FilledButton.icon(
                    onPressed: () => unawaited(_edit(library, null)),
                    icon: Icon(FundusIcons.add, size: FundusIcons.sizeMd),
                    label: const Text('Hinzufügen'),
                  ),
                ],
              ),
              const SizedBox(height: FundusSpace.x3),
              Wrap(
                spacing: FundusSpace.x2,
                runSpacing: FundusSpace.x2,
                children: [
                  ChoiceChip(
                    selected: _mediaKind == null,
                    onSelected: (_) => setState(() => _mediaKind = null),
                    label: const Text('Alle'),
                  ),
                  for (final type in MediaTypes.all)
                    if (type.configurationKind != null)
                      ChoiceChip(
                        selected: _mediaKind == type.id,
                        onSelected: (_) => setState(() => _mediaKind = type.id),
                        label: Text(type.label),
                      ),
                ],
              ),
              const SizedBox(height: FundusSpace.x4),
              if (definitions.isEmpty)
                Text(
                  _mediaKind == null
                      ? 'Noch keine eigenen Eigenschaften. Was hier steht, '
                            'erscheint an jedem Werk der gewählten Medienart.'
                      : 'Für diese Medienart ist noch nichts angelegt.',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: tokens.textMuted,
                  ),
                )
              else
                for (final definition in definitions)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Row(
                      children: [
                        Flexible(child: Text(definition.name)),
                        if (definition.protected) ...[
                          const SizedBox(width: FundusSpace.x2),
                          Icon(FundusIcons.protected, size: FundusIcons.sizeSm),
                        ],
                      ],
                    ),
                    subtitle: Text(
                      [
                        definition.valueType.label,
                        if (definition.mediaKind.isEmpty)
                          'für alle Medienarten'
                        else
                          MediaTypes.byId(definition.mediaKind)?.label ??
                              definition.mediaKind,
                        if (definition.options.isNotEmpty)
                          '${definition.options.length} Werte zur Auswahl',
                      ].join(' · '),
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: 'Bearbeiten',
                          icon: Icon(
                            FundusIcons.edit,
                            size: FundusIcons.sizeMd,
                          ),
                          onPressed: () =>
                              unawaited(_edit(library, definition)),
                        ),
                        IconButton(
                          tooltip: 'Entfernen',
                          icon: Icon(
                            FundusIcons.delete,
                            size: FundusIcons.sizeMd,
                          ),
                          onPressed: () =>
                              unawaited(_delete(library, definition)),
                        ),
                      ],
                    ),
                  ),
            ],
          ),
        ),
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text('Rollen', style: theme.textTheme.titleMedium),
                  ),
                  FilledButton.icon(
                    onPressed: () => unawaited(_editRole(library, null)),
                    icon: Icon(FundusIcons.add, size: FundusIcons.sizeMd),
                    label: const Text('Hinzufügen'),
                  ),
                ],
              ),
              const SizedBox(height: FundusSpace.x2),
              Text(
                'Wer an einem Werk beteiligt ist, kommt mit der Bezeichnung '
                'des Anbieters — „Actor", „Cast", „Directing · Director". '
                'Welche davon unter welcher Überschrift steht, wird hier '
                'entschieden. Eine Bezeichnung, die zu keiner Rolle passt, '
                'bleibt stehen wie sie kam; sie zeigt, welche Schreibweise '
                'noch fehlt.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: tokens.textMuted,
                ),
              ),
              const SizedBox(height: FundusSpace.x4),
              for (final role in library.listPersonRoles())
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(role.name),
                  subtitle: Text(
                    role.aliases.isEmpty
                        ? 'Nur unter diesem Namen'
                        : role.aliases.join(', '),
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: 'Bearbeiten',
                        icon: Icon(FundusIcons.edit, size: FundusIcons.sizeMd),
                        onPressed: () => unawaited(_editRole(library, role)),
                      ),
                      IconButton(
                        tooltip: 'Entfernen',
                        icon: Icon(
                          FundusIcons.delete,
                          size: FundusIcons.sizeMd,
                        ),
                        onPressed: () async {
                          await library.deletePersonRole(role.id);
                          if (context.mounted) setState(() {});
                        },
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Schlagwörter', style: theme.textTheme.titleMedium),
              const SizedBox(height: FundusSpace.x2),
              Text(
                'Ein Schlagwort kann selbst verraten, was es kennzeichnet. '
                'Ein gekennzeichnetes erscheint bei geschlossenem Schloss '
                'nicht in Filtern, Suche und Vorschlägen. Ein Wort, das nur an '
                'geschützten Werken hängt, gilt ohnehin als geschützt — auch '
                'ohne Haken.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: tokens.textMuted,
                ),
              ),
              const SizedBox(height: FundusSpace.x4),
              if (!unlocked)
                Text(
                  'Solange der Schutzmodus zu ist, stehen hier nur die '
                  'ungeschützten Wörter — sonst wäre diese Seite das Leck.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: tokens.textFaint,
                  ),
                ),
              if (tags.isEmpty)
                Text(
                  'Noch keine Schlagwörter vergeben.',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: tokens.textMuted,
                  ),
                )
              else
                for (final tag in tags)
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(tag),
                    subtitle: library.isTagProtected(tag)
                        ? const Text('Geschützt')
                        : null,
                    value: library.isTagProtected(tag),
                    onChanged: (on) async {
                      await library.setTagProtected(tag, protected: on);
                      if (context.mounted) {
                        await scope.library.refreshAsync();
                      }
                      if (context.mounted) setState(() {});
                    },
                  ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Eine Rolle anlegen oder ändern.
class _RoleDialog extends StatefulWidget {
  const _RoleDialog({required this.library, this.existing});

  final FundusLibrary library;
  final PersonRole? existing;

  @override
  State<_RoleDialog> createState() => _RoleDialogState();
}

class _RoleDialogState extends State<_RoleDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.existing?.name ?? '',
  );
  late final TextEditingController _aliases = TextEditingController(
    text: widget.existing?.aliases.join(', ') ?? '',
  );
  String? _complaint;

  @override
  void dispose() {
    _name.dispose();
    _aliases.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _complaint = 'Eine Rolle braucht einen Namen.');
      return;
    }
    await widget.library.savePersonRole(
      id: widget.existing?.id,
      name: name,
      aliases: [
        for (final alias in _aliases.text.split(','))
          if (alias.trim().isNotEmpty) alias.trim(),
      ],
      position: widget.existing?.position ?? 0,
    );
    if (mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.existing == null ? 'Rolle anlegen' : 'Rolle ändern'),
    content: SizedBox(
      width: 480,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _name,
            autofocus: true,
            decoration: InputDecoration(
              labelText: 'Name',
              helperText: 'Die Überschrift auf der Werkseite.',
              errorText: _complaint,
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: FundusSpace.x4),
          TextField(
            controller: _aliases,
            decoration: const InputDecoration(
              labelText: 'Schreibweisen, mit Komma getrennt',
              helperText:
                  'Wie die Anbieter sie nennen — etwa „actor, actress, cast". '
                  'Groß- und Kleinschreibung ist gleich.',
              border: OutlineInputBorder(),
            ),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(false),
        child: const Text('Abbrechen'),
      ),
      FilledButton(
        onPressed: () => unawaited(_save()),
        child: const Text('Speichern'),
      ),
    ],
  );
}

/// Eine Eigenschaft anlegen oder ändern.
class _PropertyDialog extends StatefulWidget {
  const _PropertyDialog({required this.library, this.existing});

  final FundusLibrary library;
  final WorkPropertyDefinition? existing;

  @override
  State<_PropertyDialog> createState() => _PropertyDialogState();
}

class _PropertyDialogState extends State<_PropertyDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.existing?.name ?? '',
  );
  late final TextEditingController _options = TextEditingController(
    text: widget.existing?.options.join(', ') ?? '',
  );
  late PropertyValueType _type =
      widget.existing?.valueType ?? PropertyValueType.text;
  late String _mediaKind = widget.existing?.mediaKind ?? '';
  late bool _protected = widget.existing?.protected ?? false;
  String? _complaint;

  @override
  void dispose() {
    _name.dispose();
    _options.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _complaint = 'Eine Eigenschaft braucht einen Namen.');
      return;
    }
    await widget.library.savePropertyDefinition(
      id: widget.existing?.id,
      mediaKind: _mediaKind,
      name: name,
      valueType: _type,
      options: [
        for (final option in _options.text.split(','))
          if (option.trim().isNotEmpty) option.trim(),
      ],
      protected: _protected,
      position: widget.existing?.position ?? 0,
    );
    if (mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(
      widget.existing == null ? 'Eigenschaft anlegen' : 'Eigenschaft ändern',
    ),
    content: SizedBox(
      width: 480,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _name,
              autofocus: true,
              decoration: InputDecoration(
                labelText: 'Name',
                errorText: _complaint,
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: FundusSpace.x4),
            DropdownButtonFormField<PropertyValueType>(
              initialValue: _type,
              decoration: const InputDecoration(
                labelText: 'Art des Werts',
                border: OutlineInputBorder(),
              ),
              items: [
                for (final type in PropertyValueType.values)
                  DropdownMenuItem(value: type, child: Text(type.label)),
              ],
              onChanged: (value) =>
                  setState(() => _type = value ?? PropertyValueType.text),
            ),
            const SizedBox(height: FundusSpace.x4),
            DropdownButtonFormField<String>(
              initialValue: _mediaKind,
              decoration: const InputDecoration(
                labelText: 'Gilt für',
                border: OutlineInputBorder(),
              ),
              items: [
                const DropdownMenuItem(
                  value: '',
                  child: Text('Alle Medienarten'),
                ),
                for (final type in MediaTypes.all)
                  if (type.configurationKind != null)
                    DropdownMenuItem(value: type.id, child: Text(type.label)),
              ],
              onChanged: (value) => setState(() => _mediaKind = value ?? ''),
            ),
            const SizedBox(height: FundusSpace.x4),
            TextField(
              controller: _options,
              decoration: const InputDecoration(
                labelText: 'Feste Auswahl, mit Komma getrennt',
                helperText: 'Leer lassen für freie Eingabe.',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: FundusSpace.x2),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Gehört zum geschützten Bereich'),
              subtitle: const Text(
                'Erscheint bei geschlossenem Schloss nicht in Filtern und '
                'Vorschlägen.',
              ),
              value: _protected,
              onChanged: (on) => setState(() => _protected = on),
            ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(false),
        child: const Text('Abbrechen'),
      ),
      FilledButton(
        onPressed: () => unawaited(_save()),
        child: const Text('Speichern'),
      ),
    ],
  );
}

class _Metadata extends StatefulWidget {
  const _Metadata();

  @override
  State<_Metadata> createState() => _MetadataState();
}

class _MetadataState extends State<_Metadata> {
  /// Ein Feld je Zugangsdatum, nicht je Dienst: die beiden
  /// MyAnimeList-Einträge teilen sich eine Client-ID.
  static const _keys = ['tmdb', 'mal', 'hardcover'];

  final Map<String, TextEditingController> _controllers = {};
  final Set<String> _revealed = {};
  String? _saved;

  @override
  void dispose() {
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  TextEditingController _controllerFor(String key, AppSettings settings) =>
      _controllers.putIfAbsent(
        key,
        () => TextEditingController(text: settings.credentialFor(key)),
      );

  /// Der Dienst, dessen Beschriftung und Bezugsquelle für dieses Zugangsdatum
  /// gelten — die Angaben stehen am Provider, damit sie nicht doppelt gepflegt
  /// werden müssen.
  MetadataProviderKind _kindFor(String key) => MetadataProviderKind.values
      .firstWhere((kind) => kind.credentialKey == key);

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final settings = scope.settings;
    final theme = Theme.of(context);
    final tokens = context.fundus;

    return SettingsPage(
      title: 'Metadaten & Quellen',
      subtitle:
          'Zugangsdaten gelten für dieses Gerät. Sie liegen im geschützten '
          'Speicher des Systems und niemals in einer Bibliothek — ein '
          'Bibliotheksordner wird geteilt, ein Schlüssel nicht.',
      children: [
        for (final key in _keys)
          SettingsCard(
            child: Builder(
              builder: (context) {
                final kind = _kindFor(key);
                final controller = _controllerFor(key, settings);
                final stored = settings.credentialFor(key);
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            kind.credentialLabel!,
                            style: theme.textTheme.titleMedium,
                          ),
                        ),
                        if (stored.isNotEmpty)
                          const FundusTag('hinterlegt')
                        else
                          const FundusTag('fehlt'),
                      ],
                    ),
                    const SizedBox(height: FundusSpace.x1),
                    Text(
                      'Kostenlos zu bekommen bei ${kind.credentialSource}.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: tokens.textFaint,
                      ),
                    ),
                    const SizedBox(height: FundusSpace.x3),
                    TextField(
                      controller: controller,
                      obscureText: !_revealed.contains(key),
                      autocorrect: false,
                      enableSuggestions: false,
                      decoration: InputDecoration(
                        labelText: kind.credentialLabel,
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          tooltip: _revealed.contains(key)
                              ? 'Verbergen'
                              : 'Anzeigen',
                          icon: Icon(
                            _revealed.contains(key)
                                ? FundusIcons.protected
                                : FundusIcons.search,
                            size: FundusIcons.sizeMd,
                          ),
                          onPressed: () => setState(() {
                            if (!_revealed.add(key)) _revealed.remove(key);
                          }),
                        ),
                      ),
                    ),
                    const SizedBox(height: FundusSpace.x3),
                    Row(
                      children: [
                        FilledButton(
                          onPressed: () async {
                            await settings.setCredential(
                              key,
                              controller.text.trim(),
                            );
                            if (!context.mounted) return;
                            setState(() => _saved = key);
                          },
                          child: const Text('Speichern'),
                        ),
                        const SizedBox(width: FundusSpace.x3),
                        if (stored.isNotEmpty)
                          TextButton(
                            onPressed: () async {
                              controller.clear();
                              await settings.setCredential(key, '');
                              if (!context.mounted) return;
                              setState(() => _saved = null);
                            },
                            child: const Text('Entfernen'),
                          ),
                        const Spacer(),
                        if (_saved == key)
                          Text(
                            'Gespeichert',
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: tokens.textFaint,
                            ),
                          ),
                      ],
                    ),
                  ],
                );
              },
            ),
          ),
        const _SidecarImportCard(),
        if (Platform.isMacOS || Platform.isWindows || Platform.isLinux)
          const _PlexImportCard(),
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Ohne Zugangsdaten', style: theme.textTheme.titleMedium),
              const SizedBox(height: FundusSpace.x2),
              Text(
                'AniList, MangaDex, Open Library, Audible und Apple Podcasts '
                'brauchen nichts davon. MangaDex führt zu vielen Werken die '
                'AniList- und MyAnimeList-Kennung gleich mit, womit ein '
                'Abgleich auch ohne Schlüssel bei der richtigen Stelle landet.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: tokens.textMuted,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// The podcasts that fetch their new episodes, and a way to ask right now.
class _PodcastSubscriptionsCard extends StatelessWidget {
  const _PodcastSubscriptionsCard();

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final theme = Theme.of(context);
    final tokens = context.fundus;
    final subscriptions =
        scope.library.library?.podcastSubscriptions() ?? const [];
    final report = scope.podcasts.lastReport;
    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Podcast-Abos', style: theme.textTheme.titleMedium),
          const SizedBox(height: FundusSpace.x2),
          Text(
            subscriptions.isEmpty
                ? 'Noch kein Podcast abonniert. Das geht in einem '
                      'Podcast-Werk mit Feed: „Neue Folgen automatisch laden".'
                : 'Alle sechs Stunden sieht Fundus in den Feeds nach und legt '
                      'neue Folgen in den Ordner des Podcasts. Auf dem Telefon '
                      'gelten die Regeln von „Automatisch mitnehmen" (nur WLAN, '
                      'nur beim Laden), und es bleiben immer mindestens '
                      '${formatBytes(freeSpaceReserveBytes)} frei.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: tokens.textMuted,
            ),
          ),
          for (final subscription in subscriptions)
            ListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: Text(subscription.title),
              subtitle: Text(
                subscription.lastError ??
                    (subscription.lastCheckedAt == null
                        ? 'noch nicht geprüft'
                        : 'geprüft ${_Sharing._moment(subscription.lastCheckedAt!)}'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: subscription.lastError == null
                      ? tokens.textFaint
                      : tokens.danger,
                ),
              ),
            ),
          if (subscriptions.isNotEmpty) ...[
            const SizedBox(height: FundusSpace.x2),
            Row(
              children: [
                OutlinedButton(
                  onPressed: scope.podcasts.isChecking
                      ? null
                      : () => scope.podcasts.checkNow(),
                  child: Text(
                    scope.podcasts.isChecking ? 'Prüft …' : 'Jetzt prüfen',
                  ),
                ),
                const SizedBox(width: FundusSpace.x3),
                if (report != null)
                  Expanded(
                    child: Text(
                      report.skippedReason ??
                          '${report.downloaded} neue Folgen'
                              '${report.failed > 0 ? ', ${report.failed} Feeds nicht erreichbar' : ''}.',
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// What other media managers left beside the files is read on every scan.
class _SidecarImportCard extends StatelessWidget {
  const _SidecarImportCard();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Vorhandene Metadaten', style: theme.textTheme.titleMedium),
          const SizedBox(height: FundusSpace.x2),
          Text(
            'Beim Scan liest Fundus, was andere Programme neben den Dateien '
            'abgelegt haben: NFO-Dateien von Kodi, Jellyfin und Emby '
            '(movie.nfo, tvshow.nfo oder wie der Film benannt) und '
            'metadata.opf von Calibre. Eine Calibre-Bibliothek wird dabei '
            'Buch für Buch erfasst. Was du selbst geändert hast, bleibt; '
            'Abweichungen erscheinen zur Prüfung.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: context.fundus.textMuted,
            ),
          ),
        ],
      ),
    );
  }
}

/// Takes over metadata and watched marks from a Plex database.
class _PlexImportCard extends StatefulWidget {
  const _PlexImportCard();

  @override
  State<_PlexImportCard> createState() => _PlexImportCardState();
}

class _PlexImportCardState extends State<_PlexImportCard> {
  bool _watchState = true;
  bool _working = false;
  String? _result;

  static String get _databaseHint => Platform.isMacOS
      ? '~/Library/Application Support/Plex Media Server/Plug-in Support/Databases'
      : Platform.isWindows
      ? '%LOCALAPPDATA%\\Plex Media Server\\Plug-in Support\\Databases'
      : '/var/lib/plexmediaserver/Library/Application Support/Plex Media Server/Plug-in Support/Databases';

  Future<void> _import() async {
    final library = FundusScope.of(context).library;
    final picked = await FilePicker.pickFiles(
      dialogTitle: 'Plex-Datenbank auswählen (com.plexapp.plugins.library.db)',
    );
    final path = picked?.files.single.path;
    if (path == null || !mounted) return;
    setState(() {
      _working = true;
      _result = null;
    });
    try {
      // Copying and reading a large database is no work for the UI thread.
      final items = await Isolate.run(
        () => const PlexLibraryReader().read(File(path)),
      );
      final report = await library.importFromPlex(
        items,
        watchState: _watchState,
      );
      if (!mounted) return;
      setState(() {
        _result = report == null
            ? 'Dafür muss eine beschreibbare Bibliothek geöffnet sein.'
            : report.matchedWorks == 0
            ? 'Plex kennt ${report.items} Einträge, aber keinen davon an '
                  'denselben Dateien wie diese Bibliothek. Fundus vergleicht '
                  'Dateiname und Größe.'
            : '${report.matchedWorks} Werke erkannt, ${report.updatedWorks} '
                  'ergänzt'
                  '${_watchState ? ', ${report.watchedWorks} mit Gesehen-Status' : ''}'
                  '${report.conflicts.isEmpty ? '.' : '. ${report.conflicts.length} Abweichungen von deinen Angaben warten auf Prüfung.'}';
      });
    } on FormatException catch (error) {
      if (mounted) setState(() => _result = error.message);
    } on FileSystemException {
      if (mounted) {
        setState(() => _result = 'Die Datei ließ sich nicht lesen.');
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = context.fundus;
    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Aus Plex übernehmen', style: theme.textTheme.titleMedium),
          const SizedBox(height: FundusSpace.x2),
          Text(
            'Fundus liest eine Kopie der Plex-Datenbank und ändert an Plex '
            'nichts. Werke werden an Dateiname und Größe erkannt, auch wenn '
            'Plex auf einem anderen Rechner läuft. Die Datei heißt '
            'com.plexapp.plugins.library.db und liegt meist unter: '
            '$_databaseHint',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: tokens.textMuted,
            ),
          ),
          const SizedBox(height: FundusSpace.x2),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Gesehen-Status übernehmen'),
            subtitle: const Text(
              'Gesehenes wird markiert; eine Position nur bei Werken, '
              'für die Fundus noch keine kennt.',
            ),
            value: _watchState,
            onChanged: _working
                ? null
                : (value) => setState(() => _watchState = value),
          ),
          const SizedBox(height: FundusSpace.x2),
          Row(
            children: [
              FilledButton.icon(
                onPressed: _working ? null : _import,
                icon: Icon(FundusIcons.folder, size: FundusIcons.sizeSm),
                label: Text(
                  _working ? 'Wird übernommen …' : 'Datenbank wählen …',
                ),
              ),
            ],
          ),
          if (_result case final result?) ...[
            const SizedBox(height: FundusSpace.x2),
            Text(result, style: theme.textTheme.bodyMedium),
          ],
        ],
      ),
    );
  }
}
