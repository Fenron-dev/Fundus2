part of 'settings_screen.dart';

/// This device as the side that answers.
///
/// Two Fundus installations cannot both be only clients, so the same screen
/// carries both halves: below, the connections this device made; here, the
/// door it opens for the other one. It stays shut until it is opened.
class _Sharing extends StatelessWidget {
  const _Sharing({required this.host});

  final ServerHostController host;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = context.fundus;
    final session = host.pairingSession;

    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Dieses Gerät freigeben',
                  style: theme.textTheme.titleMedium,
                ),
              ),
              if (host.isRunning) ...[
                FundusConnectionDot(
                  state: host.hasConnectedDevice
                      ? FundusConnectionState.connected
                      : FundusConnectionState.idle,
                  label: host.hasConnectedDevice ? 'Gerät verbunden' : 'Bereit',
                ),
                const SizedBox(width: FundusSpace.x4),
              ],
              Switch(
                value: host.isRunning,
                onChanged: host.isBusy
                    ? null
                    : (value) => host.setSharing(value),
              ),
            ],
          ),
          const SizedBox(height: FundusSpace.x2),
          Text(
            'Solange die Freigabe an ist, kann ein gekoppeltes Gerät im '
            'selben Netz die ausgewählten Bibliotheken erreichen. Die '
            'Verbindung ist verschlüsselt, und das Zertifikat steht im '
            'Kopplungscode — ein anderes wird nicht angenommen.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: tokens.textMuted,
            ),
          ),
          const SizedBox(height: FundusSpace.x4),
          Row(
            children: [
              Expanded(
                child: Text(
                  'Freigegebene Bibliotheken',
                  style: theme.textTheme.labelLarge,
                ),
              ),
              OutlinedButton.icon(
                onPressed: host.isBusy ? null : () => _addLibrary(context),
                icon: Icon(FundusIcons.folder, size: FundusIcons.sizeSm),
                label: const Text('Hinzufügen'),
              ),
            ],
          ),
          const SizedBox(height: FundusSpace.x2),
          for (final entry in host.libraries)
            _SharedLibraryTile(
              entry: entry,
              activePath: FundusScope.of(context).library.library?.root.path,
              enabled: !host.isBusy,
              onToggle: (value) => host.setLibraryShared(entry.path, value),
              onRemove:
                  entry.path ==
                      FundusScope.of(context).library.library?.root.path
                  ? null
                  : () => host.removeLibrary(entry.path),
            ),
          if (!Platform.isAndroid) ...[
            const SizedBox(height: FundusSpace.x4),
            Text(
              'Vorlesemodell für gekoppelte Geräte',
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: FundusSpace.x2),
            Text(
              'Android lädt dieses CPU-Modell mit Stimmen direkt von diesem Server und kann danach offline vorlesen. '
              'Ein englisches Modell oder ein mehrsprachiges Modell mit Englisch eignet sich für Novels. '
              'Ohne separate Auswahl wird der lokale Vorlese-Modellordner verwendet. Ein Mac-Core-ML-Modell ist für Android nicht geeignet.',
              style: theme.textTheme.bodySmall,
            ),
            if ((host.settings.phononServerModelDirectory ??
                    host.settings.phononModelDirectory)
                case final path?)
              Text(path, style: theme.textTheme.bodySmall),
            OutlinedButton.icon(
              onPressed: () => _chooseServerSpeechModel(context),
              icon: const Icon(Icons.record_voice_over_outlined),
              label: const Text('CPU-Modellordner wählen'),
            ),
          ],
          if (host.failure case final failure?) ...[
            const SizedBox(height: FundusSpace.x3),
            Text(
              failure,
              style: theme.textTheme.bodyMedium?.copyWith(color: tokens.danger),
            ),
          ],
          if (host.isRunning) ...[
            const SizedBox(height: FundusSpace.x4),
            if (host.addresses.isEmpty)
              Text(
                'Dieses Gerät hat keine Netzwerkadresse, unter der es '
                'erreichbar wäre. Ohne WLAN oder Kabel gibt es nichts zu '
                'koppeln.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: tokens.textFaint,
                ),
              )
            else ...[
              Text('Erreichbar unter', style: theme.textTheme.labelLarge),
              const SizedBox(height: FundusSpace.x2),
              Wrap(
                spacing: FundusSpace.x2,
                runSpacing: FundusSpace.x2,
                children: [
                  for (final address in host.addresses)
                    ChoiceChip(
                      selected: address == host.address,
                      onSelected: (_) => host.useAddress(address),
                      label: Text('${address.host}:${address.port}'),
                    ),
                ],
              ),
              const SizedBox(height: FundusSpace.x4),
              if (session == null)
                OutlinedButton.icon(
                  onPressed: host.beginPairing,
                  icon: Icon(FundusIcons.devices, size: FundusIcons.sizeSm),
                  label: const Text('Gerät koppeln'),
                )
              else
                _PairingInvitation(host: host, session: session),
            ],
          ],
          const SizedBox(height: FundusSpace.x4),
          Text(
            'Gekoppelte Geräte & Freigaben',
            style: theme.textTheme.labelLarge,
          ),
          const SizedBox(height: FundusSpace.x1),
          Text(
            'Hier legst du serverseitig fest, welche Bibliotheken und '
            'Schutzinhalte jedes bereits gekoppelte Gerät abrufen darf. '
            '„Von diesem Gerät verwendete Server" weiter unten sind dagegen '
            'Server, die dieses Gerät selbst verwendet.',
            style: theme.textTheme.bodySmall?.copyWith(color: tokens.textFaint),
          ),
          if (host.pairedDevices.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: FundusSpace.x2),
              child: Text(
                'Noch kein Gerät gekoppelt.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: tokens.textMuted,
                ),
              ),
            )
          else ...[
            for (final device in host.pairedDevices)
              _PairedDeviceAccessTile(device: device, host: host),
          ],
          if (host.unpairedForInactivity.isNotEmpty) ...[
            const SizedBox(height: FundusSpace.x2),
            Text(
              'Automatisch entkoppelt, weil lange nicht verbunden: '
              '${host.unpairedForInactivity.map((device) => device.name).join(', ')}.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: tokens.textMuted,
              ),
            ),
          ],
          const SizedBox(height: FundusSpace.x4),
          Text(
            'Unbenutzte Geräte entkoppeln',
            style: theme.textTheme.labelLarge,
          ),
          const SizedBox(height: FundusSpace.x1),
          Text(
            'Ein verkauftes oder verlorenes Telefon behält seinen Zugang '
            'sonst für immer. Nach der gewählten Zeit ohne Verbindung muss '
            'es neu gekoppelt werden.',
            style: theme.textTheme.bodySmall?.copyWith(color: tokens.textFaint),
          ),
          const SizedBox(height: FundusSpace.x2),
          Wrap(
            spacing: FundusSpace.x2,
            runSpacing: FundusSpace.x2,
            children: [
              for (final days in const [0, 30, 90, 180, 365])
                ChoiceChip(
                  selected:
                      FundusScope.of(context).settings.autoUnpairDays == days,
                  onSelected: (_) =>
                      FundusScope.of(context).settings.setAutoUnpairDays(days),
                  label: Text(days == 0 ? 'Nie' : 'nach $days Tagen'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _addLibrary(BuildContext context) async {
    final scope = FundusScope.of(context);
    final path = await FilePicker.getDirectoryPath(
      dialogTitle: 'Bibliothek für den Server auswählen',
    );
    if (path == null || path.trim().isEmpty) return;
    await scope.vaultAccess.remember(path);
    await host.addLibrary(path, name: p.basename(path));
  }

  Future<void> _chooseServerSpeechModel(BuildContext context) async {
    try {
      final path = await FilePicker.getDirectoryPath(
        dialogTitle: 'CPU-Sprachmodell für Android wählen',
      );
      if (path == null || !context.mounted) return;
      await PhononModelStore.validateCpuModelDirectory(path);
      if (!context.mounted) return;
      await FundusScope.of(context).vaultAccess.remember(path);
      await host.settings.setPhononServerModelDirectory(path);
      if (!Platform.isMacOS && host.settings.phononModelDirectory == null) {
        await host.settings.setPhononModelDirectory(path);
      }
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'CPU-Vorlesemodell für gekoppelte Geräte hinterlegt.',
            ),
          ),
        );
      }
    } on Object catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              error is FormatException
                  ? error.message
                  : 'Der Modellordner konnte nicht eingerichtet werden: $error',
            ),
          ),
        );
      }
    }
  }

  static String _date(DateTime value) {
    final local = value.toLocal();
    String two(int number) => number.toString().padLeft(2, '0');
    return '${two(local.day)}.${two(local.month)}.${local.year}';
  }

  static String _moment(DateTime value) {
    final local = value.toLocal();
    String two(int number) => number.toString().padLeft(2, '0');
    return '${two(local.day)}.${two(local.month)}. ${two(local.hour)}:'
        '${two(local.minute)}';
  }
}

/// Per-device visibility is enforced by the server, not just by hiding a
/// shelf in the client. A restricted phone therefore cannot fetch a hidden
/// library by guessing its id, and newly shared libraries remain hidden until
/// explicitly assigned when an allow-list is active.
class _PairedDeviceAccessTile extends StatelessWidget {
  const _PairedDeviceAccessTile({required this.device, required this.host});

  final FundusPairedDevice device;
  final ServerHostController host;

  void _apply(BuildContext context, Future<void> Function() change) {
    final messenger = ScaffoldMessenger.of(context);
    unawaited(() async {
      try {
        await change();
      } on Object {
        if (!messenger.mounted) return;
        messenger.showSnackBar(
          const SnackBar(
            content: Text(
              'Die Geräteänderung gilt vorläufig, konnte aber noch nicht '
              'gespeichert werden. Fundus versucht es erneut.',
            ),
          ),
        );
      }
    }());
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = context.fundus;
    final allIds = {
      for (final library in host.libraries)
        if (library.libraryId != null) library.libraryId!,
    };
    final allowList = device.allowedLibraryIds;
    final allSelected = allowList == null;
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(left: FundusSpace.x8),
      leading: FundusConnectionDot(
        state: host.connectionFor(device),
        showLabel: false,
      ),
      title: Text(device.name),
      subtitle: Text(
        host.connectionFor(device) == FundusConnectionState.connected
            ? 'jetzt verbunden'
            : device.lastSeenAt == null
            ? 'gekoppelt am ${_Sharing._date(device.pairedAt)}'
            : 'zuletzt ${_Sharing._moment(device.lastSeenAt!)}',
        style: theme.textTheme.labelMedium?.copyWith(color: tokens.textFaint),
      ),
      trailing: IconButton(
        onPressed: () => _apply(context, () => host.revoke(device.id)),
        icon: Icon(FundusIcons.close, size: FundusIcons.sizeMd),
        tooltip: 'Zugang entziehen',
      ),
      children: [
        SwitchListTile.adaptive(
          contentPadding: EdgeInsets.zero,
          title: const Text('Fernbedienung erlauben'),
          subtitle: const Text(
            'Das Gerät darf hier Werke starten, anhalten und springen.',
          ),
          value: device.allowRemoteControl,
          onChanged: (value) => _apply(
            context,
            () => host.setRemoteControlAllowed(device.id, value),
          ),
        ),
        SwitchListTile.adaptive(
          contentPadding: EdgeInsets.zero,
          title: const Text('Alle freigegebenen Bibliotheken'),
          subtitle: const Text('Neue Bibliotheken sind automatisch sichtbar.'),
          value: allSelected,
          onChanged: (value) => _apply(
            context,
            () => host.setDeviceLibraries(device.id, value ? null : <String>{}),
          ),
        ),
        SwitchListTile.adaptive(
          contentPadding: EdgeInsets.zero,
          title: const Text('HHH-Inhalte erlauben'),
          subtitle: const Text('Wirkt zusätzlich zur Bibliotheksauswahl.'),
          value: device.allowAdultExplicit,
          onChanged: (value) => _apply(
            context,
            () => host.setDeviceAdultExplicit(device.id, value),
          ),
        ),
        if (!allSelected)
          for (final library in host.libraries)
            if (library.libraryId != null)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(library.name),
                subtitle: Text(
                  library.available
                      ? '${library.workCount ?? 0} Werke'
                      : 'nicht erreichbar',
                ),
                value: allowList.contains(library.libraryId),
                onChanged: (value) {
                  final next = {...allowList};
                  if (value == true) {
                    next.add(library.libraryId!);
                  } else {
                    next.remove(library.libraryId!);
                  }
                  _apply(
                    context,
                    () => host.setDeviceLibraries(device.id, next),
                  );
                },
              ),
        if (allIds.isEmpty)
          Text(
            'Sobald Bibliotheken freigegeben sind, können sie hier einzeln '
            'zugewiesen werden.',
            style: theme.textTheme.bodySmall?.copyWith(color: tokens.textFaint),
          ),
      ],
    );
  }
}

class _SharedLibraryTile extends StatelessWidget {
  const _SharedLibraryTile({
    required this.entry,
    required this.activePath,
    required this.enabled,
    required this.onToggle,
    required this.onRemove,
  });

  final ServerLibraryStatus entry;
  final String? activePath;
  final bool enabled;
  final ValueChanged<bool> onToggle;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final tokens = context.fundus;
    final active = entry.path == activePath;
    final detail =
        entry.error ??
        (entry.available
            ? active
                  ? 'Diese Bibliothek · ${entry.workCount ?? 0} Werke'
                  : entry.path
            : 'Ordner nicht erreichbar');
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: FundusConnectionDot(
        state: entry.available && entry.shared
            ? FundusConnectionState.connected
            : FundusConnectionState.idle,
        showLabel: false,
      ),
      title: Text(entry.name),
      subtitle: Text(
        detail,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.labelMedium?.copyWith(
          color: entry.error == null ? tokens.textFaint : tokens.danger,
        ),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Switch(value: entry.shared, onChanged: enabled ? onToggle : null),
          if (onRemove != null)
            IconButton(
              onPressed: enabled ? onRemove : null,
              icon: Icon(FundusIcons.close, size: FundusIcons.sizeMd),
              tooltip: 'Bibliothek entfernen',
            ),
        ],
      ),
    );
  }
}

/// The code and the PIN, side by side.
///
/// Deliberately two separate things to hand over: the code may be copied,
/// photographed or pasted, the six digits have to be read off this screen.
/// One of them travelling alone is worth nothing.
class _PairingInvitation extends StatelessWidget {
  const _PairingInvitation({required this.host, required this.session});

  final ServerHostController host;
  final FundusPairingSession session;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = context.fundus;
    final code = host.pairingCode;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('PIN', style: theme.textTheme.labelLarge),
        const SizedBox(height: FundusSpace.x1),
        SelectableText(
          session.pin,
          style: theme.textTheme.headlineSmall?.copyWith(
            fontFeatures: const [FontFeature.tabularFigures()],
            letterSpacing: 6,
          ),
        ),
        const SizedBox(height: FundusSpace.x4),
        Text('Kopplungscode', style: theme.textTheme.labelLarge),
        const SizedBox(height: FundusSpace.x2),
        if (code != null)
          // On white, always: a scanner reads contrast, not a colour scheme,
          // and a dark code on a dark ground is a code nothing reads.
          Container(
            padding: const EdgeInsets.all(FundusSpace.x3),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: FundusRadius.mdAll,
            ),
            child: QrImageView(
              data: code,
              size: 260,
              backgroundColor: Colors.white,
              // The code carries a certificate fingerprint, so it is long;
              // the lowest correction level keeps the squares large enough to
              // read from arm's length.
              errorCorrectionLevel: QrErrorCorrectLevel.L,
            ),
          ),
        const SizedBox(height: FundusSpace.x3),
        Row(
          children: [
            FilledButton.tonalIcon(
              onPressed: code == null
                  ? null
                  : () => Clipboard.setData(ClipboardData(text: code)),
              icon: Icon(FundusIcons.note, size: FundusIcons.sizeSm),
              label: const Text('Code kopieren'),
            ),
            const SizedBox(width: FundusSpace.x3),
            TextButton(
              onPressed: host.cancelPairing,
              child: const Text('Abbrechen'),
            ),
          ],
        ),
        const SizedBox(height: FundusSpace.x2),
        // Kept, but out of the way: scanning is the normal path, pasting the
        // one for a device without a camera.
        ExpansionTile(
          title: Text('Code als Text', style: theme.textTheme.labelLarge),
          tilePadding: EdgeInsets.zero,
          childrenPadding: EdgeInsets.zero,
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(FundusSpace.x3),
              decoration: BoxDecoration(
                color: tokens.background,
                borderRadius: FundusRadius.mdAll,
              ),
              child: SelectableText(
                code ?? '',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontFamily: 'monospace',
                  color: tokens.textMuted,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: FundusSpace.x2),
        Text(
          'Gültig bis ${_time(session.expiresAt)}. Danach braucht es einen '
          'neuen Code.',
          style: theme.textTheme.labelMedium?.copyWith(color: tokens.textFaint),
        ),
      ],
    );
  }

  static String _time(DateTime value) {
    final local = value.toLocal();
    String two(int number) => number.toString().padLeft(2, '0');
    return '${two(local.hour)}:${two(local.minute)} Uhr';
  }
}
