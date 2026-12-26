import 'package:flutter/material.dart';
import 'package:fundus_design/fundus_design.dart' show FundusSpace;
import 'package:fundus_core/fundus_core.dart';
import '../../app/app_navigation.dart';
import '../../app/fundus_scope.dart';
import '../library/metadata_import_conflict_dialog.dart';
import 'settings_shell.dart';
import '../work/edition_compare.dart';

class LibraryCheck extends StatefulWidget {
  const LibraryCheck({super.key});
  @override
  State<LibraryCheck> createState() => _LibraryCheckState();
}

class _LibraryCheckState extends State<LibraryCheck> {
  bool _deep = false, _busy = false, _failed = false;
  int _limit = 15;
  List<LibraryFinding>? _results;
  Future<void> _run(FundusScopeState scope) async {
    final vault = scope.library.library!;
    setState(() {
      _busy = true;
      _failed = false;
      _results = null;
      _limit = 15;
    });
    try {
      final ids = {
        for (final w in scope.library.works)
          if (!scope.protection.hides(w)) w.id,
      };
      final found = await vault.checkLibrary(ids, compareFiles: _deep);
      if (mounted && identical(vault, scope.library.library)) _results = found;
    } on Object {
      _failed = true;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    bool visible(String? id) =>
        id == null || scope.library.workById(id) != null;
    final findings = _results
        ?.where((f) => visible(f.workId) && visible(f.otherId))
        .toList();
    final conflicts = scope.library.metadataConflicts.where(
      (c) => visible(c.workId),
    );
    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Bibliotheksprüfung',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const Text(
            'Prüft sichtbare Werke auf Lücken, fehlende Dateien, unlesbare Archive und Metadatenprobleme. Die Vorschau verändert keine Daten.',
          ),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            value: _deep,
            onChanged: _busy
                ? null
                : (v) => setState(() {
                    _deep = v ?? false;
                    _results = null;
                  }),
            title: const Text(
              'Gleich große Dateien vollständig vergleichen und Archivprüfsummen prüfen',
            ),
            subtitle: const Text(
              'Kann bei Netzwerkordnern lange dauern. Kein vollständiger Audio- oder Videodekodiertest.',
            ),
          ),
          Wrap(
            spacing: FundusSpace.x3,
            children: [
              FilledButton.tonal(
                onPressed: _busy || scope.library.isScanning
                    ? null
                    : () => _run(scope),
                child: const Text('Bestand prüfen'),
              ),
              TextButton(
                onPressed: _busy || scope.library.isScanning
                    ? null
                    : () async {
                        await scope.library.scan();
                        if (mounted) await _run(scope);
                      },
                child: const Text('Neu einlesen und prüfen'),
              ),
            ],
          ),
          if (_busy) const LinearProgressIndicator(),
          if (_failed)
            const Text(
              'Prüfung unterbrochen. Bitte den Zugriff auf die Bibliothek prüfen.',
            ),
          for (final conflict in conflicts)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('Metadaten · ${conflict.workTitle}'),
              subtitle: const Text('Abweichende Angaben vergleichen'),
              onTap: () async {
                final fields = await showMetadataImportConflictDialog(
                  context,
                  conflict,
                );
                if (mounted && fields != null && visible(conflict.workId)) {
                  await scope.library.resolveMetadataConflict(conflict, fields);
                }
              },
            ),
          if (findings != null) ...[
            Text('${findings.length} Hinweise'),
            for (final finding in findings.take(_limit))
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  '${finding.category} · ${scope.library.workById(finding.workId)!.title}',
                ),
                subtitle: Text(finding.message),
                onTap: () => scope.navigation.go(WorkRoute(finding.workId)),
                trailing: finding.otherId == null
                    ? const Icon(Icons.chevron_right)
                    : IconButton(
                        icon: const Icon(Icons.compare_arrows),
                        tooltip: 'Fassungen vergleichen',
                        onPressed: () => compareEditions(
                          context,
                          scope,
                          finding.workId,
                          finding.otherId!,
                        ),
                      ),
              ),
            if (findings.length > _limit)
              TextButton(
                onPressed: () => setState(() => _limit += 25),
                child: const Text('Weitere Hinweise'),
              ),
          ],
        ],
      ),
    );
  }
}
