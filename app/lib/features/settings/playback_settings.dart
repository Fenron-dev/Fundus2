part of 'settings_screen.dart';

/// „Ordner: /Volumes/…" — a label and what it says.
///
/// Two columns where there is room for two, one above the other where there
/// is not. A fixed label column on a phone leaves so little for the value
/// that a single word breaks across three lines.
/// Speed, skip distances and the sleep timer.
///
/// All three are habits rather than properties of a work — someone who
/// listens at 1.4× listens to everything at 1.4× — so they are kept per
/// Which language a film is watched in, once and for all files.
///
/// Picking the track by hand in every episode is the thing this replaces: a
/// wish for the audio, and one rule for the subtitles. A choice made by hand
/// still wins for the file it was made in — this decides what happens when
/// nobody says anything.
class _LanguageCard extends StatelessWidget {
  const _LanguageCard();

  static const _languages = <String, String>{
    'de': 'Deutsch',
    'en': 'Englisch',
    'ja': 'Japanisch',
    'fr': 'Französisch',
    'es': 'Spanisch',
    'it': 'Italienisch',
  };

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final theme = Theme.of(context);
    final tokens = context.fundus;
    final rules = scope.player.preference;
    final wish = rules.audioWishes.firstOrNull;
    final second = rules.audioWishes.length > 1 ? rules.audioWishes[1] : null;

    void save({
      List<String>? audioWishes,
      List<String>? understood,
      SubtitleRule? subtitleRule,
      String? subtitleWish,
      bool clearSubtitleWish = false,
    }) {
      unawaited(
        scope.setTrackRules(
          rules.withRules(
            audioWishes: audioWishes ?? rules.audioWishes,
            understood: understood ?? rules.understood,
            subtitleRule: subtitleRule ?? rules.subtitleRule,
            subtitleWish: clearSubtitleWish
                ? null
                : subtitleWish ?? rules.subtitleWish,
          ),
        ),
      );
    }

    List<String> withFirst(String? language) => [
      ?language,
      if (second != null && second != language) second,
    ];

    List<String> withSecond(String? language) => [
      ?wish,
      if (language != null && language != wish) language,
    ];

    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Sprache', style: theme.textTheme.titleMedium),
          const SizedBox(height: FundusSpace.x2),
          Text(
            'Der Ton wird in dieser Reihenfolge gesucht. Was eine Datei nicht '
            'hat, wird nicht erzwungen — dann bleibt ihre eigene Wahl stehen.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: tokens.textMuted,
            ),
          ),
          const SizedBox(height: FundusSpace.x4),
          Text('Ton, am liebsten', style: theme.textTheme.labelLarge),
          const SizedBox(height: FundusSpace.x2),
          _LanguageChips(
            selected: wish,
            onSelected: (value) => save(audioWishes: withFirst(value)),
          ),
          const SizedBox(height: FundusSpace.x4),
          Text('Sonst', style: theme.textTheme.labelLarge),
          const SizedBox(height: FundusSpace.x2),
          _LanguageChips(
            selected: second,
            onSelected: (value) => save(audioWishes: withSecond(value)),
          ),
          const SizedBox(height: FundusSpace.x6),
          Text('Untertitel', style: theme.textTheme.titleMedium),
          const SizedBox(height: FundusSpace.x2),
          Wrap(
            spacing: FundusSpace.x2,
            runSpacing: FundusSpace.x2,
            children: [
              for (final rule in SubtitleRule.values)
                ChoiceChip(
                  selected: rules.subtitleRule == rule,
                  onSelected: (_) => save(subtitleRule: rule),
                  label: Text(rule.label),
                ),
            ],
          ),
          if (rules.subtitleRule == SubtitleRule.whenForeign ||
              rules.subtitleRule == SubtitleRule.always) ...[
            const SizedBox(height: FundusSpace.x4),
            Text('Untertitel in', style: theme.textTheme.labelLarge),
            const SizedBox(height: FundusSpace.x2),
            _LanguageChips(
              selected: rules.subtitleWish,
              onSelected: (value) =>
                  save(subtitleWish: value, clearSubtitleWish: value == null),
            ),
          ],
          if (rules.subtitleRule == SubtitleRule.whenForeign) ...[
            const SizedBox(height: FundusSpace.x4),
            Text(
              'Sprachen, die ich ohne Untertitel verstehe',
              style: theme.textTheme.labelLarge,
            ),
            const SizedBox(height: FundusSpace.x2),
            Text(
              'Der gewünschte Ton zählt immer dazu. Alles andere führt zu '
              'Untertiteln.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: tokens.textFaint,
              ),
            ),
            const SizedBox(height: FundusSpace.x2),
            Wrap(
              spacing: FundusSpace.x2,
              runSpacing: FundusSpace.x2,
              children: [
                for (final entry in _languages.entries)
                  FilterChip(
                    selected: rules.understood.contains(entry.key),
                    onSelected: (on) => save(
                      understood: on
                          ? [...rules.understood, entry.key]
                          : rules.understood
                                .where((code) => code != entry.key)
                                .toList(),
                    ),
                    label: Text(entry.value),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _LanguageChips extends StatelessWidget {
  const _LanguageChips({required this.selected, required this.onSelected});

  final String? selected;
  final ValueChanged<String?> onSelected;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: FundusSpace.x2,
    runSpacing: FundusSpace.x2,
    children: [
      ChoiceChip(
        selected: selected == null,
        onSelected: (_) => onSelected(null),
        label: const Text('Egal'),
      ),
      for (final entry in _LanguageCard._languages.entries)
        ChoiceChip(
          selected:
              selected != null &&
              TrackPreference.normalise(selected!) == entry.key,
          onSelected: (_) => onSelected(entry.key),
          label: Text(entry.value),
        ),
    ],
  );
}

/// device, in the vault, where a reinstall cannot take them.
class _Playback extends StatelessWidget {
  const _Playback();

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final player = scope.player;
    final habits = player.habits;
    final theme = Theme.of(context);
    final tokens = context.fundus;

    return SettingsPage(
      title: 'Wiedergabe',
      subtitle:
          'Gilt für dieses Gerät und liegt bei der Bibliothek — nach einer '
          'Neuinstallation ist es wieder da.',
      children: [
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Geschwindigkeit', style: theme.textTheme.titleMedium),
              const SizedBox(height: FundusSpace.x3),
              Wrap(
                spacing: FundusSpace.x2,
                runSpacing: FundusSpace.x2,
                children: [
                  for (final rate in PlaybackPreference.rates)
                    ChoiceChip(
                      selected: (habits.rate - rate).abs() < 0.001,
                      onSelected: (_) => player.setRate(rate),
                      label: Text('$rate×'),
                    ),
                ],
              ),
            ],
          ),
        ),
        const _LanguageCard(),
        const _PodcastSubscriptionsCard(),
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Sprungweiten', style: theme.textTheme.titleMedium),
              const SizedBox(height: FundusSpace.x2),
              Text(
                'Zurück meist kürzer als vor: man springt zurück, um etwas '
                'noch einmal zu hören, und vor, um etwas zu überspringen.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: tokens.textMuted,
                ),
              ),
              const SizedBox(height: FundusSpace.x4),
              Text('Zurück', style: theme.textTheme.labelLarge),
              const SizedBox(height: FundusSpace.x2),
              Wrap(
                spacing: FundusSpace.x2,
                runSpacing: FundusSpace.x2,
                children: [
                  for (final seconds in PlaybackPreference.skips)
                    ChoiceChip(
                      selected: habits.skipBack.inSeconds == seconds,
                      onSelected: (_) => scope.setPlaybackHabits(
                        habits.copyWith(skipBack: Duration(seconds: seconds)),
                      ),
                      label: Text('$seconds s'),
                    ),
                ],
              ),
              const SizedBox(height: FundusSpace.x4),
              Text('Vor', style: theme.textTheme.labelLarge),
              const SizedBox(height: FundusSpace.x2),
              Wrap(
                spacing: FundusSpace.x2,
                runSpacing: FundusSpace.x2,
                children: [
                  for (final seconds in PlaybackPreference.skips)
                    ChoiceChip(
                      selected: habits.skipForward.inSeconds == seconds,
                      onSelected: (_) => scope.setPlaybackHabits(
                        habits.copyWith(
                          skipForward: Duration(seconds: seconds),
                        ),
                      ),
                      label: Text('$seconds s'),
                    ),
                ],
              ),
            ],
          ),
        ),
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Filme & Serien', style: theme.textTheme.titleMedium),
              const SizedBox(height: FundusSpace.x2),
              Text(
                'Wo eine Datei Intro, Rückblick oder Abspann als Kapitel '
                'markiert, bietet der Player an, sie zu überspringen.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: tokens.textMuted,
                ),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: habits.skipIntros,
                onChanged: (value) =>
                    scope.setPlaybackHabits(habits.copyWith(skipIntros: value)),
                title: const Text(
                  'Intro und Rückblick automatisch überspringen',
                ),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: habits.nightMode,
                onChanged: (value) =>
                    scope.setPlaybackHabits(habits.copyWith(nightMode: value)),
                title: const Text('Nachtmodus'),
                subtitle: const Text(
                  'Leise Stellen lauter, laute leiser — Dialoge bleiben '
                  'verständlich, ohne dass Explosionen jemanden wecken.',
                ),
              ),
            ],
          ),
        ),
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Nächste Folge', style: theme.textTheme.titleMedium),
              const SizedBox(height: FundusSpace.x2),
              Text(
                'Am Ende einer Folge zeigt der Player, was als Nächstes '
                'kommt. Von allein weiterzuspielen ist das, wofür eine Serie '
                'da ist — und einen Abend, an dem es das nicht ist, kostet es '
                'einen Schalter.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: tokens.textMuted,
                ),
              ),
              const SizedBox(height: FundusSpace.x3),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: habits.autoplayNext,
                onChanged: (value) => scope.setPlaybackHabits(
                  habits.copyWith(autoplayNext: value),
                ),
                title: const Text('Automatisch weiterspielen'),
              ),
              if (habits.autoplayNext) ...[
                const SizedBox(height: FundusSpace.x2),
                Text('Wartezeit', style: theme.textTheme.labelLarge),
                const SizedBox(height: FundusSpace.x2),
                Wrap(
                  spacing: FundusSpace.x2,
                  runSpacing: FundusSpace.x2,
                  children: [
                    for (final seconds in PlaybackPreference.autoplayDelays)
                      ChoiceChip(
                        selected: habits.autoplayDelay.inSeconds == seconds,
                        onSelected: (_) => scope.setPlaybackHabits(
                          habits.copyWith(
                            autoplayDelay: Duration(seconds: seconds),
                          ),
                        ),
                        label: Text('$seconds s'),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Reihenfolge', style: theme.textTheme.titleMedium),
              const SizedBox(height: FundusSpace.x2),
              Text(
                'Gilt für Werke mit mehreren Titeln — ein Album, ein '
                'Hörbuch in Dateien. Die zufällige Reihenfolge wird einmal '
                'gezogen und behalten, damit „zurück" sagen kann, was lief.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: tokens.textMuted,
                ),
              ),
              const SizedBox(height: FundusSpace.x3),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: habits.shuffle,
                onChanged: (value) =>
                    scope.setPlaybackHabits(habits.copyWith(shuffle: value)),
                title: const Text('Zufällige Reihenfolge'),
              ),
              const SizedBox(height: FundusSpace.x2),
              Text('Wiederholen', style: theme.textTheme.labelLarge),
              const SizedBox(height: FundusSpace.x2),
              Wrap(
                spacing: FundusSpace.x2,
                runSpacing: FundusSpace.x2,
                children: [
                  for (final mode in RepeatMode.values)
                    ChoiceChip(
                      selected: habits.repeat == mode,
                      onSelected: (_) => scope.setPlaybackHabits(
                        habits.copyWith(repeat: mode),
                      ),
                      label: Text(mode.label),
                    ),
                ],
              ),
            ],
          ),
        ),
        SettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Sleep-Timer', style: theme.textTheme.titleMedium),
              const SizedBox(height: FundusSpace.x2),
              Text(
                'Die Voreinstellung, wenn der Timer im Player ohne Auswahl '
                'gestartet wird.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: tokens.textMuted,
                ),
              ),
              const SizedBox(height: FundusSpace.x4),
              Wrap(
                spacing: FundusSpace.x2,
                runSpacing: FundusSpace.x2,
                children: [
                  for (final minutes in PlaybackPreference.sleepChoices)
                    ChoiceChip(
                      selected: habits.sleepTimer.inMinutes == minutes,
                      onSelected: (_) => scope.setPlaybackHabits(
                        habits.copyWith(sleepTimer: Duration(minutes: minutes)),
                      ),
                      label: Text('$minutes min'),
                    ),
                ],
              ),
              const SizedBox(height: FundusSpace.x3),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: habits.sleepAtChapterEnd,
                onChanged: (value) => scope.setPlaybackHabits(
                  habits.copyWith(sleepAtChapterEnd: value),
                ),
                title: const Text('Bis zum Kapitelende weiterlaufen'),
                subtitle: Text(
                  'Mitten im Satz aufzuhören spart vier Minuten und kostet '
                  'die Stelle, an der man eingeschlafen ist.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: tokens.textMuted,
                  ),
                ),
              ),
              const SizedBox(height: FundusSpace.x2),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: habits.shakeToExtendSleepTimer,
                onChanged: (value) => scope.setPlaybackHabits(
                  habits.copyWith(shakeToExtendSleepTimer: value),
                ),
                title: const Text('Schütteln verlängert den Sleep-Timer'),
                subtitle: Text(
                  'Ein bewusstes Doppelschütteln fügt fünf Minuten hinzu. '
                  'Der Sensor läuft nur, solange ein Timer aktiv ist, auf Android.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: tokens.textMuted,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
