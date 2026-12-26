import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart' hide RepeatMode;
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:fundus_client/fundus_client.dart';
import 'package:fundus_server/fundus_server.dart';
import 'package:fundus_core/fundus_core.dart';
import 'package:fundus_design/fundus_design.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../app/app_navigation.dart';
import '../../app/app_settings.dart';
import '../../app/build_info.dart';
import '../../app/fundus_log.dart';
import '../../app/fundus_scope.dart';
import '../../app/offline_conditions.dart';
import '../../app/pairing_scanner.dart';
import '../../data/library_controller.dart';
import '../../data/discovery.dart';
import '../../data/media_type.dart';
import '../../data/peer_connection.dart';
import '../../media/comic_layout.dart';
import '../../metadata/metadata_providers.dart';
import '../../data/protection.dart';
import '../../data/work_filter.dart';
import '../../data/server_host.dart';
import '../library/unassigned_folders_card.dart';
import '../../media/playback_preference.dart';
import '../../media/phonon_model_store.dart';
import '../reader/speech_model_status.dart';
import '../../media/track_preference.dart';
import 'settings_catalog.dart';
import 'maintenance_page.dart';
import 'settings_shell.dart';
import 'operations_cards.dart';
import 'speech_settings_page.dart';
import 'statistics_page.dart';
import 'tracking_page.dart';
import '../library/metadata_import_conflict_dialog.dart';
import 'library_profiles.dart';
import '../dashboard/discovery_page.dart';

part 'library_settings.dart';
part 'playback_settings.dart';
part 'metadata_settings.dart';
part 'reader_privacy_settings.dart';
part 'sync_settings.dart';
part 'sharing_settings.dart';

/// Settings, with the scope of each one visible.
///
/// The categories and their order come from the design; areas that only
/// arrive with a later slice say so plainly instead of showing controls that
/// do nothing.
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key, required this.category});

  /// Null shows the overview rather than an area chosen for the person.
  final String? category;

  @override
  Widget build(BuildContext context) {
    return switch (category) {
      null => const _Index(),
      'darstellung' => const _Appearance(),
      'wiedergabe' => const _Playback(),
      'reader' => const _Reader(),
      'tts' => const SpeechSettingsPage(),
      'suche' => const _Search(),
      'wartung' => const MaintenancePage(),
      'entdecken' => const DiscoveryPage(),
      'bibliotheken' => const _Libraries(),
      'metadaten' => const _Metadata(),
      'benachrichtigungen' => const _Notifications(),
      'eigenschaften' => const _Properties(),
      'synchronisation' => const _Sync(),
      'schutz' => const _Protection(),
      'diagnose' => const _Diagnostics(),
      'statistik' => const StatisticsPage(),
      'tracking' => const TrackingPage(),
      _ => _Unknown(category: category!),
    };
  }
}

/// The colour the interface is drawn in.
///
/// One value, not a palette: the ramp keeps its lightness curve and moves to
/// the chosen hue, so a different colour cannot quietly make text unreadable.
class _ColourCard extends StatelessWidget {
  const _ColourCard();

  static const _choices = <(String, Color?)>[
    ('Wie geliefert', null),
    ('Blau', Color(0xff4f7ddb)),
    ('Türkis', Color(0xff2fa4a0)),
    ('Grün', Color(0xff4c9a5b)),
    ('Bernstein', Color(0xffc08a3e)),
    ('Rot', Color(0xffc0574f)),
    ('Magenta', Color(0xffb4519c)),
    ('Grau', Color(0xff7c8091)),
  ];

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final theme = Theme.of(context);
    final tokens = context.fundus;
    final chosen = scope.settings.accentColor;

    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Farbe', style: theme.textTheme.titleSmall),
          const SizedBox(height: FundusSpace.x2),
          Text(
            'Gilt für Knöpfe, Fortschritt und alles, was hervorgehoben ist. '
            'Hell und Dunkel bleiben, wie sie sind.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: tokens.textMuted,
            ),
          ),
          const SizedBox(height: FundusSpace.x3),
          Wrap(
            spacing: FundusSpace.x2,
            runSpacing: FundusSpace.x2,
            children: [
              for (final (label, colour) in _choices)
                ChoiceChip(
                  selected: chosen?.toARGB32() == colour?.toARGB32(),
                  onSelected: (_) =>
                      unawaited(scope.settings.setAccentColor(colour)),
                  avatar: colour == null
                      ? null
                      : CircleAvatar(backgroundColor: colour, radius: 8),
                  label: Text(label),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// How large the type is.
///
/// On top of what the system already asks for, never instead of it: somebody
/// who set their phone to large type meant it, and this shifts from there.
class _TextSizeCard extends StatelessWidget {
  const _TextSizeCard();

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final theme = Theme.of(context);
    final tokens = context.fundus;
    final scale = scope.settings.textScale;

    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text('Schriftgröße', style: theme.textTheme.titleSmall),
              ),
              Text(
                '${(scale * 100).round()} %',
                style: theme.textTheme.labelMedium?.copyWith(
                  color: tokens.textMuted,
                ),
              ),
            ],
          ),
          const SizedBox(height: FundusSpace.x2),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text('Fortschritt beim Start synchronisieren'),
            subtitle: const Text(
              'Nur Stände und Bewertungen abgleichen – kein Bibliotheksscan.',
            ),
            value: scope.settings.syncProgressOnStartup,
            onChanged: (value) =>
                unawaited(scope.settings.setSyncProgressOnStartup(value)),
          ),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text('Bibliothek beim Öffnen prüfen'),
            subtitle: const Text(
              'Ein einmaliger Dateiscan beim Öffnen des Vaults; der Zyklus bleibt separat.',
            ),
            value: scope.settings.scanOnStartup,
            onChanged: (value) =>
                unawaited(scope.settings.setScanOnStartup(value)),
          ),
          const SizedBox(height: FundusSpace.x2),
          Slider(
            value: scale,
            min: 0.8,
            max: 1.6,
            divisions: 8,
            label: '${(scale * 100).round()} %',
            onChanged: (value) => unawaited(scope.settings.setTextScale(value)),
          ),
          Text(
            'Ein Beispielsatz in dieser Größe.',
            style: theme.textTheme.bodyMedium,
          ),
        ],
      ),
    );
  }
}

/// The order the shelves stand in.
///
/// It used to be the order they were written down in, with a rule drawn
/// between two of them for no reason anybody could name. Which shelf somebody
/// reaches for first is their business.
class _ShelfOrderCard extends StatelessWidget {
  const _ShelfOrderCard();

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final theme = Theme.of(context);
    final tokens = context.fundus;
    final types = MediaTypes.ordered(scope.settings.mediaTypeOrder);

    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Reihenfolge der Regale', style: theme.textTheme.titleSmall),
          const SizedBox(height: FundusSpace.x2),
          Text(
            'Gilt für die Seitenleiste, den Start und die Suche. Ziehen zum '
            'Umsortieren.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: tokens.textMuted,
            ),
          ),
          const SizedBox(height: FundusSpace.x3),
          ReorderableListView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            buildDefaultDragHandles: false,
            itemCount: types.length,
            onReorder: (from, to) {
              final moved = [...types];
              final type = moved.removeAt(from);
              moved.insert(to > from ? to - 1 : to, type);
              unawaited(
                scope.settings.setMediaTypeOrder([
                  for (final entry in moved) entry.id,
                ]),
              );
            },
            itemBuilder: (context, index) {
              final type = types[index];
              return ListTile(
                key: ValueKey(type.id),
                dense: true,
                leading: Icon(type.icon, size: FundusIcons.sizeMd),
                title: Text(type.label),
                trailing: ReorderableDragStartListener(
                  index: index,
                  child: Icon(
                    FundusIcons.sort,
                    size: FundusIcons.sizeMd,
                    color: tokens.textFaint,
                  ),
                ),
              );
            },
          ),
          if (scope.settings.mediaTypeOrder.isNotEmpty) ...[
            const SizedBox(height: FundusSpace.x2),
            TextButton(
              onPressed: () =>
                  unawaited(scope.settings.setMediaTypeOrder(const [])),
              child: const Text('Zurück zur Standardreihenfolge'),
            ),
          ],
        ],
      ),
    );
  }
}

/// Every area, one tap away.
///
/// The navigation column carries this list on a desktop. A phone has no
/// column, so without this the settings were whichever area happened to be
/// the default — and nothing else was reachable at all.
class _Index extends StatelessWidget {
  const _Index();

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final theme = Theme.of(context);
    final tokens = context.fundus;

    return SettingsPage(
      title: 'Einstellungen',
      subtitle:
          'Was hier steht, gilt für dieses Gerät. Was zur Bibliothek gehört, '
          'steht unter „Bibliotheken".',
      children: [
        for (final area in SettingsAreas.all)
          SettingsCard(
            child: InkWell(
              borderRadius: FundusRadius.mdAll,
              onTap: () =>
                  scope.navigation.go(SettingsRoute(category: area.key)),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: FundusSpace.x2),
                child: Row(
                  children: [
                    Icon(
                      area.icon,
                      size: FundusIcons.sizeLg,
                      color: tokens.textMuted,
                    ),
                    const SizedBox(width: FundusSpace.x4),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(area.label, style: theme.textTheme.titleSmall),
                          const SizedBox(height: FundusSpace.x1),
                          Text(
                            area.description,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: tokens.textMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Icon(
                      FundusIcons.forward,
                      size: FundusIcons.sizeMd,
                      color: tokens.textFaint,
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _Notifications extends StatelessWidget {
  const _Notifications();

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final conflicts = scope.library.metadataConflicts
        .where((conflict) => scope.library.workById(conflict.workId) != null)
        .toList();
    final theme = Theme.of(context);
    final tokens = context.fundus;
    return SettingsPage(
      title: 'Benachrichtigungen',
      subtitle:
          'Metadatenänderungen werden gesammelt, damit ein großer Fero- oder '
          'Audiobookshelf-Abgleich nicht hunderte Dialoge öffnet.',
      children: [
        SettingsCard(
          child: SwitchListTile(
            title: const Text('Metadatenänderungen automatisch anbieten'),
            subtitle: const Text(
              'Ausgeschaltet: nur hier im Posteingang prüfen. „Später“ zeigt dieselbe Änderung in dieser Sitzung nicht erneut.',
            ),
            value: scope.settings.automaticMetadataReview,
            onChanged: (value) =>
                unawaited(scope.settings.setAutomaticMetadataReview(value)),
          ),
        ),
        SettingsCard(
          child: Row(
            children: [
              Expanded(
                child: Text(
                  conflicts.isEmpty
                      ? 'Keine offenen Änderungen'
                      : '${conflicts.length} offene Änderungen',
                  style: theme.textTheme.titleMedium,
                ),
              ),
              if (conflicts.isNotEmpty)
                FilledButton.icon(
                  onPressed: () async {
                    final selected =
                        await showMetadataImportConflictInboxDialog(
                          context,
                          List<MetadataImportConflict>.of(conflicts),
                        );
                    if (selected == null) return;
                    final snapshot = List<MetadataImportConflict>.of(conflicts);
                    await MetadataEditBatch.run(
                      source: 'import:batch',
                      action: () async {
                        for (final entry in selected.entries) {
                          if (entry.key >= snapshot.length) continue;
                          await scope.library.resolveMetadataConflict(
                            snapshot[entry.key],
                            entry.value,
                          );
                        }
                      },
                    );
                    if (selected.isEmpty) {
                      for (final conflict in snapshot) {
                        await scope.library.dismissMetadataConflict(conflict);
                      }
                    }
                  },
                  icon: const Icon(Icons.tune),
                  label: const Text('Öffnen'),
                ),
            ],
          ),
        ),
        if (conflicts.isNotEmpty)
          SettingsCard(
            child: Text(
              'Offene Änderungen bleiben erhalten, bis du sie übernimmst '
              'oder als bisherige Werte bestätigst. Die Quelldateien werden '
              'dabei nicht verändert.',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: tokens.textMuted,
              ),
            ),
          ),
      ],
    );
  }
}

class _Appearance extends StatelessWidget {
  const _Appearance();

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final tokens = context.fundus;

    return SettingsPage(
      title: 'Darstellung',
      subtitle:
          'Gilt für dieses Gerät. Die Werte reisen mit der Bibliothek, '
          'damit eine Neuinstallation sie nicht kostet.',
      children: [
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Thema', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: FundusSpace.x3),
              SegmentedButton<ThemeMode>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: ThemeMode.dark, label: Text('Dunkel')),
                  ButtonSegment(value: ThemeMode.light, label: Text('Hell')),
                  ButtonSegment(value: ThemeMode.system, label: Text('System')),
                ],
                selected: {scope.settings.themeMode},
                onSelectionChanged: (value) => scope.setThemeMode(value.first),
              ),
            ],
          ),
        ),
        const _ColourCard(),
        const _TextSizeCard(),
        const _ShelfOrderCard(),
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Dichte', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: FundusSpace.x2),
              Text(
                'Kompakt zeigt mehr Werke gleichzeitig und verkleinert Zeilen '
                'und Kacheln.',
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: tokens.textMuted),
              ),
              const SizedBox(height: FundusSpace.x3),
              SegmentedButton<FundusDensity>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(
                    value: FundusDensity.comfortable,
                    label: Text('Komfortabel'),
                  ),
                  ButtonSegment(
                    value: FundusDensity.compact,
                    label: Text('Kompakt'),
                  ),
                ],
                selected: {scope.settings.density},
                onSelectionChanged: (value) => scope.setDensity(value.first),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
