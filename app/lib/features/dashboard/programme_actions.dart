part of 'discovery_page.dart';

Iterable<Airing> _week(ChannelGuide guide, DateTime now) sync* {
  for (var i = 0; i <= 7; i++) {
    final at = guide.programme.fixedStart(
      DateTime(now.year, now.month, now.day + i),
    );
    if (at != null &&
        !at.isBefore(now) &&
        at.isBefore(
          DateTime(now.year, now.month, now.day + 7, now.hour, now.minute),
        )) {
      yield* guide.guide(at, count: 1);
    }
  }
}

class _Guide extends StatefulWidget {
  const _Guide({required this.group, required this.works});
  final Programme group;
  final List<WorkView> works;
  @override
  State<_Guide> createState() => _GuideState();
}

class _GuideState extends State<_Guide> {
  ChannelGuide? guide;
  String? error;
  bool busy = false;
  Timer? timer;
  Object? _vault;
  String? _signature;
  String get signature =>
      '${widget.group.toJson()} / ${widget.works.map((w) => '${w.id}:${w.origin}').join('/')}';
  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  Future<void> _load(FundusScopeState scope) async {
    final vault = scope.library.library!;
    final key = signature;
    setState(() {
      busy = true;
      error = null;
      guide = null;
    });
    try {
      final replacement = Discovery(scope.settings, vault).groups
          .where(
            (g) =>
                g.id == widget.group.fallbackShelf && g.kind == GroupKind.shelf,
          )
          .firstOrNull;
      final fallback =
          replacement
              ?.resolve(scope.library.works, scope.savedViews)
              .where(
                (w) =>
                    w.mediaType?.showsVideo == true &&
                    w.origin != FundusOrigin.unreachable,
              )
              .map((w) => w.id)
              .toSet() ??
          <String>{};
      final ids = widget.works.map((w) => w.id).toSet();
      final all = await vault.channelTracks({...ids, ...fallback});
      final tracks = {
        for (final id in ids)
          id: scope.library.workById(id)?.origin == FundusOrigin.unreachable
              ? <LibraryPlaybackTrack>[]
              : all[id] ?? <LibraryPlaybackTrack>[],
      };
      if (!mounted || vault != scope.library.library || key != signature) {
        return;
      }
      guide = ChannelGuide(
        widget.group,
        tracks,
        fallback: {for (final id in fallback) id: all[id] ?? []},
      );
      _vault = vault;
      _signature = key;
      timer?.cancel();
      timer = Timer.periodic(const Duration(seconds: 15), (_) {
        if (mounted) setState(() {});
      });
    } on Object {
      error = 'Programm konnte nicht geladen werden.';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _play(FundusScopeState scope, bool live) async {
    final vault = scope.library.library;
    if (vault == null || vault != _vault || _signature != signature) return;
    final entries = <QueueEntry>[];
    final schedule = guide!.guide(DateTime.now());
    for (final item in schedule) {
      final work = scope.library.workById(item.workId);
      if (work == null || scope.protection.hides(work)) return;
      entries.add(QueueEntry(work: work, track: item.track));
    }
    if (entries.isEmpty) return;
    await scope.tuneChannel(
      widget.group.name,
      entries,
      live ? schedule.first.offset : Duration.zero,
      liveGuide: live ? guide : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final current = scope.library.library == _vault && _signature == signature
        ? guide
        : null;
    final schedule =
        current?.guide(DateTime.now(), count: 5) ?? const <Airing>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextButton.icon(
          onPressed: busy ? null : () => _load(scope),
          icon: const Icon(Icons.live_tv),
          label: Text(busy ? 'Lese Laufzeiten …' : 'Programm anzeigen'),
        ),
        if (error != null) Text(error!),
        if (current != null && current.substitutes.isNotEmpty)
          Text('${current.substitutes.length} Ersatzwerke aus dem Regal'),
        if (current != null && current.programme.weekly.isNotEmpty)
          ExpansionTile(
            title: const Text('Die nächsten sieben Tage'),
            children: [
              for (final row in _week(current, DateTime.now()))
                ListTile(
                  title: Text(
                    '${_days[row.start.weekday - 1]} · ${row.start.toString().substring(11, 16)}',
                  ),
                  subtitle: Text(
                    scope.library.workById(row.workId)?.title ??
                        'Nicht verfügbar',
                  ),
                ),
            ],
          ),
        if (current != null && current.skipped > 0)
          Text(
            '${current.skipped} Dateien ohne bekannte Laufzeit ausgelassen.',
          ),
        if (current != null && schedule.isEmpty)
          const Text('Keine abspielbare Sendung mit bekannter Laufzeit.'),
        if (schedule.isNotEmpty) ...[
          for (final entry in schedule)
            Text(
              '${entry.start.toLocal().toString().substring(11, 16)} · ${scope.library.workById(entry.workId)?.title ?? ""} · ${entry.track.title}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          Wrap(
            spacing: FundusSpace.x3,
            children: [
              FilledButton(
                onPressed: () => _play(scope, true),
                child: const Text('Live einschalten'),
              ),
              TextButton(
                onPressed: () => _play(scope, false),
                child: const Text('Von vorn'),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

class _OfflinePreview extends StatefulWidget {
  const _OfflinePreview({required this.group});
  final Programme group;
  @override
  State<_OfflinePreview> createState() => _OfflinePreviewState();
}

class _OfflinePreviewState extends State<_OfflinePreview> {
  int count = 3, mb = 2048;
  bool busy = false;
  String? error;
  OfflinePlan? plan;
  List<OfflinePlannedFile> cleanup = [];
  List<OfflineRule> selection = [];
  OfflinePolicy? policy;
  Object? works;
  String get target => 'smart/${widget.group.id}';
  Future<void> _preview(FundusScopeState scope) async {
    setState(() {
      busy = true;
      error = null;
      plan = null;
    });
    final existing = scope.settings.offlinePolicy;
    final next = OfflinePolicy(
      enabled: true,
      nextFiles: existing.nextFiles,
      storageBudgetBytes: mb * 1024 * 1024,
      wifiOnly: existing.wifiOnly,
      chargingOnly: existing.chargingOnly,
      removeConsumed: existing.removeConsumed,
      playAhead: existing.playAhead,
    );
    final rule = OfflineRule(
      scope: OfflineRuleScope.shelf,
      targetId: target,
      nextFiles: count,
    );
    final current = scope.library.works;
    try {
      final rules = [
        for (final other in scope.offline.rules)
          if (other.key != rule.key) other,
        rule,
      ];
      final candidates = await scope.offline.cleanupPreview(rules);
      final result = await scope.offline.preview(
        policyOverride: next,
        rulesOverride: rules,
      );
      if (!mounted || !identical(current, scope.library.works)) return;
      cleanup = candidates;
      selection = rules;
      policy = next;
      works = current;
      plan = result;
    } on Object {
      error = 'Vorschau nicht möglich. Speicher und Verbindung prüfen.';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final active = scope.offline.rules.any((r) => r.targetId == target);
    final preview = identical(works, scope.library.works) ? plan : null;
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      title: Text(active ? 'Offline-Regel aktiv' : 'Automatisch mitnehmen'),
      children: [
        const Text(
          'Nächste ungehörte oder ungesehene Dateien pro Werk. Das Gesamtbudget gilt für alle Offline-Regeln dieses Geräts.',
        ),
        Wrap(
          spacing: FundusSpace.x6,
          children: [
            DropdownButton<int>(
              value: count,
              items: [
                for (final n in [1, 2, 3, 5, 10, 20])
                  DropdownMenuItem(value: n, child: Text('$n Dateien')),
              ],
              onChanged: busy
                  ? null
                  : (v) => setState(() {
                      count = v!;
                      plan = null;
                    }),
            ),
            DropdownButton<int>(
              value: mb,
              items: [
                for (final n in [512, 1024, 2048, 4096, 8192, 16384])
                  DropdownMenuItem(value: n, child: Text('${n / 1024} GB')),
              ],
              onChanged: busy
                  ? null
                  : (v) => setState(() {
                      mb = v!;
                      plan = null;
                    }),
            ),
          ],
        ),
        TextButton(
          onPressed: busy ? null : () => _preview(scope),
          child: Text(
            busy ? 'Prüfung läuft …' : 'Alle Regeln mit Vorschau prüfen',
          ),
        ),
        if (error != null) Text(error!),
        if (preview != null) ...[
          Text(
            '${preview.files.length} Downloads · ${formatBytes(preview.bytesToDownload)} · ${preview.deferred.length} zurückgestellt',
          ),
          if (preview.deferred.isNotEmpty)
            const Text(
              'Verbindung, Ladezustand, bekannte Dateigröße und Restbudget bestimmen, was geladen werden kann.',
            ),
          for (final file in preview.files.take(30))
            Text('Laden · ${file.track.title}'),
          if (preview.files.length > 30)
            Text('Und ${preview.files.length - 30} weitere Dateien'),
          Text(
            '${cleanup.length} bestätigte, verbrauchte Kopien für die erneute Löschprüfung. Automatisches Entfernen ist ${policy!.removeConsumed ? "an" : "aus"}.',
          ),
          for (final file in cleanup.take(30))
            Text('Kopie · ${file.track.title}'),
          FilledButton.tonal(
            onPressed: () async {
              final vault = scope.library.library;
              if (vault == null || !identical(works, scope.library.works)) {
                return;
              }
              await scope.settings.setOfflineConfiguration(
                vault.manifest.libraryId,
                policy!,
                selection,
              );
              if (mounted) setState(() => plan = null);
            },
            child: const Text('Automatik und Gesamtbudget übernehmen'),
          ),
        ],
        if (active)
          TextButton(
            onPressed: () async {
              await scope.offline.removeRule('shelf:$target');
              if (mounted) setState(() => plan = null);
            },
            child: const Text('Regel entfernen'),
          ),
      ],
    );
  }
}
