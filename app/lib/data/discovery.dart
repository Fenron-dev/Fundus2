import 'dart:math';
import 'package:fundus_core/fundus_core.dart';
import '../app/app_settings.dart';
import 'work_view.dart';

/// Device-local rules. Only IDs are stored for explicit selections.
class Discovery {
  Discovery(this.settings, this.vault);
  final AppSettings settings;
  final FundusLibrary vault;
  String get key => '${vault.manifest.libraryId}/${vault.profileId}';
  Map<String, Object?> get _data => settings.discoveryData(key);
  List<Programme> get groups => [
    for (final raw in (_data['groups'] as List? ?? const []).whereType<Map>())
      Programme.fromJson(raw),
  ];
  Set<String> get hidden =>
      (_data['hidden'] as List? ?? const []).whereType<String>().toSet();
  Future<void> setHidden(Set<String> ids) =>
      settings.saveDiscovery(key, {..._data, 'hidden': ids.toList()});
  Future<void> save(Programme group) => settings.saveDiscovery(key, {
    ..._data,
    'groups': [
      for (final value in groups)
        if (value.id != group.id) value.toJson(),
      group.toJson(),
    ],
  });
  Future<void> remove(String id) => settings.saveDiscovery(key, {
    ..._data,
    'groups': [
      for (final group in groups)
        if (group.id != id) group.toJson(),
    ],
  });
}

enum GroupKind {
  shelf('Regal'),
  world('Medienwelt'),
  channel('Sender');

  const GroupKind(this.label);
  final String label;
}

class Programme {
  Programme(this.kind, {String? key}) : id = key ?? FundusId.generate();
  final GroupKind kind;
  final String id;
  String name = '', type = '', tag = '', source = '', order = 'manual';
  Map<String, int> chronology = {};
  bool any = false,
      favourite = false,
      unfinished = false,
      unstarted = false,
      pinned = true;
  int? fromYear, toYear;
  int rotation = 1, startHour = 0;
  bool shuffled = false, spreadRepeats = false;
  String fallbackShelf = '';
  int startMinute = 0;
  Map<int, String> weekly = {};
  DateTime? fixedStart(DateTime day) => weekly.containsKey(day.weekday)
      ? DateTime(day.year, day.month, day.day, startHour, startMinute)
      : null;
  DateTime? nextStart(DateTime now) {
    for (var i = 0; i <= 7; i++) {
      final at = fixedStart(DateTime(now.year, now.month, now.day + i));
      if (at != null && at.isAfter(now)) return at;
    }
    return null;
  }

  List<String> members = [];
  List<String> saved = [];
  Map<String, String> relations = {};
  factory Programme.fromJson(Map raw) {
    final item = Programme(
      GroupKind.values.firstWhere(
        (e) => e.name == raw['kind'],
        orElse: () => GroupKind.shelf,
      ),
      key: raw['id'] as String?,
    );
    return item
      ..name = raw['name'] as String? ?? ''
      ..type = raw['type'] as String? ?? ''
      ..tag = raw['tag'] as String? ?? ''
      ..source = raw['source'] as String? ?? ''
      ..order = raw['order'] as String? ?? 'manual'
      ..chronology = Map<String, int>.from(raw['chronology'] as Map? ?? {})
      ..any = raw['any'] == true
      ..favourite = raw['fav'] == true
      ..unfinished = raw['unfinished'] == true
      ..unstarted = raw['unstarted'] == true
      ..pinned = raw['pinned'] != false
      ..fromYear = (raw['from'] as int?)
      ..toYear = (raw['to'] as int?)
      ..rotation = (raw['rotation'] as int? ?? 1).clamp(1, 10)
      ..startHour = (raw['hour'] as int? ?? 0).clamp(0, 23)
      ..shuffled = raw['shuffle'] == true
      ..spreadRepeats = raw['spread_repeats'] == true
      ..fallbackShelf = raw['fallback_shelf'] as String? ?? ''
      ..startMinute = (raw['minute'] as int? ?? 0).clamp(0, 59)
      ..weekly = {
        for (final e in (raw['weekly'] as Map? ?? {}).entries)
          if (int.tryParse('${e.key}') case final int day
              when day >= 1 && day <= 7 && e.value is String)
            day: e.value as String,
      }
      ..members = (raw['members'] as List? ?? []).whereType<String>().toList()
      ..saved = (raw['saved'] as List? ?? []).whereType<String>().toList()
      ..relations = Map<String, String>.from(raw['relations'] as Map? ?? {});
  }
  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind.name,
    'name': name,
    'type': type,
    'source': source,
    'tag': tag,
    'order': order,
    'chronology': chronology,
    'any': any,
    'fav': favourite,
    'unfinished': unfinished,
    'unstarted': unstarted,
    'pinned': pinned,
    'from': fromYear,
    'to': toYear,
    'rotation': rotation,
    'hour': startHour,
    'shuffle': shuffled,
    'spread_repeats': spreadRepeats,
    'fallback_shelf': fallbackShelf,
    'minute': startMinute,
    'weekly': {for (final e in weekly.entries) '${e.key}': e.value},
    'members': members,
    'saved': saved,
    'relations': relations,
  };

  List<WorkView> resolve(List<WorkView> visible, List<LibrarySavedView> views) {
    if (kind == GroupKind.world) {
      final map = {for (final w in visible) w.id: w};
      final result = [for (final id in members) ?map[id]];
      if (order != 'manual') {
        int rank(WorkView w) =>
            (order == 'year' ? w.summary.publishedYear : chronology[w.id]) ??
            2147483647;
        result.sort((a, b) {
          final diff = rank(a).compareTo(rank(b));
          return diff != 0 ? diff : a.title.compareTo(b.title);
        });
      }
      return result;
    }
    final sets = <Set<String>>[];
    if (saved.isNotEmpty) {
      final pool = visible.map((w) => w.summary).toList();
      for (final id in saved) {
        final view = views.where((v) => v.id == id).firstOrNull;
        sets.add(
          view == null
              ? {}
              : LibraryWorkSearch.apply(
                  pool,
                  view.query,
                ).map((w) => w.id).toSet(),
        );
      }
    }
    final terms = tag
        .toLowerCase()
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toSet();
    return visible.where((work) {
      final s = work.summary;
      if (kind == GroupKind.channel && work.mediaType?.showsVideo != true) {
        return false;
      }
      if (source.isNotEmpty && s.sourceId != source) return false;
      final tests = [
        if (favourite) s.favourite,
        if (unfinished) !work.finished,
        if (unstarted) !work.hasProgress && !work.finished,
        if (type.isNotEmpty) work.mediaType?.id == type,
        if (terms.isNotEmpty)
          [...s.tags, ...s.genres].any((t) => terms.contains(t.toLowerCase())),
        if (fromYear != null || toYear != null)
          s.publishedYear != null &&
              s.publishedYear! >= (fromYear ?? 0) &&
              s.publishedYear! <= (toYear ?? 9999),
        for (final ids in sets) ids.contains(work.id),
      ];
      return tests.isEmpty ||
          (any ? tests.any((b) => b) : tests.every((b) => b));
    }).toList();
  }
}

typedef Recommendation = ({WorkView work, String reason, int score});
List<Recommendation> recommendations(
  List<WorkView> visible,
  Map<String, int> votes, {
  int seed = 0,
}) {
  final affinities = <String, int>{};
  Map<String, String> features(WorkView w) => {
    if (w.summary.series?.isNotEmpty == true)
      'series/${w.summary.series}': 'Aus der Reihe „${w.summary.series}“',
    if (w.summary.author.trim().isNotEmpty)
      'author/${w.summary.author}': 'Auch von ${w.summary.author}',
    for (final tag in {...w.summary.genres, ...w.summary.tags})
      'tag/$tag': 'Passend zu „$tag“',
    if (w.mediaType != null)
      'type/${w.mediaType!.id}': 'Mehr aus ${w.mediaType!.label}',
  };
  for (final w in visible) {
    final support =
        (w.summary.favourite ? 5 : 0) +
        (w.finished
            ? 3
            : w.hasProgress
            ? 1
            : 0) +
        (votes[w.id] ?? 0).clamp(-1, 1) * 5;
    if (support == 0) continue;
    for (final feature in features(w).keys) {
      affinities.update(feature, (v) => v + support, ifAbsent: () => support);
    }
  }
  final random = Random(seed);
  final ranked = <Recommendation>[];
  for (final w in visible) {
    if (w.finished ||
        w.hasProgress ||
        (votes[w.id] ?? 0) < 0 ||
        w.summary.status == 'missing') {
      continue;
    }
    var best = 0, score = 0;
    var reason = 'Noch nicht begonnen';
    for (final f in features(w).entries) {
      final weight = f.key.startsWith('type/')
          ? 1
          : f.key.startsWith('series/')
          ? 6
          : 3;
      final points = (affinities[f.key] ?? 0).clamp(-10, 10) * weight;
      score += points;
      if (points > best) {
        best = points;
        reason = f.value;
      }
    }
    ranked.add((
      work: w,
      reason: reason,
      score: score * 100 + random.nextInt(100),
    ));
  }
  ranked.sort((a, b) => b.score.compareTo(a.score));
  return ranked;
}

typedef Airing = ({
  String workId,
  LibraryPlaybackTrack track,
  DateTime start,
  Duration offset,
});

class ChannelGuide {
  ChannelGuide(
    this.programme,
    Map<String, List<LibraryPlaybackTrack>> tracks, {
    Map<String, List<LibraryPlaybackTrack>> fallback = const {},
  }) {
    final extra =
        fallback.entries.where((e) => !tracks.containsKey(e.key)).toList()
          ..sort((a, b) => a.key.compareTo(b.key));
    final absent =
        tracks.values
            .where(
              (files) =>
                  files.isEmpty ||
                  !files.any(
                    (t) => (t.duration ?? Duration.zero) > Duration.zero,
                  ),
            )
            .length +
        programme.weekly.values
            .toSet()
            .where((id) => !tracks.containsKey(id))
            .length;
    final replacements = extra
        .where(
          (e) =>
              e.value.any((t) => (t.duration ?? Duration.zero) > Duration.zero),
        )
        .take(max(absent, tracks.isEmpty ? 1 : 0));
    tracks = {...tracks, for (final e in replacements) e.key: e.value};
    substitutes = replacements.map((e) => e.key).toSet();
    final ids = tracks.keys.toList()..sort();
    if (programme.shuffled) ids.shuffle(Random(_stableSeed(programme.id)));
    final queues = <String, List<LibraryPlaybackTrack>>{};
    for (final id in ids) {
      final files = tracks[id]!
          .where((t) => t.duration != null && t.duration! > Duration.zero)
          .toList();
      skipped += tracks[id]!.length - files.length;
      if (files.isNotEmpty) queues[id] = files;
    }
    if (programme.spreadRepeats && queues.isNotEmpty) {
      // Distribute each series through one cycle, preserving episode order.
      final ranked =
          <({double phase, String id, LibraryPlaybackTrack track})>[];
      for (final entry in queues.entries) {
        for (final (i, t) in entry.value.indexed) {
          ranked.add((phase: i / entry.value.length, id: entry.key, track: t));
        }
      }
      final rank = {for (final (i, id) in ids.indexed) id: i};
      ranked.sort(
        (a, b) => a.phase == b.phase
            ? rank[a.id]!.compareTo(rank[b.id]!)
            : a.phase.compareTo(b.phase),
      );
      for (final e in ranked) {
        _items.add((id: e.id, track: e.track));
        _total += e.track.duration!.inMilliseconds;
      }
      return;
    }
    for (var i = 0; queues.isNotEmpty; i += programme.rotation) {
      for (final id in queues.keys.toList()) {
        final list = queues[id]!;
        for (final file in list.skip(i).take(programme.rotation)) {
          _items.add((id: id, track: file));
          _total += file.duration!.inMilliseconds;
        }
        if (i + programme.rotation >= list.length) queues.remove(id);
      }
    }
  }
  static int _stableSeed(String id) =>
      id.codeUnits.fold(0, (a, b) => (a * 31 + b) & 0x7fffffff);
  final Programme programme;
  Set<String> substitutes = {};
  final _items = <({String id, LibraryPlaybackTrack track})>[];
  int _total = 0, skipped = 0;
  List<Airing> guide(DateTime now, {int? count}) {
    if (_total <= 0) return [];
    var anchor = DateTime(
      2020,
      1,
      1,
      programme.startHour,
      programme.startMinute,
    );
    int slot(DateTime start) {
      final desired = programme.weekly[start.weekday];
      final index = _items.indexWhere((e) => e.id == desired);
      if (index >= 0) return index;
      final alt = _items.indexWhere((e) => substitutes.contains(e.id));
      return alt >= 0 ? alt : 0;
    }

    var i = 0;
    if (programme.weekly.isNotEmpty) {
      for (var d = 0; d <= 7; d++) {
        final start = programme.fixedStart(
          DateTime(now.year, now.month, now.day - d),
        );
        if (start != null && !start.isAfter(now)) {
          anchor = start;
          i = slot(start);
          break;
        }
      }
    }
    var elapsed = now.difference(anchor).inMilliseconds % _total;
    while (elapsed >= _items[i].track.duration!.inMilliseconds) {
      elapsed -= _items[i].track.duration!.inMilliseconds;
      i = (i + 1) % _items.length;
    }
    var start = now.subtract(Duration(milliseconds: elapsed));
    return List.generate(count ?? _items.length, (n) {
      final entry = _items[i];
      final item = (
        workId: entry.id,
        track: entry.track,
        start: start,
        offset: n == 0 ? Duration(milliseconds: elapsed) : Duration.zero,
      );
      final next = programme.nextStart(start);
      start = start.add(entry.track.duration!);
      if (next != null && !next.isAfter(start)) {
        i = slot(next);
        start = next;
      } else {
        i = (i + 1) % _items.length;
      }
      return item;
    });
  }
}
