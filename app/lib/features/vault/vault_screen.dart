import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:fundus_design/fundus_design.dart';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import '../../app/app_navigation.dart';
import '../../app/file_manager.dart';
import '../../app/fundus_scope.dart';
import '../../data/library_controller.dart';
import '../../data/peer_connection.dart';

/// Choosing a vault — the one screen that works without one.
///
/// A vault is a folder and nothing else: everything inside it is relative, so
/// it can live on an external drive and be opened from any device.
class VaultScreen extends StatelessWidget {
  const VaultScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final tokens = context.fundus;
    final theme = Theme.of(context);

    // A phone has no room for the desktop's generous frame, and at a large
    // system font the title stopped fitting between the margins.
    final narrow =
        MediaQuery.sizeOf(context).width < FundusShellMetrics.compactBreakpoint;

    return Center(
      child: SingleChildScrollView(
        padding: EdgeInsets.all(narrow ? FundusSpace.x6 : FundusSpace.x16),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: tokens.accentTint(0.16),
                      borderRadius: FundusRadius.mdAll,
                    ),
                    child: Icon(
                      FundusIcons.vault,
                      size: FundusIcons.sizeLg,
                      color: tokens.accent,
                    ),
                  ),
                  const SizedBox(width: FundusSpace.x4),
                  Flexible(
                    child: Text(
                      'Fundus',
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.displayMedium,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: FundusSpace.x4),
              Text(
                'Eine Bibliothek ist ein Ordner. Alles darin ist relativ, '
                'damit sie auf eine externe Platte passt und auf jedem Gerät '
                'dieselbe bleibt.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: tokens.textMuted,
                ),
              ),
              const SizedBox(height: FundusSpace.x10),
              if (scope.library.status == LibraryStatus.failed)
                _FailureNotice(
                  message: scope.library.error ?? '',
                  path: scope.settings.recentVaults.firstOrNull,
                ),
              // Wrap statt Row: die beiden Beschriftungen sind auf einem
              // schmalen Fenster zusammen breiter als die Spalte.
              Wrap(
                spacing: FundusSpace.x3,
                runSpacing: FundusSpace.x3,
                children: [
                  FilledButton.icon(
                    onPressed: () => _pick(context, createIfMissing: false),
                    icon: Icon(FundusIcons.folder, size: FundusIcons.sizeSm),
                    label: Text(
                      Platform.isAndroid &&
                              !const bool.fromEnvironment(
                                'FUNDUS_DIRECT_STORAGE',
                              )
                          ? 'Ordner importieren'
                          : 'Bibliothek öffnen',
                    ),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => _pick(context, createIfMissing: true),
                    icon: Icon(
                      FundusIcons.newMediaType,
                      size: FundusIcons.sizeSm,
                    ),
                    label: const Text('Neue Bibliothek anlegen'),
                  ),
                ],
              ),
              if (Platform.isAndroid)
                const Text(
                  'Streaming und Offline-Downloads benötigen keine allgemeine Dateifreigabe. Für direkten Zugriff auf eine vorhandene Bibliothek ist die Direktversion erforderlich.',
                ),
              if (scope.settings.peers.isNotEmpty) ...[
                const SizedBox(height: FundusSpace.x10),
                Text('GEKOPPELTE GERÄTE', style: theme.textTheme.labelSmall),
                const SizedBox(height: FundusSpace.x2),
                Text(
                  'Deren Bibliotheken laufen hier zusammen — die Dateien '
                  'bleiben dort. Zum Lesen und Hören muss das Gerät im '
                  'selben Netz erreichbar sein.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: tokens.textFaint,
                  ),
                ),
                const SizedBox(height: FundusSpace.x3),
                for (final peer in scope.settings.peers) _PeerTile(peer: peer),
                if (scope.peerLibraries.failure case final failure?) ...[
                  const SizedBox(height: FundusSpace.x3),
                  Text(
                    failure,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: tokens.danger,
                    ),
                  ),
                ],
              ],
              const SizedBox(height: FundusSpace.x10),
              Text('ZULETZT VERWENDET', style: theme.textTheme.labelSmall),
              const SizedBox(height: FundusSpace.x3),
              if (scope.settings.recentVaults.isEmpty)
                Text(
                  'Noch keine. Der zuletzt geöffnete Ordner steht künftig hier.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: tokens.textFaint,
                  ),
                )
              else
                for (final path in scope.settings.recentVaults)
                  _RecentVaultTile(path: path),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _import(BuildContext context, {required bool empty}) async {
    final scope = FundusScope.of(context);
    final messenger = ScaffoldMessenger.of(context);
    try {
      String? selected;
      if (empty) {
        selected = (await (await getApplicationSupportDirectory()).createTemp(
          'Bibliothek-',
        )).path;
      } else {
        final ok = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Ordner in die App kopieren'),
            content: const Text(
              'Fundus kopiert einmalig den gesamten gewählten Bibliotheksordner in den App-Speicher. Das Original bleibt unverändert. Bitte genügend Speicher einplanen und die Kopie vor einer Deinstallation sichern.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Abbrechen'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Ordner wählen'),
              ),
            ],
          ),
        );
        if (ok != true || !context.mounted) return;
        messenger.showSnackBar(
          const SnackBar(
            content: Text(
              'Fundus kopiert den gewählten Ordner. Bitte die App geöffnet lassen.',
            ),
          ),
        );
        selected = await const MethodChannel(
          'dev.fundus/android_storage_access',
        ).invokeMethod<String>('importTree');
      }
      if (selected == null || !scope.mounted) return;
      await _open(scope, selected, createIfMissing: true, fromDialog: true);
      if (!empty && scope.library.isOpen && !scope.library.isScanning) {
        await scope.library.scan();
      }
    } on Object {
      if (context.mounted) {
        messenger.showSnackBar(
          const SnackBar(
            content: Text(
              'Import fehlgeschlagen. Bitte Leserechte und freien Speicher prüfen.',
            ),
          ),
        );
      }
    }
  }

  Future<void> _pick(
    BuildContext context, {
    required bool createIfMissing,
  }) async {
    final scope = FundusScope.of(context);
    final messenger = ScaffoldMessenger.of(context);

    if (Platform.isAndroid &&
        !const bool.fromEnvironment('FUNDUS_DIRECT_STORAGE')) {
      await _import(context, empty: createIfMissing);
      return;
    }
    // Auf Android muss der Zugriff auf die Dateien erst erteilt werden. Ohne
    // ihn liefert die Auswahl einen Ordner, den niemand lesen kann — und die
    // Bibliothek bliebe ohne Erklärung leer.
    if (scope.storage.isRequired && !await scope.storage.isGranted()) {
      final granted = await scope.storage.request();
      if (!granted) {
        messenger.showSnackBar(
          const SnackBar(
            content: Text(
              'Ohne Dateizugriff lässt sich keine Bibliothek öffnen. '
              'Der Zugriff lässt sich in den Systemeinstellungen erteilen.',
            ),
          ),
        );
        return;
      }
    }

    final String? selected;
    try {
      selected = await FilePicker.getDirectoryPath(
        dialogTitle: createIfMissing
            ? 'Ordner für die neue Bibliothek'
            : 'Bibliotheksordner öffnen',
        initialDirectory: await scope.storage.storageRoot(),
      );
    } on Object catch (error) {
      // Ein Dialog, der nicht aufgeht, darf nicht als Absturz enden — der
      // Weg über einen zuletzt benutzten Ordner bleibt ja offen.
      messenger.showSnackBar(
        SnackBar(
          content: Text('Der Ordnerdialog lässt sich nicht öffnen: $error'),
        ),
      );
      return;
    }
    if (selected == null) return;
    await _open(
      scope,
      selected,
      createIfMissing: createIfMissing,
      fromDialog: true,
    );
  }

  static Future<void> _open(
    FundusScopeState scope,
    String path, {
    required bool createIfMissing,
    bool fromDialog = false,
  }) async {
    // Ein Ordner, den der Nutzer im Dialog gewählt hat, ist offen; einer aus
    // der Liste braucht die Erlaubnis von damals zurück. Ohne sie meldet
    // macOS „Cannot open file" für einen Ordner, der einwandfrei da ist.
    if (!fromDialog) await scope.vaultAccess.unlock(path);
    await scope.library.open(Directory(path), createIfMissing: createIfMissing);
    if (!scope.library.isOpen) return;
    // Erst jetzt, mit offener Bibliothek: die Erlaubnis steht, und genau die
    // wird für den nächsten Start festgehalten.
    if (fromDialog) await scope.vaultAccess.remember(path);
    await scope.settings.rememberVault(path);
    // The vault carries this device's own settings; after a reinstall this is
    // where they come back from.
    await scope.restoreShellProfile();
    // Die gespeicherten Ansichten liegen in der Bibliothek, also kommen sie
    // mit ihr — sie sind die Schnellfilter über jedem Regal.
    await scope.reloadSavedViews();
    // Sharing was a decision about this device, not about this session: if it
    // was on when the app was last closed, it comes back on — but only now,
    // with a library open, because there is nothing to serve without one.
    await scope.host.restore();
    scope.navigation.reset(const DashboardRoute());
    // Opening a vault is the other moment worth checking: whatever happened
    // to the folder since it was last open happened while Fundus was not
    // watching.
    if (scope.settings.scanOnStartup) {
      unawaited(scope.library.checkForChanges());
    }
  }
}

class _RecentVaultTile extends StatelessWidget {
  const _RecentVaultTile({required this.path});

  final String path;

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final tokens = context.fundus;
    // Ein Ordner, für den eine Erlaubnis hinterlegt ist, gilt als erreichbar,
    // auch wenn die Abfrage jetzt gerade nichts sieht: unter der Sandbox
    // antwortet er erst, nachdem die Erlaubnis zurückgeholt wurde, und die
    // wird beim Antippen zurückgeholt.
    final exists =
        Directory(path).existsSync() ||
        scope.settings.vaultBookmarks.containsKey(path);
    final name = path.split(Platform.pathSeparator).last;

    return Padding(
      padding: const EdgeInsets.only(bottom: FundusSpace.x2),
      child: InkWell(
        borderRadius: FundusRadius.mdAll,
        onTap: exists
            ? () => VaultScreen._open(scope, path, createIfMissing: false)
            : null,
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: FundusSpace.x4,
            vertical: FundusSpace.x3,
          ),
          decoration: BoxDecoration(
            borderRadius: FundusRadius.mdAll,
            border: Border.fromBorderSide(BorderSide(color: tokens.divider)),
          ),
          child: Row(
            children: [
              FundusOriginMark(
                exists ? FundusOrigin.local : FundusOrigin.unreachable,
              ),
              const SizedBox(width: FundusSpace.x3),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(name, style: Theme.of(context).textTheme.bodyMedium),
                    Text(
                      exists ? path : '$path — Laufwerk nicht gefunden',
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        color: exists ? tokens.textFaint : tokens.danger,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                onPressed: () => scope.settings.forgetVault(path),
                icon: Icon(FundusIcons.close, size: FundusIcons.sizeSm),
                tooltip: 'Aus der Liste entfernen',
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FailureNotice extends StatelessWidget {
  const _FailureNotice({required this.message, this.path});

  final String message;

  /// The folder the message is about, where there is one to offer.
  final String? path;

  @override
  Widget build(BuildContext context) {
    final tokens = context.fundus;
    return Container(
      margin: const EdgeInsets.only(bottom: FundusSpace.x6),
      padding: const EdgeInsets.all(FundusSpace.x4),
      decoration: BoxDecoration(
        color: tokens.dangerGround,
        borderRadius: FundusRadius.mdAll,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            FundusIcons.warning,
            size: FundusIcons.sizeMd,
            color: tokens.danger,
          ),
          const SizedBox(width: FundusSpace.x3),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  message,
                  style: Theme.of(
                    context,
                  ).textTheme.bodySmall?.copyWith(color: tokens.danger),
                ),
                // The share can be mounted from here rather than by leaving
                // the app: this is exactly the trip to the Finder that makes
                // the folder answer afterwards.
                if (path != null && _canReveal) ...[
                  const SizedBox(height: FundusSpace.x2),
                  TextButton(
                    onPressed: () => _reveal(path!),
                    child: const Text('Im Finder verbinden'),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  static bool get _canReveal => canRevealInFileManager;

  /// Asks the system to open the folder, which is what mounts a share.
  ///
  /// Failure is silent on purpose: this is an offer, and a person who
  /// already has the message does not need a second one saying the offer did
  /// not work either.
  static Future<void> _reveal(String path) async {
    await revealInFileManager(path);
  }
}

/// A paired Fundus, offered as a library to open.
///
/// It opens like any other: from here on the app is looking at a catalogue
/// and does not care that the files are on another machine.
class _PeerTile extends StatelessWidget {
  const _PeerTile({required this.peer});

  final PeerConnection peer;

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final tokens = context.fundus;
    final theme = Theme.of(context);
    final busy = scope.peerLibraries.isBusy;
    final connected = scope.peerLibraries.peerFor(peer.serverId);

    return Padding(
      padding: const EdgeInsets.only(bottom: FundusSpace.x2),
      child: InkWell(
        borderRadius: FundusRadius.mdAll,
        onTap: busy ? null : () => scope.openPeerLibrary(peer),
        child: Padding(
          padding: const EdgeInsets.all(FundusSpace.x3),
          child: Row(
            children: [
              Icon(
                FundusIcons.originStream,
                size: FundusIcons.sizeMd,
                color: tokens.textMuted,
              ),
              const SizedBox(width: FundusSpace.x4),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(peer.name, style: theme.textTheme.bodyMedium),
                    Text(
                      peer.baseUrl,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: tokens.textFaint,
                      ),
                    ),
                  ],
                ),
              ),
              if (connected != null)
                Padding(
                  padding: const EdgeInsets.only(right: FundusSpace.x3),
                  child: FundusConnectionDot(
                    state: connected.connection,
                    showLabel: false,
                  ),
                ),
              if (busy)
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                Icon(
                  FundusIcons.forward,
                  size: FundusIcons.sizeMd,
                  color: tokens.textFaint,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
