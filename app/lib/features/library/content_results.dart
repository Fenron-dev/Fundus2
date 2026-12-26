import 'package:flutter/material.dart';
import 'package:fundus_design/fundus_design.dart' show FundusSpace;
import 'package:fundus_core/fundus_core.dart';
import '../../app/app_navigation.dart';
import '../../app/fundus_scope.dart';

class ContentResults extends StatefulWidget {
  const ContentResults({super.key, required this.query});
  final String query;
  @override
  State<ContentResults> createState() => _ContentResultsState();
}

class _ContentResultsState extends State<ContentResults> {
  ContentSearchSession? _session;
  Stream<ContentSearchResult>? _job;
  Object? _source;
  Object? _works;
  Set<String> _allowed = const {};
  bool _locked = true;

  @override
  void didUpdateWidget(ContentResults oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.query != oldWidget.query) {
      _session?.cancel();
      _job = null;
    }
  }

  @override
  void dispose() {
    _session?.close();
    super.dispose();
  }

  void _start(FundusScopeState scope) {
    final vault = scope.library.library;
    if (vault == null) return;
    _source = vault;
    _locked = !scope.protection.isUnlocked;
    final session = _session ??= ContentSearchSession(vault);
    final visible = {
      for (final w in scope.library.works)
        if (!scope.protection.hides(w)) w.id,
    };
    _works = scope.library.works;
    _allowed = visible;
    setState(() => _job = session.search(widget.query, visible));
  }

  Widget _cancel() => TextButton.icon(
    onPressed: () {
      _session?.cancel();
      setState(() => _job = null);
    },
    icon: const Icon(Icons.stop_circle_outlined),
    label: const Text('Suche abbrechen'),
  );

  Future<void> _open(FundusScopeState scope, ContentHit hit) async {
    final work = scope.library.workById(hit.workId);
    if (work == null || scope.protection.hides(work)) return;
    final position = hit.position;
    if (position == null || position.fileId == null) {
      scope.navigation.go(WorkRoute(hit.workId));
      return;
    }
    await scope.play(
      work,
      startAt: position.fileId,
      anchor: LibraryBookmark(
        id: 'search',
        workId: work.id,
        fileId: position.fileId,
        mediaPosition: position,
        createdAt: DateTime.now(),
      ),
      chapterId: position.chapterId,
      at: position.kind == MediaPositionKind.time
          ? Duration(
              milliseconds: ((position.numericValue ?? 0) * 1000).round(),
            )
          : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final scope = FundusScope.of(context);
    final changed = !identical(_works, scope.library.works);
    _works = scope.library.works;
    if (_source != scope.library.library ||
        _locked == scope.protection.isUnlocked ||
        (changed && _allowed.any((id) => scope.library.workById(id) == null))) {
      _allowed = const {};
      _session?.close();
      _session = null;
      _job = null;
    }
    if (_job == null) {
      return Center(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.all(FundusSpace.x8),
          children: [
            const Text(
              'Durchsucht Notizen, Markierungen, Lesezeichen, Kapiteltitel sowie lokale EPUB-, Text-, Markdown- und HTML-Dateien bis 128 MB. Bei großen Bibliotheken kann das dauern.',
            ),
            const SizedBox(height: FundusSpace.x4),
            FilledButton.icon(
              onPressed: () => _start(scope),
              icon: const Icon(Icons.search),
              label: const Text('Inhalte durchsuchen'),
            ),
          ],
        ),
      );
    }
    return StreamBuilder<ContentSearchResult>(
      key: ObjectKey(_job),
      stream: _job,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(
            child: TextButton(
              onPressed: () => _start(scope),
              child: const Text('Suche fehlgeschlagen · Erneut versuchen'),
            ),
          );
        }
        final running = snapshot.connectionState != ConnectionState.done;
        if (!snapshot.hasData) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [const CircularProgressIndicator(), _cancel()],
            ),
          );
        }
        final data = snapshot.requireData;
        final hits = data.hits.where((h) {
          final w = scope.library.workById(h.workId);
          return w != null && !scope.protection.hides(w);
        }).toList();
        return ListView.builder(
          itemCount: hits.length + 1,
          itemBuilder: (context, index) {
            if (index == 0) {
              return ListTile(
                title: Text(
                  '${data.limited ? "Erste " : ""}${hits.length} Fundstellen',
                ),
                trailing: running ? _cancel() : null,
                subtitle: data.skipped == 0
                    ? null
                    : Text(
                        '${data.skipped} Dateien nicht lesbar oder außerhalb der Suchgrenzen',
                      ),
              );
            }
            final hit = hits[index - 1];
            return ListTile(
              title: Text(
                '${scope.library.workById(hit.workId)!.title} · ${hit.kind}',
              ),
              subtitle: Text(
                hit.snippet,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => _open(scope, hit),
            );
          },
        );
      },
    );
  }
}
