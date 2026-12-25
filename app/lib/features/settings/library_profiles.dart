import 'package:flutter/material.dart';
import 'package:fundus_design/fundus_design.dart' show FundusSpace;
import '../../app/fundus_scope.dart';
import 'settings_shell.dart';

class LibraryProfiles extends StatefulWidget {
  const LibraryProfiles({super.key});
  @override
  State<LibraryProfiles> createState() => _LibraryProfilesState();
}

class _LibraryProfilesState extends State<LibraryProfiles> {
  Future<Map<String, String>>? _names;
  bool _busy = false;
  String? _error;
  Future<void> _select(
    FundusScopeState scope, {
    String? id,
    String? rename,
  }) async {
    final vault = scope.library.library!;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (id == null || rename != null) {
        var name = rename ?? '';
        final result = await showDialog<String>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(rename == null ? 'Neues Profil' : 'Profil umbenennen'),
            content: TextFormField(
              initialValue: name,
              autofocus: true,
              maxLength: 48,
              decoration: const InputDecoration(labelText: 'Name'),
              onChanged: (v) => name = v,
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Abbrechen'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, name),
                child: const Text('Speichern'),
              ),
            ],
          ),
        );
        if (result == null || !mounted || vault != scope.library.library) {
          return;
        }
        id = await vault.saveProfile(result, id: id);
        _names = vault.profiles();
      }
      if (mounted && identical(vault, scope.library.library)) {
        await scope.switchProfile(id);
      }
    } on Object catch (error) {
      _error = error is FormatException
          ? error.message
          : 'Das Profil konnte nicht geöffnet werden. Bitte laufende Vorgänge abschließen und erneut versuchen.';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final vault = scope.library.library!;
    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Profile', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: FundusSpace.x3),
          const Text(
            'Jedes Profil hat eigene Stände, Favoriten, Notizen und Bewertungen. Alle nutzen denselben Katalog. Beim Wechsel endet die Wiedergabe. Nach erneutem Öffnen gilt das Standardprofil. Nur dieses Profil wird synchronisiert und freigegeben.',
          ),
          FutureBuilder<Map<String, String>>(
            future: _names ??= vault.profiles(),
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return const Text(
                  'Die Profilliste konnte nicht gelesen werden.',
                );
              }
              if (!snapshot.hasData) {
                return const Text('Profile werden geladen …');
              }
              return Wrap(
                spacing: FundusSpace.x3,
                children: [
                  for (final entry in snapshot.requireData.entries)
                    ChoiceChip(
                      label: Text(entry.value),
                      selected: entry.key == vault.profileId,
                      onSelected: _busy
                          ? null
                          : (chosen) {
                              if (chosen) _select(scope, id: entry.key);
                            },
                    ),
                  if (!vault.isReadOnly) ...[
                    TextButton.icon(
                      onPressed: _busy ? null : () => _select(scope),
                      icon: const Icon(Icons.person_add_outlined),
                      label: const Text('Neues Profil'),
                    ),
                    TextButton(
                      onPressed: _busy
                          ? null
                          : () => _select(
                              scope,
                              id: vault.profileId,
                              rename: scope.library.profileName,
                            ),
                      child: const Text('Umbenennen'),
                    ),
                  ],
                ],
              );
            },
          ),
          if (_error != null)
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
        ],
      ),
    );
  }
}
