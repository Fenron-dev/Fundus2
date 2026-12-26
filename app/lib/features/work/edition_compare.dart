import 'dart:io';
import 'package:flutter/material.dart';
import 'package:fundus_core/fundus_core.dart';
import 'package:fundus_design/fundus_design.dart' show FundusSpace;
import 'package:path/path.dart' as p;
import '../../app/fundus_scope.dart';
import '../../data/work_view.dart';
import '../../media/text_reader_controller.dart';

typedef EditionPoint = ({
  String title,
  String file,
  String? chapter,
  Duration? time,
});

String _normalized(String value) => value
    .toLowerCase()
    .replaceAll(
      RegExp(r'^\s*(?:(?:kapitel|chapter|teil|track)\s*)?\d+[\s.:-]+'),
      '',
    )
    .replaceAll(RegExp(r'[^\p{L}\d]', unicode: true), '');

class ChapterMatcher {
  ChapterMatcher(List<String> names) : count = names.length {
    for (final (i, name) in names.indexed) {
      final key = _normalized(name);
      if (key.isNotEmpty) indices[key] = indices.containsKey(key) ? -1 : i;
    }
  }
  final int count;
  final indices = <String, int>{};
  ({int index, bool exact}) match(String title, int index) {
    final target = indices[_normalized(title)] ?? -1;
    if (target >= 0) return (index: target, exact: true);
    return (index: count == 0 ? -1 : index.clamp(0, count - 1), exact: false);
  }
}

class _Edition {
  const _Edition(this.info, this.chapters, this.position, this.marks);
  final List<String> info;
  final List<EditionPoint> chapters;
  final MediaPosition? position;
  final List<MediaPosition> marks;

  int locate(MediaPosition? mark) {
    if (mark == null) return -1;
    return chapters.lastIndexWhere(
      (e) =>
          e.file == mark.fileId &&
          (e.chapter != null
              ? mark.chapterId == e.chapter
              : (e.time?.inMilliseconds ?? 0) <=
                    (mark.numericValue ?? 0) * 1000),
    );
  }
}

Future<_Edition> _readEdition(
  FundusLibrary library,
  String id,
  bool text,
) => library.inspect((v) async {
  final work = v.workSummary(id)!;
  final bytes = v.workStorage(id);
  final tracks = v.playbackTracks(id);
  final marks = v.loadAnnotations(id);
  final info = [
    work.title,
    [
      work.author,
      ?work.publisher,
      ?work.publishedYear?.toString(),
      ?work.language,
      ?work.isbn,
    ].where((s) => s.isNotEmpty).join(' · '),
    if (work.narrators.isNotEmpty) work.narrators.join(', '),
    work.sourceId == FundusDatabase.localSourceId
        ? work.sourcePath
        : 'Serverbibliothek',
    '${bytes.files} Dateien · ${(bytes.bytes / 1048576).toStringAsFixed(1)} MiB',
    if (bytes.width != null && bytes.height != null)
      '${bytes.width} × ${bytes.height}',
    for (final t in tracks)
      [
        t.title,
        if (t.duration != null) t.duration.toString().split('.').first,
        ?t.audioMetadata?.codec,
        if (t.audioMetadata?.channels != null)
          '${t.audioMetadata!.channels} Kanäle',
        if (t.subtitles.isNotEmpty) '${t.subtitles.length} Untertitel',
      ].join(' · '),
  ];
  final points = <EditionPoint>[];
  if (text) {
    final root = await v.root.resolveSymbolicLinks();
    for (final t in tracks) {
      if (!TextReaderController.isReadableFile(t.title)) continue;
      try {
        final file = File(t.absolutePath);
        if (t.absolutePath.isEmpty ||
            (!t.isRemote &&
                !p.isWithin(root, await file.resolveSymbolicLinks())) ||
            await file.length() > 128 * 1024 * 1024) {
          continue;
        }
        final contents = await FileTextSource.readOnWorker(
          t.absolutePath,
          t.title,
        );
        for (final c in contents) {
          points.add((
            title: c.title,
            file: t.fileId,
            chapter: c.id,
            time: null,
          ));
        }
      } on Object {
        info.add('Kapitel nicht lesbar · ${t.title}');
      }
    }
  } else {
    for (final c in await v.playbackChapters(id)) {
      points.add((
        title: c.title,
        file: c.fileId,
        chapter: null,
        time: c.position,
      ));
    }
  }
  return _Edition(info, points, v.loadProgress(id)?.position, [
    for (final b in marks.bookmarks) b.mediaPosition.withFileId(b.fileId),
    for (final h in marks.highlights) h.mediaPosition.withFileId(h.fileId),
  ]);
});

class EditionButton extends StatelessWidget {
  const EditionButton(this.work, {super.key});
  final WorkView work;
  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    return OutlinedButton.icon(
      icon: const Icon(Icons.compare),
      label: const Text('Fassungen vergleichen'),
      onPressed: () async {
        final vault = scope.library.library;
        var query = '';
        final target = await showDialog<String>(
          context: context,
          builder: (ctx) => ListenableBuilder(
            listenable: scope.library,
            builder: (_, child) => StatefulBuilder(
              builder: (context, update) {
                final items = scope.library.works
                    .where(
                      (w) =>
                          identical(vault, scope.library.library) &&
                          w.id != work.id &&
                          !scope.protection.hides(w) &&
                          w.title.toLowerCase().contains(query),
                    )
                    .toList();
                final title = work.title.toLowerCase();
                int rank(WorkView w) => w.title.toLowerCase() == title
                    ? 0
                    : w.summary.series != null &&
                          w.summary.series == work.summary.series
                    ? 1
                    : 2;
                items.sort((a, b) => rank(a).compareTo(rank(b)));
                return AlertDialog(
                  title: const Text('Andere Fassung wählen'),
                  content: SizedBox(
                    width: MediaQuery.sizeOf(context).width,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        TextField(
                          decoration: const InputDecoration(
                            labelText: 'Titel suchen',
                          ),
                          onChanged: (v) =>
                              update(() => query = v.trim().toLowerCase()),
                        ),
                        if (items.isEmpty)
                          const Text(
                            'Keine weitere sichtbare Fassung für diese Suche.',
                          ),
                        Flexible(
                          child: ListView.builder(
                            shrinkWrap: true,
                            itemCount: items.length,
                            itemBuilder: (_, i) => ListTile(
                              title: Text(items[i].title),
                              subtitle: Text(
                                [items[i].subtitle, items[i].kind].join(' · '),
                              ),
                              onTap: () => Navigator.pop(ctx, items[i].id),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('Schließen'),
                    ),
                  ],
                );
              },
            ),
          ),
        );
        if (target != null &&
            context.mounted &&
            identical(vault, scope.library.library)) {
          await compareEditions(context, scope, work.id, target);
        }
      },
    );
  }
}

Future<void> compareEditions(
  BuildContext context,
  FundusScopeState scope,
  String first,
  String second,
) async {
  final vault = scope.library.library;
  final left = scope.library.workById(first),
      right = scope.library.workById(second);
  if (vault == null || left == null || right == null) return;
  bool visible() =>
      identical(vault, scope.library.library) &&
      [first, second].every((id) {
        final w = scope.library.workById(id);
        return w != null && !scope.protection.hides(w);
      });
  if (!visible()) return;
  final reading = TextReaderController.handles(left),
      targetText = TextReaderController.handles(right);
  final canSwitch =
      (reading && right.kind == 'audiobook') ||
      (targetText && left.kind == 'audiobook');
  final future = Future.wait([
    _readEdition(vault, first, reading),
    _readEdition(vault, second, targetText),
  ]);
  final selected = await Navigator.of(context).push<EditionPoint>(
    MaterialPageRoute(
      builder: (ctx) => Scaffold(
        appBar: AppBar(title: const Text('Fassungen vergleichen')),
        body: ListenableBuilder(
          listenable: Listenable.merge([scope.library, scope.protection]),
          builder: (_, child) {
            if (!visible()) {
              return const Center(child: Text('Fassung nicht mehr sichtbar.'));
            }
            return FutureBuilder(
              future: future,
              builder: (context, snapshot) {
                if (snapshot.hasError) {
                  return const Center(
                    child: Text('Dateien oder Kapitel nicht lesbar.'),
                  );
                }
                if (!snapshot.hasData) {
                  return const Center(child: CircularProgressIndicator());
                }
                final a = snapshot.requireData.first,
                    b = snapshot.requireData.last;
                final names = b.chapters.map((e) => e.title).toList();
                final matcher = ChapterMatcher(names);
                final mapping = [
                  for (final (i, c) in a.chapters.indexed)
                    matcher.match(c.title, i),
                ];
                final at = a.locate(a.position);
                final suggested = at < 0 ? 0 : mapping[at].index;
                int mapped = 0;
                for (final mark in a.marks) {
                  final i = a.locate(mark);
                  if (i >= 0 && mapping[i].exact) mapped++;
                }
                Widget detail(_Edition e) => Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final s in e.info.take(12))
                      if (s.isNotEmpty) Text(s),
                    if (e.info.length > 12)
                      Text('Weitere Angaben · ${e.info.length - 12}'),
                    Text(
                      '${e.chapters.length} Kapitel · ${e.marks.length} Marken',
                    ),
                  ],
                );
                return ListView(
                  padding: const EdgeInsets.all(FundusSpace.x4),
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(child: detail(a)),
                        const SizedBox(width: FundusSpace.x4),
                        Expanded(child: detail(b)),
                      ],
                    ),
                    const Divider(),
                    Text(
                      '${mapping.where((m) => m.exact).length} Kapitel mit eindeutigem Titel · $mapped von ${a.marks.length} Marken einem Kapitel zuordenbar',
                    ),
                    const Text(
                      'Vorschau nach Kapiteltitel. Genaue Textstellen und Zeiten können abweichen. Es wird nichts zusammengeführt.',
                    ),
                    if (canSwitch && b.chapters.isEmpty)
                      const Text(
                        'Die Zielfassung zuerst offline laden und erneut prüfen.',
                      ),
                    if (canSwitch && b.chapters.isNotEmpty) ...[
                      const Divider(),
                      Text(
                        targetText
                            ? 'Im Buch weiterlesen'
                            : 'Im Hörbuch weiterhören',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      Text(
                        at >= 0 && mapping[at].exact
                            ? 'Kapitel mit übereinstimmendem Titel'
                            : 'Geschätzter Einstieg nach Reihenfolge. Bitte das Kapitel prüfen.',
                      ),
                      FilledButton(
                        onPressed: () =>
                            Navigator.pop(ctx, b.chapters[suggested]),
                        child: Text(
                          'Am Kapitelanfang starten · ${b.chapters[suggested].title}',
                        ),
                      ),
                      TextButton(
                        onPressed: () async {
                          final point = await showDialog<EditionPoint>(
                            context: ctx,
                            builder: (dialog) => AlertDialog(
                              title: const Text('Kapitel auswählen'),
                              content: SizedBox(
                                width: MediaQuery.sizeOf(dialog).width,
                                child: ListenableBuilder(
                                  listenable: scope.library,
                                  builder: (_, child) => !visible()
                                      ? const SizedBox.shrink()
                                      : ListView.builder(
                                          shrinkWrap: true,
                                          itemCount: b.chapters.length,
                                          itemBuilder: (_, i) => ListTile(
                                            title: Text(b.chapters[i].title),
                                            onTap: () => Navigator.pop(
                                              dialog,
                                              b.chapters[i],
                                            ),
                                          ),
                                        ),
                                ),
                              ),
                            ),
                          );
                          if (point != null && ctx.mounted && visible()) {
                            Navigator.pop(ctx, point);
                          }
                        },
                        child: const Text('Anderes Kapitel auswählen'),
                      ),
                    ],
                    for (final (i, m) in mapping.indexed.take(100))
                      ListTile(
                        title: Text(a.chapters[i].title),
                        subtitle: Text(
                          m.exact
                              ? names[m.index]
                              : 'Keine eindeutige Entsprechung',
                        ),
                      ),
                  ],
                );
              },
            );
          },
        ),
      ),
    ),
  );
  if (selected != null && scope.mounted && visible()) {
    await scope.play(
      right,
      startAt: selected.file,
      at: selected.time,
      chapterId: selected.chapter,
    );
  }
}
