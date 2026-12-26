part of 'settings_screen.dart';

/// This device, the devices it is connected to, and the door between them.
///
/// One page rather than two: a device that is only named and a device that is
/// connected are the same device, and splitting them meant one screen showed
/// half the story while the other announced the rest as planned.
class _Sync extends StatefulWidget {
  const _Sync();

  @override
  State<_Sync> createState() => _SyncState();
}

class _SyncState extends State<_Sync> {
  String? _journalServer;
  final _codeController = TextEditingController();
  final _pinController = TextEditingController();
  final _nameController = TextEditingController();
  final _pinFocus = FocusNode();
  Future<List<DeviceProfile>>? _profiles;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = FundusScope.of(context);
    if (_nameController.text.isEmpty) {
      _nameController.text = scope.settings.deviceName;
    }
    // Created once: a future built inside build() restarts on every rebuild.
    _profiles ??= scope.library.library?.listDeviceProfiles();
  }

  @override
  void dispose() {
    _codeController.dispose();
    _pinController.dispose();
    _nameController.dispose();
    _pinFocus.dispose();
    super.dispose();
  }

  /// Reads the code off the other screen and puts the cursor in the PIN field.
  ///
  /// The PIN stays out of the code on purpose — a code that carries it would
  /// make a photograph of the screen enough — so the scan ends one step short,
  /// and the least it can do is say which step.
  Future<void> _scan(PairingScanner scanner) async {
    final code = await scanner.scan(context);
    if (code == null || !mounted) return;
    _codeController.text = code;
    _pinFocus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final sync = scope.sync;
    final journalPeer =
        sync.peers.where((p) => p.serverId == _journalServer).firstOrNull ??
        sync.peers.firstOrNull;
    final tokens = context.fundus;
    final theme = Theme.of(context);
    final handset = FundusStageSize.of(context) == FundusStageSize.handset;

    return SettingsPage(
      title: 'Geräte & Abgleich',
      subtitle:
          'Alle verbundenen Bibliotheken abgleichen. Übertragen werden Stände, '
          'Notizen, Lesezeichen, Markierungen und Bewertungen. Mediendateien bleiben am Speicherort.',
      children: [
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Dieses Gerät', style: theme.textTheme.titleMedium),
              const SizedBox(height: FundusSpace.x3),
              // Saved as it is typed. It used to save on Enter only, and a
              // phone keyboard has a Done key most people never press — so
              // the name someone set before pairing was thrown away, and the
              // device turned up on the other side as „Android-Gerät".
              TextField(
                controller: _nameController,
                textInputAction: TextInputAction.done,
                onChanged: scope.settings.setDeviceName,
                decoration: const InputDecoration(labelText: 'Gerätename'),
              ),
              const SizedBox(height: FundusSpace.x2),
              Text(
                'Kennung ${scope.settings.deviceKey} · unter diesem Namen '
                'erscheint das Gerät auf der anderen Seite.',
                style: theme.textTheme.labelMedium?.copyWith(
                  color: tokens.textFaint,
                ),
              ),
            ],
          ),
        ),
        _Sharing(host: scope.host),
        if (Platform.isAndroid) const SettingsCard(child: SpeechModelStatus()),
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                handset ? 'Server verbinden' : 'Gerät koppeln',
                style: theme.textTheme.titleMedium,
              ),
              const SizedBox(height: FundusSpace.x2),
              Text(
                'Lass dir auf dem anderen Gerät den Kopplungscode zeigen — '
                'scanne den QR-Code oder füge den Text ein — und gib die '
                'sechsstellige PIN dazu ein. Der Code allein reicht nicht: wer '
                'ihn abfotografiert, hat noch keine Verbindung.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: tokens.textMuted,
                ),
              ),
              if (scope.scanner.isAvailable) ...[
                const SizedBox(height: FundusSpace.x4),
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: tokens.surface,
                    borderRadius: FundusRadius.mdAll,
                    border: Border.all(color: tokens.divider),
                  ),
                  child: ListTile(
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: FundusSpace.x3,
                    ),
                    onTap: sync.isBusy ? null : () => _scan(scope.scanner),
                    leading: Icon(
                      FundusIcons.qrCode,
                      color: tokens.accent,
                      size: FundusIcons.sizeLg,
                    ),
                    title: const Text('QR-Code vom Server scannen'),
                    subtitle: const Text('Danach nur noch die PIN eingeben.'),
                    trailing: FilledButton.tonalIcon(
                      onPressed: sync.isBusy
                          ? null
                          : () => _scan(scope.scanner),
                      icon: Icon(FundusIcons.scan, size: FundusIcons.sizeSm),
                      label: const Text('Scannen'),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: FundusSpace.x4),
              TextField(
                controller: _codeController,
                minLines: 2,
                maxLines: 4,
                decoration: const InputDecoration(
                  labelText: 'Kopplungscode',
                  hintText: '{"type":"fundus_pairing", …}',
                ),
              ),
              const SizedBox(height: FundusSpace.x3),
              Row(
                children: [
                  SizedBox(
                    width: 140,
                    child: TextField(
                      controller: _pinController,
                      focusNode: _pinFocus,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(labelText: 'PIN'),
                    ),
                  ),
                  const SizedBox(width: FundusSpace.x4),
                  FilledButton(
                    onPressed: sync.isBusy
                        ? null
                        : () async {
                            final paired = await sync.pair(
                              code: _codeController.text,
                              pin: _pinController.text,
                            );
                            if (!paired) return;
                            _codeController.clear();
                            _pinController.clear();
                            // Gekoppelt und dann nichts zu sehen wäre die
                            // halbe Antwort: der Katalog kommt gleich mit.
                            // Der Katalog soll sofort sichtbar sein; der
                            // vollständige Positionsabgleich bleibt eine
                            // bewusste Aktion und blockiert das Handy nicht.
                            await scope.connectPairedMachines(
                              withProgress: false,
                            );
                          },
                    child: const Text('Koppeln'),
                  ),
                ],
              ),
              if (sync.failure case final failure?) ...[
                const SizedBox(height: FundusSpace.x3),
                Text(
                  failure,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: tokens.danger,
                  ),
                ),
              ],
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
                    child: Text(
                      'Von diesem Gerät verwendete Server',
                      style: theme.textTheme.titleMedium,
                    ),
                  ),
                  if (sync.peers.isNotEmpty)
                    OutlinedButton.icon(
                      // Kataloge zuerst, Lesestände danach: ein Stand für ein
                      // Werk, das dieses Gerät nicht kennt, hat kein Ziel.
                      onPressed: sync.isBusy || scope.peerLibraries.isBusy
                          ? null
                          : () =>
                                scope.connectPairedMachines(withProgress: true),
                      icon: Icon(FundusIcons.sync, size: FundusIcons.sizeSm),
                      label: const Text('Jetzt abgleichen'),
                    ),
                ],
              ),
              const SizedBox(height: FundusSpace.x3),
              if (sync.peers.isEmpty)
                Text(
                  'Noch keiner. Server, mit denen dieses Gerät gekoppelt '
                  'wurde, stehen hier mit dem letzten Abgleich. Geräte mit '
                  'Zugriff auf diesen Server stehen weiter oben unter '
                  '„Gekoppelte Geräte & Freigaben“.',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: tokens.textFaint,
                  ),
                )
              else
                for (final peer in sync.peers)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(peer.name),
                    subtitle: Text(
                      [
                        peer.baseUrl,
                        if (peer.isGuest) 'Gast · nur Lesen, kein Tracking',
                        if (peer.lastSyncAt != null)
                          'Letzter vollständiger Abgleich ${_when(peer.lastSyncAt!)}',
                        if (peer.lastAttemptAt != null &&
                            (peer.lastSyncAt == null ||
                                peer.lastAttemptAt!.isAfter(peer.lastSyncAt!)))
                          'Letzter Versuch ${_when(peer.lastAttemptAt!)}',
                        if (peer.lastResult != null) peer.lastResult!,
                      ].join(' · '),
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          onPressed: sync.isBusy || peer.isGuest
                              ? null
                              : () => sync.syncWith(peer),
                          icon: Icon(
                            FundusIcons.sync,
                            size: FundusIcons.sizeMd,
                          ),
                          tooltip: 'Abgleichen',
                        ),
                        IconButton(
                          onPressed: () async {
                            await scope.peerLibraries.disconnect(peer.serverId);
                            await sync.forget(peer.serverId);
                          },
                          icon: Icon(
                            FundusIcons.close,
                            size: FundusIcons.sizeMd,
                          ),
                          tooltip: 'Verbindung entfernen',
                        ),
                      ],
                    ),
                  ),
              const SizedBox(height: FundusSpace.x3),
              Text(
                'Das Zugangstoken liegt bei diesem Gerät, nicht in der '
                'Bibliothek — ein Bibliotheksordner wird geteilt, ein Schlüssel '
                'nicht. Eine Neuinstallation kostet daher die Kopplung. '
                'Offline-Kopien und noch nicht synchronisierte lokale '
                'Fortschritte liegen im App-Speicher und können bei einer '
                'Deinstallation verloren gehen; vor einem Update deshalb '
                'einmal verbinden und „Jetzt abgleichen“ ausführen.',
                style: theme.textTheme.labelMedium?.copyWith(
                  color: tokens.textFaint,
                ),
              ),
            ],
          ),
        ),
        if (sync.peers.any((peer) => !peer.isGuest))
          SettingsCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Netzwerk und Geräte', style: theme.textTheme.titleMedium),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Live-Abgleich im Vordergrund'),
                  subtitle: const Text(
                    'Bei Änderungen an Ständen oder Anmerkungen sofort nachsehen. Eine Verbindung je Server, im Hintergrund getrennt. Der regelmäßige Abruf bleibt als Rückfall aktiv.',
                  ),
                  value: scope.settings.liveSync,
                  onChanged: scope.peerLibraries.setLive,
                ),
                for (final peer in sync.peers.where((p) => !p.isGuest))
                  _NetworkPeer(
                    key: ValueKey('${peer.serverId}/${peer.baseUrl}'),
                    peer: peer,
                  ),
              ],
            ),
          ),
        const TransferCard(),
        if (scope.peerLibraries.hasConnection) _peerLibraryCard(context),
        if (journalPeer != null) ...[
          if (sync.peers.length > 1)
            DropdownButton<String>(
              value: journalPeer.serverId,
              isExpanded: true,
              items: [
                for (final p in sync.peers)
                  DropdownMenuItem(
                    value: p.serverId,
                    child: Text(
                      'Journal · ${p.name}',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: (id) => setState(() => _journalServer = id),
            ),
          _Journal(
            key: ValueKey((
              journalPeer.serverId,
              scope.library.library,
              sync.journalRevision,
            )),
            peer: journalPeer,
          ),
        ],
        _adoption(context),
      ],
    );
  }

  /// The paired library that is open, and the way to read it in again.
  ///
  /// The catalogue is a copy, so it goes out of date the moment the other
  /// machine scans. Fetching it again is one button rather than a rule about
  /// when to do it behind the person's back.
  Widget _peerLibraryCard(BuildContext context) {
    final scope = FundusScope.of(context);
    final theme = Theme.of(context);
    final tokens = context.fundus;
    final peers = scope.peerLibraries.connected;

    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Bibliotheken anderer Geräte',
                  style: theme.textTheme.titleMedium,
                ),
              ),
              FundusConnectionDot(state: scope.peerLibraries.connection),
            ],
          ),
          const SizedBox(height: FundusSpace.x2),
          Text(
            'Deren Kataloge liegen hier als Kopie — deshalb ist die Liste '
            'auch ohne Netz da. Die Dateien werden beim Abspielen geholt.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: tokens.textMuted,
            ),
          ),
          const SizedBox(height: FundusSpace.x3),
          for (final entry in peers)
            Padding(
              padding: const EdgeInsets.only(bottom: FundusSpace.x2),
              child: Row(
                children: [
                  FundusConnectionDot(
                    state: entry.connection,
                    showLabel: false,
                  ),
                  const SizedBox(width: FundusSpace.x3),
                  Expanded(
                    child: Text(
                      entry.peer.name,
                      style: theme.textTheme.bodyMedium,
                    ),
                  ),
                  Text(
                    entry.lastMirror == null
                        ? '—'
                        : entry.lastMirror!.written == 0 &&
                              entry.lastMirror!.removed == 0
                        ? 'aktuell'
                        : '${entry.lastMirror!.written} geholt'
                              '${entry.lastMirror!.removed == 0 ? '' : ', ${entry.lastMirror!.removed} entfallen'}',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: tokens.textFaint,
                    ),
                  ),
                ],
              ),
            ),
          const SizedBox(height: FundusSpace.x3),
          Row(
            children: [
              FilledButton.tonalIcon(
                onPressed: scope.peerLibraries.isBusy
                    ? null
                    : scope.peerLibraries.refresh,
                icon: Icon(FundusIcons.sync, size: FundusIcons.sizeSm),
                label: const Text('Kataloge holen'),
              ),
              const SizedBox(width: FundusSpace.x3),
              TextButton(
                onPressed: scope.peerLibraries.isBusy
                    ? null
                    : scope.closePeerLibraries,
                child: const Text('Verbindungen trennen'),
              ),
            ],
          ),
          if (scope.peerLibraries.failure case final failure?) ...[
            const SizedBox(height: FundusSpace.x3),
            Text(
              failure,
              style: theme.textTheme.bodyMedium?.copyWith(color: tokens.danger),
            ),
          ],
        ],
      ),
    );
  }

  /// What the vault remembers of other devices.
  ///
  /// Not a sync — these settings never left the library folder. It is the
  /// answer to a reinstall: the reader settings are still lying there under
  /// another device's name, and this fetches them back.
  Widget _adoption(BuildContext context) {
    final profiles = _profiles;
    if (profiles == null) return const SizedBox.shrink();
    final scope = FundusScope.of(context);
    final theme = Theme.of(context);
    final tokens = context.fundus;

    return FutureBuilder<List<DeviceProfile>>(
      future: profiles,
      builder: (context, snapshot) {
        final all = snapshot.data ?? const <DeviceProfile>[];
        if (all.isEmpty) return const SizedBox.shrink();
        final mine = all
            .where((profile) => profile.key == scope.settings.deviceKey)
            .firstOrNull;
        final others =
            all
                .where((profile) => profile.key != scope.settings.deviceKey)
                .toList()
              ..sort(
                (left, right) => (right.updatedAt ?? DateTime(0)).compareTo(
                  left.updatedAt ?? DateTime(0),
                ),
              );
        return SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Geräte-Einstellungen', style: theme.textTheme.titleMedium),
              const SizedBox(height: FundusSpace.x2),
              Text(
                'Lese- und Playereinstellungen liegen bei der Bibliothek, '
                'nicht in der App — eine Neuinstallation kostet sie deshalb '
                'nicht. Sie kostet allerdings die Kennung: das neu '
                'installierte Fundus ist für die Bibliothek ein neues Gerät, '
                'und der alte Eintrag bleibt liegen. Hier lässt er sich '
                'zurückholen oder wegräumen.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: tokens.textMuted,
                ),
              ),
              const SizedBox(height: FundusSpace.x4),
              if (mine != null)
                _ProfileRow(
                  profile: mine,
                  current: true,
                  onAdopt: null,
                  onForget: null,
                ),
              for (final profile in others)
                _ProfileRow(
                  profile: profile,
                  current: false,
                  onAdopt: () async {
                    await scope.adoptDeviceProfile(profile);
                    if (context.mounted) _reloadProfiles(context);
                  },
                  onForget: () async {
                    await scope.library.library?.deleteDeviceProfile(
                      profile.key,
                    );
                    if (context.mounted) _reloadProfiles(context);
                  },
                ),
            ],
          ),
        );
      },
    );
  }

  void _reloadProfiles(BuildContext context) {
    final library = FundusScope.of(context).library.library;
    setState(() => _profiles = library?.listDeviceProfiles());
  }

  static String _when(DateTime value) {
    final local = value.toLocal();
    String two(int number) => number.toString().padLeft(2, '0');
    return '${two(local.day)}.${two(local.month)}. ${two(local.hour)}:'
        '${two(local.minute)}';
  }
}

/// One device's settings as they lie in the vault.
///
/// The current one is named as such and cannot be adopted from or thrown
/// away — the reason six entries piled up unrecognisably is that nothing
/// said which of them was this device, and nothing offered to remove the
/// rest.
class _ProfileRow extends StatefulWidget {
  const _ProfileRow({
    required this.profile,
    required this.current,
    required this.onAdopt,
    required this.onForget,
  });

  final DeviceProfile profile;
  final bool current;
  final Future<void> Function()? onAdopt;
  final Future<void> Function()? onForget;

  @override
  State<_ProfileRow> createState() => _ProfileRowState();
}

class _ProfileRowState extends State<_ProfileRow> {
  bool _busy = false;

  Future<void> _run(Future<void> Function() action) async {
    setState(() => _busy = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = context.fundus;
    final profile = widget.profile;
    final updated = profile.updatedAt;
    final subtitle = [
      if (profile.platform.isNotEmpty) profile.platform,
      if (updated != null) 'zuletzt ${_SyncState._when(updated)}',
      if (profile.settings.isEmpty) 'keine Einstellungen',
    ].join(' · ');

    return Padding(
      padding: const EdgeInsets.only(bottom: FundusSpace.x3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            widget.current ? FundusIcons.check : FundusIcons.devices,
            size: FundusIcons.sizeMd,
            color: widget.current ? tokens.accent : tokens.textFaint,
          ),
          const SizedBox(width: FundusSpace.x3),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  widget.current
                      ? '${profile.displayName} · dieses Gerät'
                      : profile.displayName,
                  style: theme.textTheme.bodyMedium,
                ),
                if (subtitle.isNotEmpty)
                  Text(
                    subtitle,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: tokens.textFaint,
                    ),
                  ),
              ],
            ),
          ),
          if (!widget.current) ...[
            const SizedBox(width: FundusSpace.x2),
            TextButton(
              onPressed: _busy || widget.onForget == null
                  ? null
                  : () => unawaited(_run(widget.onForget!)),
              child: const Text('Entfernen'),
            ),
            OutlinedButton(
              onPressed: _busy || widget.onAdopt == null
                  ? null
                  : () => unawaited(_run(widget.onAdopt!)),
              child: const Text('Übernehmen'),
            ),
          ],
        ],
      ),
    );
  }
}

/// What the last syncs decided.
///
/// „Der neuere Stand gewinnt" is a defensible rule and an invisible one. This
/// is where it becomes visible: what was decided, for which work, with both
/// values side by side — and, for the ones where both sides had moved, a way
/// to say „nimm doch den anderen".
class _Journal extends StatefulWidget {
  const _Journal({super.key, required this.peer});

  final PeerConnection peer;

  @override
  State<_Journal> createState() => _JournalState();
}

class _JournalState extends State<_Journal> {
  List<SyncEntry>? _entries;
  bool _showAll = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_entries == null) unawaited(_load());
  }

  Future<void> _load() async {
    final entries = await FundusScope.of(context).sync.loadJournal(widget.peer);
    if (!mounted) return;
    setState(() => _entries = entries);
  }

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final theme = Theme.of(context);
    final tokens = context.fundus;
    final all = (_entries ?? const <SyncEntry>[])
        .where((entry) => scope.library.workById(entry.workId) != null)
        .toList();
    final conflicts = all.where((entry) => entry.isConflict).toList();
    final shown = _showAll
        ? all.take(30).toList()
        : conflicts.take(10).toList();

    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Was abgeglichen wurde',
                  style: theme.textTheme.titleMedium,
                ),
              ),
              if (all.isNotEmpty)
                TextButton(
                  onPressed: () => setState(() => _showAll = !_showAll),
                  child: Text(_showAll ? 'Nur Konflikte' : 'Alles zeigen'),
                ),
            ],
          ),
          const SizedBox(height: FundusSpace.x2),
          Text(
            conflicts.isEmpty
                ? 'Bei Konflikten — beide Seiten haben sich bewegt — gewinnt '
                      'der spätere Stand. Solche Fälle stehen hier, damit man '
                      'sie umkehren kann.'
                : '${conflicts.length} Werke, bei denen beide Seiten sich '
                      'bewegt hatten. Entschieden wurde nach dem späteren '
                      'Stand.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: tokens.textMuted,
            ),
          ),
          const SizedBox(height: FundusSpace.x4),
          if (_entries == null)
            const LinearProgressIndicator()
          else if (shown.isEmpty)
            Text(
              all.isEmpty
                  ? 'Noch nichts abgeglichen.'
                  : 'Keine Konflikte — alles war eindeutig.',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: tokens.textFaint,
              ),
            )
          else
            for (final entry in shown)
              Padding(
                padding: const EdgeInsets.only(bottom: FundusSpace.x3),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(entry.title, style: theme.textTheme.bodyMedium),
                          Text(
                            _line(entry),
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: entry.isConflict
                                  ? tokens.accentRamp.s400
                                  : tokens.textFaint,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (entry.canRevert)
                      TextButton(
                        onPressed: scope.sync.isBusy
                            ? null
                            : () async {
                                await scope.sync.revert(widget.peer, entry);
                                if (mounted) await _load();
                              },
                        child: const Text('Doch den anderen'),
                      ),
                  ],
                ),
              ),
        ],
      ),
    );
  }

  /// One line that says what happened without needing the one above it.
  static String _line(SyncEntry entry) {
    final when = _moment(entry.at);
    if (!entry.isConflict) {
      return '${entry.decision.label} · $when';
    }
    if (!entry.canRevert) {
      return 'Älterer Konflikt ohne gespeicherte Version · $when';
    }
    return 'hier ${entry.mine ?? '—'}, dort ${entry.theirs ?? '—'} · '
        '${entry.note ?? ''} · $when';
  }

  static String _moment(DateTime value) {
    final local = value.toLocal();
    String two(int number) => number.toString().padLeft(2, '0');
    return '${two(local.day)}.${two(local.month)}. ${two(local.hour)}:'
        '${two(local.minute)}';
  }
}

class _NetworkPeer extends StatefulWidget {
  const _NetworkPeer({super.key, required this.peer});
  final PeerConnection peer;
  @override
  State<_NetworkPeer> createState() => _NetworkPeerState();
}

class _NetworkPeerState extends State<_NetworkPeer> {
  bool busy = false;
  String? result;
  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final connections = scope.peerLibraries;
    final peer = widget.peer;
    final live = connections.live(peer.serverId);
    return ExpansionTile(
      title: Text('Verbindung zu ${peer.name}'),
      tilePadding: EdgeInsets.zero,
      subtitle: Text(live ? 'Live verbunden' : 'Regelmäßiger Abruf'),
      children: [
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Gerätestatus mit diesem Server teilen'),
          subtitle: const Text(
            'Nur im Standardprofil und im Vordergrund. Meldet alle 20 Sekunden für diesen Server die Wiedergabe ohne Titel und die Größe ungeschützter Offline-Medien. Der Status verfällt nach 55 Sekunden.',
          ),
          value: scope.settings.shareStatus(peer),
          onChanged: scope.library.library?.isPrimaryProfile == true
              ? (v) => connections.share(peer, v)
              : null,
        ),
        const Text(
          'Drei kurze Anfragen und 512 KiB Testdaten. Die Einschätzung gilt für den Weg zu diesem Server.',
        ),
        Wrap(
          children: [
            TextButton.icon(
              icon: const Icon(Icons.speed),
              label: Text(busy ? 'Messung läuft …' : 'Netzwerk testen'),
              onPressed: busy
                  ? null
                  : () async {
                      setState(() {
                        busy = true;
                        result = null;
                      });
                      try {
                        final test = await connections.diagnose(peer);
                        result =
                            '${test.quality} · ${test.latencyMs.toStringAsFixed(1)} ms Laufzeit (Median) · ${test.spreadMs.toStringAsFixed(1)} ms Schwankung · ${test.megabitsPerSecond.toStringAsFixed(1)} Mbit/s Download';
                      } on FundusRemoteException catch (e) {
                        result = e.statusCode == 404
                            ? 'Bitte den Server für die Netzwerkdiagnose aktualisieren.'
                            : e.message;
                      } on Object {
                        result =
                            'Server nicht erreichbar. Verbindung prüfen oder Server erneut suchen.';
                      } finally {
                        if (mounted) setState(() => busy = false);
                      }
                    },
            ),
            TextButton.icon(
              icon: const Icon(Icons.router),
              label: const Text('Server erneut suchen'),
              onPressed: busy || connections.isBusy
                  ? null
                  : () async {
                      final ok = await connections.connect(peer);
                      if (mounted) {
                        setState(
                          () => result = ok
                              ? 'Server verbunden.'
                              : connections.failure,
                        );
                      }
                    },
            ),
          ],
        ),
        if (result != null) Text(result!),
      ],
    );
  }
}
