import 'dart:io';
import 'dart:isolate';
import 'package:path/path.dart' as p;
import 'epub_package.dart';
import 'reflow_document.dart';

/// One chapter, already turned into paragraphs.
final class TextChapter {
  const TextChapter({
    required this.id,
    required this.title,
    required this.document,
  });

  final String id;
  final String title;
  final ReflowDocument document;
}

/// Where a text comes from.
///
/// The third of the source interfaces, next to `MediaByteSource` for bytes
/// and `ComicPageSource` for pages: a chapter fetched from a peer joins by
/// implementing this rather than by growing a second reader.
abstract interface class TextSource {
  String get name;

  /// The chapters, in reading order. A file without chapters answers with
  /// one, which is the honest shape of a plain text.
  Future<List<TextChapter>> chapters();
}

/// EPUB and the plain text formats, from a file on this device.
final class FileTextSource implements TextSource {
  FileTextSource(
    this.path, {
    String? name,
    this.adapter = const EpubPackageAdapter(),
  }) : _name = name;

  final String path;
  final String? _name;
  final EpubPackageAdapter adapter;

  @override
  String get name => _name ?? p.basename(path);

  /// Unpacks the book and turns it into paragraphs — away from the interface.
  ///
  /// Opening an EPUB reads every entry of a zip and runs every chapter
  /// through the reflow. That is a second or several of straight computation,
  /// and on the interface's own isolate it stops the app dead: nothing
  /// repaints, so the book that was open before stays on the screen looking
  /// like the answer. It belongs on a worker, like the comic archives already
  /// are.
  @override
  Future<List<TextChapter>> chapters() {
    final resolved = name;
    return identical(adapter, const EpubPackageAdapter())
        ? Isolate.run(() => readOnWorker(path, resolved))
        : readOnWorker(path, resolved, adapter: adapter);
  }

  static Future<List<TextChapter>> readOnWorker(
    String path,
    String name, {
    EpubPackageAdapter adapter = const EpubPackageAdapter(),
  }) async {
    final extension = p.extension(path).toLowerCase();
    if (extension == '.epub') {
      final publication = await adapter.openFile(path);
      final chapters = [
        for (final chapter in publication.chapters)
          TextChapter(
            id: chapter.id,
            title: chapter.title.trim().isEmpty
                ? 'Ohne Titel'
                : chapter.title.trim(),
            document: ReflowDocument.parse(
              chapter.html,
              format: ReflowSourceFormat.html,
            ),
          ),
      ];
      // An EPUB whose chapters are all empty is still a book; showing nothing
      // would be worse than showing a short one.
      return chapters
          .where((chapter) => chapter.document.paragraphs.isNotEmpty)
          .toList(growable: false);
    }

    final source = await File(path).readAsString();
    return [
      TextChapter(
        id: 'document',
        title: name,
        document: ReflowDocument.parse(
          source,
          format: switch (extension) {
            '.html' || '.htm' => ReflowSourceFormat.html,
            '.md' || '.markdown' => ReflowSourceFormat.markdown,
            _ => ReflowSourceFormat.plainText,
          },
        ),
      ),
    ];
  }
}
