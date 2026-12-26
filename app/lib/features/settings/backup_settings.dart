part of 'maintenance_page.dart';

Future<String?> _passwordDialog(
  BuildContext context, {
  bool restore = false,
  bool automatic = false,
}) {
  var password = '', repeat = '';
  var encrypted = !restore;
  return showDialog<String>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, update) {
        final valid =
            restore ||
            !encrypted ||
            password.trim().length >= 12 && password == repeat;
        return AlertDialog(
          title: Text(restore ? 'Sicherung öffnen' : 'Sicherung schützen'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (!restore)
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('ZIP verschlüsseln'),
                    value: encrypted,
                    onChanged: (v) => update(() => encrypted = v),
                  ),
                if (restore)
                  const Text(
                    'Für eine unverschlüsselte Sicherung das Feld leer lassen.',
                  ),
                if (encrypted || restore) ...[
                  if (!restore)
                    Text(
                      'Mindestens zwölf Zeichen. Ohne das Passwort ist keine Wiederherstellung möglich. ${automatic ? 'Fundus speichert es für den Zeitplan im sicheren Gerätespeicher. Bewahre es zusätzlich separat auf.' : 'Bewahre es getrennt von der Sicherung auf.'}',
                    ),
                  TextField(
                    obscureText: true,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: const InputDecoration(
                      labelText: 'Sicherungspasswort',
                    ),
                    onChanged: (v) => update(() => password = v),
                  ),
                  if (!restore)
                    TextField(
                      obscureText: true,
                      autocorrect: false,
                      enableSuggestions: false,
                      decoration: InputDecoration(
                        labelText: 'Passwort wiederholen',
                        errorText: repeat.isNotEmpty && repeat != password
                            ? 'Passwörter stimmen nicht überein'
                            : null,
                      ),
                      onChanged: (v) => update(() => repeat = v),
                    ),
                ] else
                  const Text(
                    'Alle Personen mit Zugriff auf das ZIP können die privaten Daten lesen.',
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Abbrechen'),
            ),
            FilledButton(
              onPressed: valid
                  ? () => Navigator.pop(
                      context,
                      encrypted || restore ? password : '',
                    )
                  : null,
              child: const Text('Weiter'),
            ),
          ],
        );
      },
    ),
  );
}

class _BackupSettings extends StatefulWidget {
  const _BackupSettings({super.key, required this.vault});
  final FundusLibrary vault;
  @override
  State<_BackupSettings> createState() => _BackupSettingsState();
}

class _BackupSettingsState extends State<_BackupSettings> {
  bool busy = false;
  String? message;
  Future<void> _run(Future<void> Function() task) async {
    setState(() {
      busy = true;
      message = null;
    });
    try {
      await task();
    } on Object {
      if (mounted) {
        message =
            'Vorgang fehlgeschlagen. Ziel außerhalb der Bibliothek, Zugriff und freien Speicher prüfen.';
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _probe() async {
    final selected = await FilePicker.pickFiles(
      dialogTitle: 'Sicherung zur Probe öffnen',
    );
    final path = selected?.files.single.path;
    if (path == null || !mounted) return;
    final password = await _passwordDialog(context, restore: true);
    if (password == null) return;
    final result = await FundusLibrary.probeBackup(
      File(path),
      compareWith: widget.vault.root,
      password: password.isEmpty ? null : password,
    );
    message =
        'Probe erfolgreich · ${result.works} Werke · ${result.files} Dateiverweise · '
        '${result.positions} Stände · ${result.notes} Notizen · ${result.bookmarks} Lesezeichen · '
        '${result.sidecars} Begleitdateien. Medien müssen separat gesichert werden. '
        '${result.missingMedia == null ? "Kein Vergleich mit der geöffneten Bibliothek möglich." : "${result.missingMedia} Medien fehlen hier oder haben eine andere Größe. Stichprobe von ${result.compared} Werken · ${result.different} Abweichungen bei Titel oder Anzahl der Einträge."}';
  }

  Future<void> _configure() async {
    final scope = FundusScope.of(context);
    final state = scope.settings.backupState(widget.vault.manifest.libraryId);
    var days = state['days'] as int? ?? 7;
    var keep = state['keep'] as int? ?? 7;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Automatische Sicherung'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<int>(
                initialValue: days,
                decoration: const InputDecoration(labelText: 'Intervall'),
                items: [
                  for (final n in [1, 7, 30])
                    DropdownMenuItem(
                      value: n,
                      child: Text(n == 1 ? 'Täglich' : 'Alle $n Tage'),
                    ),
                ],
                onChanged: (v) => days = v ?? days,
              ),
              DropdownButtonFormField<int>(
                initialValue: keep,
                decoration: const InputDecoration(labelText: 'Aufbewahrung'),
                items: [
                  for (final n in [3, 7, 14, 30])
                    DropdownMenuItem(value: n, child: Text('$n Sicherungen')),
                ],
                onChanged: (v) => keep = v ?? keep,
              ),
              const Text(
                'Fundus sichert bei geöffneter Bibliothek. Erst nach erfolgreicher Prüfung werden ältere automatische Kopien dieses Plans entfernt.',
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Abbrechen'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Weiter'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final folder = await FilePicker.getDirectoryPath(
      dialogTitle: 'Ziel außerhalb der Bibliothek wählen',
    );
    if (folder == null || !mounted) return;
    final password = await _passwordDialog(context, automatic: true);
    if (password == null || !mounted) return;
    await scope.backups.configure(
      widget.vault,
      folder: Directory(folder),
      days: days,
      keep: keep,
      password: password.isEmpty ? null : password,
    );
    await scope.backups.check(force: true);
  }

  Future<void> _share() async {
    final scope = FundusScope.of(context);
    final works = scope.library.works
        .where(
          (w) =>
              w.summary.sourceId == FundusDatabase.localSourceId &&
              !w.summary.isHhh &&
              w.summary.available,
        )
        .toList();
    final selected = <String>{};
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: Text('Weitergabekopie · ${selected.length} ausgewählt'),
          content: SizedBox(
            width: MediaQuery.sizeOf(context).width * 0.65,
            height: MediaQuery.sizeOf(context).height * 0.55,
            child: Column(
              children: [
                const Text(
                  'Nur ausgewählte lokale Medien werden kopiert. Dateinamen, Ordner und eingebettete Metadaten bleiben erhalten. Private Fundus-Daten und geschützte Werke werden ausgelassen.',
                ),
                if (works.isEmpty)
                  const Text('Keine lokalen, freigegebenen Werke verfügbar.'),
                Expanded(
                  child: ListView.builder(
                    itemCount: works.length,
                    itemBuilder: (context, i) {
                      final work = works[i];
                      return CheckboxListTile(
                        value: selected.contains(work.id),
                        title: Text(work.title),
                        onChanged: (v) => update(() {
                          if (v == true) {
                            selected.add(work.id);
                          } else {
                            selected.remove(work.id);
                          }
                        }),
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
              child: const Text('Abbrechen'),
            ),
            FilledButton(
              onPressed: selected.isEmpty
                  ? null
                  : () => Navigator.pop(context, true),
              child: const Text('Ziel wählen'),
            ),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    final folder = await FilePicker.getDirectoryPath(
      dialogTitle: 'Ordner für die neue Bibliothek',
    );
    if (folder == null || !mounted) return;
    final copy = await widget.vault.shareCopy(Directory(folder), selected);
    message = 'Neue Bibliothek in ${copy.path}';
  }

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final plan = scope.settings.backupState(widget.vault.manifest.libraryId);
    final last = DateTime.tryParse('${plan['verified']}')?.toLocal();
    final enabled = plan['enabled'] == true;
    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Sicherungsplan & Weitergabe',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: FundusSpace.x2),
          Text(
            last == null
                ? 'Noch keine geprüfte Sicherung auf diesem Gerät.'
                : 'Zuletzt geprüft am ${last.toString().substring(0, 16)}',
          ),
          if (enabled)
            Text(
              'Alle ${plan['days']} Tage · ${plan['keep']} Kopien · ${plan['encrypted'] == true ? 'verschlüsselt' : 'unverschlüsselt'}\n${plan['directory']}',
            ),
          if (enabled && plan['error'] != null)
            Text(
              '${plan['error']}',
              style: TextStyle(color: context.fundus.danger),
            ),
          if (message != null) Text(message!),
          if (busy) const LinearProgressIndicator(),
          Wrap(
            spacing: FundusSpace.x2,
            children: [
              OutlinedButton(
                onPressed: busy ? null : () => _run(_probe),
                child: const Text('Wiederherstellung testen'),
              ),
              OutlinedButton(
                onPressed: busy ? null : () => _run(_configure),
                child: Text(enabled ? 'Plan ändern' : 'Plan einrichten'),
              ),
              if (enabled) ...[
                TextButton(
                  onPressed: busy
                      ? null
                      : () => _run(() => scope.backups.check(force: true)),
                  child: const Text('Jetzt sichern'),
                ),
                TextButton(
                  onPressed: busy
                      ? null
                      : () => _run(() => scope.backups.disable(widget.vault)),
                  child: const Text('Plan ausschalten'),
                ),
              ],
              OutlinedButton(
                onPressed: busy ? null : () => _run(_share),
                child: const Text('Weitergabekopie erstellen'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
