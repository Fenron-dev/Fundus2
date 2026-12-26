part of 'settings_screen.dart';

class _ExcludedPathsCard extends StatelessWidget {
  const _ExcludedPathsCard();

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final library = scope.library.library;
    if (library == null) return const SizedBox.shrink();
    final paths = library.configuration.excludedPaths;
    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Vom Scan ausschließen',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              OutlinedButton.icon(
                onPressed: () => _add(context, scope),
                icon: Icon(FundusIcons.add, size: FundusIcons.sizeSm),
                label: const Text('Hinzufügen'),
              ),
            ],
          ),
          const SizedBox(height: FundusSpace.x2),
          Text(
            'Vault-relative Dateien oder Ordner wie Logs werden nicht indexiert. '
            'Sie bleiben unverändert am Speicherort.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          if (paths.isNotEmpty) ...[
            const SizedBox(height: FundusSpace.x3),
            for (final path in paths)
              ListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                leading: Icon(FundusIcons.folder, size: FundusIcons.sizeSm),
                title: Text(path),
                trailing: IconButton(
                  tooltip: 'Ausschluss entfernen',
                  icon: const Icon(Icons.close),
                  onPressed: () async {
                    await library.setExcludedPath(path, excluded: false);
                    await scope.library.scan(full: true);
                  },
                ),
              ),
          ],
        ],
      ),
    );
  }

  static Future<void> _add(BuildContext context, FundusScopeState scope) async {
    final controller = TextEditingController();
    final path = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Vom Scan ausschließen'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Relativer Pfad',
            hintText: 'z. B. Logs oder temp/debug.log',
          ),
          onSubmitted: (value) => Navigator.of(context).pop(value.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Abbrechen'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(controller.text.trim()),
            child: const Text('Ausschließen'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (path == null || path.isEmpty) return;
    final library = scope.library.library;
    if (library == null) return;
    await library.setExcludedPath(path, excluded: true);
    await scope.library.scan(full: true);
  }
}

class _Libraries extends StatelessWidget {
  const _Libraries();

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final tokens = context.fundus;
    final sources = scope.library.sources;

    return SettingsPage(
      title: 'Bibliotheken',
      subtitle:
          'Die geöffnete Bibliothek ist selbst eine Quelle — gekoppelte Server '
          'erscheinen später in derselben Liste. Mit dem Schalter rechts legst '
          'du fest, welche Quellen im Mobile-Katalog sichtbar sind.',
      children: [
        if (scope.library.isOpen)
          LibraryProfiles(key: ObjectKey(scope.library.library)),
        const UnassignedFoldersCard(),
        const _ExcludedPathsCard(),
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Medienordner',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => _addMediaRoot(context, scope),
                    icon: Icon(FundusIcons.add, size: FundusIcons.sizeSm),
                    label: const Text('Hinzufügen'),
                  ),
                ],
              ),
              const SizedBox(height: FundusSpace.x2),
              Text(
                'Eingelesen wird nur, was unter diesen Ordnernamen liegt. '
                'Die Zuordnung steht in der Bibliothek und gilt auf jedem '
                'Gerät. Ordner mit Inhalt können auf diesem Gerät zusätzlich '
                'einen eigenen Punkt in der Seitenleiste erhalten.',
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: tokens.textMuted),
              ),
              const SizedBox(height: FundusSpace.x4),
              for (final entry in _mediaRoots(scope))
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(entry.displayName),
                  subtitle: Text(
                    '${entry.root} · ${entry.typeLabel} · ${entry.count} Werke'
                    '${entry.sensitive ? ' · Schutzmodus' : ''}',
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: tokens.textFaint),
                  ),
                  leading: Switch.adaptive(
                    value: scope.settings.navigationMediaRoots.contains(
                      entry.root,
                    ),
                    onChanged: (visible) => scope.settings
                        .setMediaRootInNavigation(entry.root, visible),
                  ),
                  trailing: IconButton(
                    tooltip: 'Medienordner bearbeiten',
                    icon: const Icon(Icons.edit_outlined),
                    onPressed: () => _editMediaRoot(context, scope, entry),
                  ),
                ),
            ],
          ),
        ),
        for (final source in sources)
          SettingsCard(
            child: Row(
              children: [
                FundusOriginMark(
                  source.status == LibrarySourceStatus.available
                      ? FundusOrigin.local
                      : FundusOrigin.unreachable,
                ),
                const SizedBox(width: FundusSpace.x4),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        source.displayName,
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      Text(
                        source.vaultPath ?? source.baseUrl ?? '',
                        style: Theme.of(context).textTheme.labelMedium
                            ?.copyWith(color: tokens.textFaint),
                      ),
                    ],
                  ),
                ),
                if (source.isVault)
                  FundusTag('Auf diesem Gerät', tone: FundusTagTone.outline)
                else
                  FundusTag('Server', tone: FundusTagTone.outline),
                const SizedBox(width: FundusSpace.x2),
                Tooltip(
                  message: scope.settings.hiddenSourceIds.contains(source.id)
                      ? 'Bibliothek einblenden'
                      : 'Bibliothek ausblenden',
                  child: Switch.adaptive(
                    value: !scope.settings.hiddenSourceIds.contains(source.id),
                    onChanged: (visible) async {
                      await scope.settings.setSourceVisible(source.id, visible);
                      scope.library.applyVisibility();
                    },
                  ),
                ),
              ],
            ),
          ),
        const _ScanCard(),
        SettingsCard(
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'Bibliothek schließen und eine andere öffnen.',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ),
              OutlinedButton(
                onPressed: () {
                  scope.library.close();
                  scope.navigation.reset(const VaultRoute());
                },
                child: const Text('Wechseln'),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Future<void> _addMediaRoot(
    BuildContext context,
    FundusScopeState scope,
  ) async {
    final assignable = MediaTypes.all
        .where((type) => type.configurationKind != null)
        .toList(growable: false);
    final result = await showMediaRootAssignmentDialog(
      context,
      assignable: assignable,
    );
    if (result == null) return;
    await scope.library.assignFolder(
      result.folder,
      result.kind,
      sensitive: result.sensitive,
      displayName: result.displayName,
    );
    await scope.settings.setMediaRootInNavigation(result.folder, true);
  }

  Future<void> _editMediaRoot(
    BuildContext context,
    FundusScopeState scope,
    ({
      String typeLabel,
      String root,
      bool sensitive,
      int count,
      String displayName,
    })
    entry,
  ) async {
    final assignable = MediaTypes.all
        .where((type) => type.configurationKind != null)
        .toList(growable: false);
    final type = assignable.firstWhere(
      (type) => type.label == entry.typeLabel,
      orElse: () => assignable.first,
    );
    final result = await showMediaRootAssignmentDialog(
      context,
      folder: entry.root,
      displayName: entry.displayName,
      selectedKind: type.configurationKind,
      initiallySensitive: entry.sensitive,
      editing: true,
      assignable: assignable,
    );
    if (result == null) return;
    await scope.library.assignFolder(
      result.folder,
      result.kind,
      sensitive: result.sensitive,
      displayName: result.displayName,
    );
  }
}

/// Reading the vault again — as a check, as a whole, or one shelf at a time.
///
/// „Scannen" used to mean one thing, and that thing cost several minutes for
/// a library with a handful of works in it, because every audio file was
/// opened and every row rewritten to learn that one series had arrived. The
/// ordinary case is a check: state every file, and touch only the works whose
/// files moved. Reading everything again stays available for when the index
/// itself is in doubt, and it is named as the exception it is.
class _ScanCard extends StatefulWidget {
  const _ScanCard();

  @override
  State<_ScanCard> createState() => _ScanCardState();
}

class _ScanCardState extends State<_ScanCard> {
  String? _folder;

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final theme = Theme.of(context);
    final tokens = context.fundus;
    final library = scope.library;
    final scanning = library.isScanning;
    final folders = _scanFolders(scope);

    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Neu einlesen', style: theme.textTheme.titleSmall),
                    Text(
                      'Die Prüfung sieht sich alle Dateien an und liest nur '
                      'die Werke neu ein, an denen sich etwas geändert hat. '
                      'Sie ist unterbrechbar und läuft weiter, wenn man die '
                      'Ansicht wechselt.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: tokens.textMuted,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: FundusSpace.x4),
              FilledButton(
                onPressed: scanning
                    ? library.cancelScan
                    : () => library.scan(subtree: _folder),
                child: Text(scanning ? 'Abbrechen' : 'Prüfen'),
              ),
            ],
          ),
          const SizedBox(height: FundusSpace.x3),
          Wrap(
            spacing: FundusSpace.x2,
            runSpacing: FundusSpace.x2,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (folders.isNotEmpty)
                DropdownMenu<String?>(
                  initialSelection: _folder,
                  enabled: !scanning,
                  label: const Text('Ordner'),
                  onSelected: (value) => setState(() => _folder = value),
                  dropdownMenuEntries: [
                    const DropdownMenuEntry(value: null, label: 'Alles'),
                    for (final folder in folders)
                      DropdownMenuEntry(value: folder, label: folder),
                  ],
                ),
              OutlinedButton(
                onPressed: scanning
                    ? null
                    : () => library.scan(full: true, subtree: _folder),
                child: const Text('Alles neu einlesen'),
              ),
            ],
          ),
          const SizedBox(height: FundusSpace.x3),
          Row(
            children: [
              Expanded(
                child: Text(
                  'Fortschrittssynchronisierung und Bibliotheksscan sind getrennt. '
                  'Der Scan prüft nur nach neuen oder entfernten Dateien.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: tokens.textMuted,
                  ),
                ),
              ),
              DropdownMenu<int>(
                initialSelection: scope.settings.libraryScanIntervalMinutes,
                label: const Text('Scan-Zyklus'),
                dropdownMenuEntries: const [
                  DropdownMenuEntry(value: 0, label: 'Nur manuell'),
                  DropdownMenuEntry(value: 15, label: 'Alle 15 Minuten'),
                  DropdownMenuEntry(value: 30, label: 'Alle 30 Minuten'),
                  DropdownMenuEntry(value: 60, label: 'Alle 60 Minuten'),
                  DropdownMenuEntry(value: 180, label: 'Alle 3 Stunden'),
                  DropdownMenuEntry(value: 1440, label: 'Einmal täglich'),
                ],
                onSelected: (value) {
                  if (value != null) {
                    unawaited(
                      scope.settings.setLibraryScanIntervalMinutes(value),
                    );
                  }
                },
              ),
            ],
          ),
          if (_result(library) case final line?) ...[
            const SizedBox(height: FundusSpace.x2),
            Text(
              line,
              style: theme.textTheme.bodySmall?.copyWith(
                color: tokens.textMuted,
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// What the last pass did, in the terms someone asked in.
  static String? _result(LibraryController library) {
    if (library.isScanning) return null;
    final last = library.lastResult;
    if (last == null) return null;
    if (last.changedWorkCount == 0) {
      return '${last.fileCount} Dateien geprüft — nichts hat sich geändert.';
    }
    final works = last.changedWorkCount == 1
        ? 'ein Werk'
        : '${last.changedWorkCount} Werke';
    return '${last.fileCount} Dateien geprüft, $works neu eingelesen.';
  }

  /// The media folders as they are actually named in this vault.
  static List<String> _scanFolders(FundusScopeState scope) {
    final library = scope.library.library;
    if (library == null) return const [];
    final folders = <String>{
      for (final roots in library.configuration.mediaRoots.values) ...roots,
    }.toList()..sort();
    return folders;
  }
}

/// Populated roots and explicitly configured empty roots remain editable.
///
/// Defaults contain several language aliases, so listing every configured
/// name would turn this into a long list of folders that do not exist. A root
/// Default aliases without content stay out of the way; an added root must
/// stay reachable even before files have been copied into it.
List<
  ({
    String typeLabel,
    String root,
    bool sensitive,
    int count,
    String displayName,
  })
>
_mediaRoots(FundusScopeState scope) {
  final library = scope.library.library;
  if (library == null) return const [];
  final entries =
      <
        ({
          String typeLabel,
          String root,
          bool sensitive,
          int count,
          String displayName,
        })
      >[];
  for (final type in MediaTypes.all) {
    final kind = type.configurationKind;
    if (kind == null) continue;
    final sensitive = library.configuration.sensitiveRootsFor(kind).toSet();
    final roots = library.configuration.rootsFor(kind);
    for (final root in roots) {
      if (sensitive.contains(root) && !scope.protection.isUnlocked) continue;
      final count = scope.library.worksPerMediaRoot[root] ?? 0;
      final explicitlyConfigured =
          !(LibraryConfiguration.defaults[kind]?.contains(root) ?? false) ||
          library.configuration.mediaRootLabels.containsKey(root) ||
          scope.settings.navigationMediaRoots.contains(root);
      if (count == 0 && !explicitlyConfigured) continue;
      entries.add((
        typeLabel: type.label,
        root: root,
        displayName: library.configuration.displayNameFor(root),
        sensitive: sensitive.contains(root),
        count: count,
      ));
    }
  }
  entries.sort((left, right) => left.root.compareTo(right.root));
  return entries;
}

class _Diagnostics extends StatelessWidget {
  const _Diagnostics();

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final library = scope.library.library;

    return SettingsPage(
      title: 'Diagnose & Logging',
      subtitle:
          'Ohne absolute Medienpfade — Protokolle verlassen das Gerät '
          'nur, wenn du sie exportierst.',
      children: [
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SettingsFact('Bibliothek', library?.root.path ?? '—'),
              SettingsFact('App-Version', BuildInfo.label),
              SettingsFact(
                'Sicherer Speicher',
                scope.settings.secureStorageAvailable
                    ? 'verfügbar'
                    : 'Nicht verfügbar – Kopplungen, API-Schlüssel und die Schutz-PIN gelten nur für diese Sitzung; die übrigen Einstellungen werden gespeichert. Bitte den Schlüsselspeicher des Betriebssystems prüfen.',
              ),
              SettingsFact(
                'Portable Sicherung',
                library?.lastSidecarError == null
                    ? 'Kein Schreibfehler gemeldet'
                    : 'Schreiben fehlgeschlagen. Bitte Vault-Verbindung prüfen und vor dem Schließen erneut speichern.',
              ),
              SettingsFact(
                'Formatversion',
                '${library?.manifest.formatVersion ?? '—'}',
              ),
              SettingsFact('Schemaversion', '${FundusDatabase.schemaVersion}'),
              SettingsFact('Werke', '${scope.library.works.length}'),
              SettingsFact('Quellen', '${scope.library.sources.length}'),
            ],
          ),
        ),
        const _LogCard(),
      ],
    );
  }
}

/// What the app did, and how long it took.
///
/// „Es ist langsam" is a symptom; „das Öffnen hat 9 s gebraucht, davon 8,6 in
/// player.file" is something to work from. The log keeps the last few hundred
/// entries with a duration on the ones worth timing, and it can be handed
/// over whole — file names only, never a path out of anybody's disk.
class _LogCard extends StatefulWidget {
  const _LogCard();

  @override
  State<_LogCard> createState() => _LogCardState();
}

class _LogCardState extends State<_LogCard> {
  final _log = FundusLog.instance;
  String? _saved;

  @override
  void initState() {
    super.initState();
    _log.addListener(_changed);
  }

  @override
  void dispose() {
    _log.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _copy() async {
    final text = _log.render();
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    final lines = '\n'.allMatches(text).length + 1;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text('Protokoll kopiert — $lines Zeilen.')),
    );
  }

  Future<void> _save() async {
    try {
      final room = await getApplicationSupportDirectory();
      final stamp = DateTime.now()
          .toIso8601String()
          .substring(0, 19)
          .replaceAll(':', '-');
      final target = File(p.join(room.path, 'fundus-$stamp.log'));
      await target.writeAsString(_log.render(), flush: true);
      if (!mounted) return;
      setState(() => _saved = target.path);
    } on Object catch (error) {
      if (!mounted) return;
      setState(() => _saved = 'Nicht gespeichert: $error');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = context.fundus;
    final entries = _log.entries.reversed.toList(growable: false);

    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text('Protokoll', style: theme.textTheme.titleMedium),
              ),
              // Der eine Knopf, um den es hier geht. Er stand zwischen zwei
              // anderen unter einem Absatz Text und war damit da, aber nicht
              // zu finden — und Zeilen von Hand aus einer Liste zu markieren
              // ist keine Art, ein Protokoll weiterzugeben.
              IconButton(
                onPressed: entries.isEmpty ? null : () => unawaited(_copy()),
                icon: Icon(FundusIcons.copy, size: FundusIcons.sizeMd),
                tooltip: 'Protokoll kopieren',
              ),
              Switch(
                value: _log.isEnabled,
                onChanged: (value) => _log.setEnabled(value),
              ),
            ],
          ),
          const SizedBox(height: FundusSpace.x2),
          Text(
            'Die letzten ${FundusLog.capacity} Schritte mit ihrer Dauer. '
            'Enthält Dateinamen, aber keine vollständigen Pfade, und bleibt '
            'auf diesem Gerät, bis du es weitergibst.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: tokens.textMuted,
            ),
          ),
          const SizedBox(height: FundusSpace.x3),
          Wrap(
            spacing: FundusSpace.x2,
            runSpacing: FundusSpace.x2,
            children: [
              FilledButton.icon(
                onPressed: entries.isEmpty ? null : () => unawaited(_copy()),
                icon: Icon(FundusIcons.copy, size: FundusIcons.sizeSm),
                label: const Text('Protokoll kopieren'),
              ),
              OutlinedButton(
                onPressed: entries.isEmpty ? null : () => unawaited(_save()),
                child: const Text('Als Datei sichern'),
              ),
              OutlinedButton(
                onPressed: entries.isEmpty && _log.file == null
                    ? null
                    : _log.clear,
                child: const Text('Auch Protokolldatei leeren'),
              ),
            ],
          ),
          if (_saved case final saved?) ...[
            const SizedBox(height: FundusSpace.x2),
            SelectableText(
              saved,
              style: theme.textTheme.bodySmall?.copyWith(
                color: tokens.textMuted,
              ),
            ),
          ],
          const SizedBox(height: FundusSpace.x3),
          if (entries.isEmpty)
            Text(
              'Noch nichts aufgezeichnet.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: tokens.textFaint,
              ),
            )
          else
            Container(
              constraints: const BoxConstraints(maxHeight: 320),
              decoration: BoxDecoration(
                color: tokens.surfaceRaised,
                borderRadius: FundusRadius.mdAll,
              ),
              padding: const EdgeInsets.all(FundusSpace.x3),
              child: ListView.builder(
                itemCount: entries.length,
                itemBuilder: (context, index) {
                  final entry = entries[index];
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: SelectableText(
                      entry.line,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontFamily: 'monospace',
                        color: switch (entry.level) {
                          LogLevel.error => theme.colorScheme.error,
                          LogLevel.warn => tokens.text,
                          LogLevel.info => tokens.textMuted,
                          LogLevel.debug => tokens.textFaint,
                        },
                      ),
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}
