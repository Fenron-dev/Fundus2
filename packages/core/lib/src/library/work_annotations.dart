import 'dart:convert';
import 'package:crypto/crypto.dart';

import '../model/media_position.dart';

/// A sorted digest lets both peers confirm a complete, unchanged index
/// without transmitting one entry per work.
String syncIndexDigest(
  Map<String, ({String? position, String? marks})> entries,
) {
  final keys = entries.keys.toList()..sort();
  return sha256
      .convert(
        utf8.encode(
          jsonEncode([
            for (final id in keys)
              [id, entries[id]!.position, entries[id]!.marks],
          ]),
        ),
      )
      .toString();
}

String markVersion(
  MediaPosition position,
  String? fileId, {
  String? label,
  String? note,
  String? quote,
  String? color,
}) => sha256
    .convert(
      utf8.encode(
        jsonEncode([fileId, position.syncKey, label, note, quote, color]),
      ),
    )
    .toString();

/// Both fingerprints are checked again before applying an explicit decision.
typedef MarkConflict = ({
  String workId,
  String id,
  String localVersion,
  String remoteVersion,
  bool localDeleted,
  bool remoteDeleted,
  String description,
  LibraryBookmark? bookmark,
  LibraryHighlight? highlight,
});

final class LibraryRating {
  const LibraryRating({
    required this.id,
    required this.workId,
    required this.value,
    required this.updatedAt,
    this.fileId,
    this.userId = 'default',
  });

  final String id;
  final String workId;
  final String? fileId;

  /// -1 = Daumen runter, 1 = Daumen hoch.
  final int value;
  final String userId;
  final DateTime updatedAt;

  String get fingerprint => '$workId|${fileId ?? ''}|$userId';
}

final class LibraryBookmark {
  const LibraryBookmark({
    required this.id,
    required this.workId,
    required this.mediaPosition,
    required this.createdAt,
    this.fileId,
    this.label,
    this.note,
  });

  final String id;
  final String workId;
  final String? fileId;
  final MediaPosition mediaPosition;

  /// Compatibility accessor for existing audio-player callers.
  Duration get position => Duration(
    milliseconds: ((mediaPosition.numericValue ?? 0) * 1000).round(),
  );

  String get displayPosition => mediaPosition.displayValue;
  final String? label;
  final String? note;
  final DateTime createdAt;
}

final class LibraryNote {
  const LibraryNote({
    required this.id,
    required this.markdown,
    required this.createdAt,
  });

  final String id;
  final String markdown;
  final DateTime createdAt;
}

final class LibraryHighlight {
  static const defaultColor = '#FFF176';
  const LibraryHighlight({
    required this.id,
    required this.workId,
    required this.mediaPosition,
    required this.quote,
    required this.createdAt,
    this.fileId,
    this.color = defaultColor,
    this.note,
  });

  final String id;
  final String workId;
  final String? fileId;
  final MediaPosition mediaPosition;
  final String quote;
  final String color;
  final String? note;
  final DateTime createdAt;
}

final class WorkAnnotations {
  const WorkAnnotations({
    this.tags = const [],
    this.note = '',
    this.notes = const [],
    this.bookmarks = const [],
    this.highlights = const [],
    this.ratings = const [],
    this.deletedRatings = const {},
    this.deletedMarks = const {},
  });

  final List<String> tags;

  /// Latest note, retained for compatibility with older callers.
  final String note;
  final List<LibraryNote> notes;
  final Map<String, String> deletedMarks;
  final List<LibraryBookmark> bookmarks;
  String? versionOf(String id) {
    for (final b in bookmarks) {
      if (b.id == id) {
        return markVersion(
          b.mediaPosition,
          b.fileId,
          label: b.label,
          note: b.note,
        );
      }
    }
    for (final h in highlights) {
      if (h.id == id) {
        return markVersion(
          h.mediaPosition,
          h.fileId,
          quote: h.quote,
          note: h.note,
          color: h.color,
        );
      }
    }
    return null;
  }

  final List<LibraryHighlight> highlights;
  final List<LibraryRating> ratings;

  /// Deletion timestamps by file ID. The empty key denotes a work vote.
  final Map<String, DateTime> deletedRatings;

  int get thumbsUpCount => ratings.where((rating) => rating.value > 0).length;
  int get thumbsDownCount => ratings.where((rating) => rating.value < 0).length;
  int get unratedCount => 0;
}

String exportAnnotationsAsMarkdown({
  required String workTitle,
  required WorkAnnotations annotations,
}) {
  final buffer = StringBuffer('# $workTitle – Fundus-Annotationen\n\n');
  if (annotations.bookmarks.isNotEmpty) {
    buffer.writeln('## Lesezeichen\n');
    for (final bookmark in annotations.bookmarks) {
      buffer.writeln(
        '- **${bookmark.label ?? bookmark.displayPosition}** '
        '(${bookmark.mediaPosition.chapterId ?? 'ohne Kapitel'})',
      );
      if (bookmark.note?.trim().isNotEmpty ?? false) {
        buffer.writeln('  - ${bookmark.note!.trim()}');
      }
    }
    buffer.writeln();
  }
  if (annotations.highlights.isNotEmpty) {
    buffer.writeln('## Hervorhebungen\n');
    for (final highlight in annotations.highlights) {
      buffer.writeln(
        '### ${highlight.mediaPosition.chapterId ?? 'Textstelle'} · '
        '${highlight.mediaPosition.displayValue}\n',
      );
      buffer.writeln('> ${highlight.quote.replaceAll('\n', '\n> ')}\n');
      if (highlight.note?.trim().isNotEmpty ?? false) {
        buffer.writeln(highlight.note!.trim());
        buffer.writeln();
      }
    }
  }
  return buffer.toString();
}

String exportAnnotationsAsJson({
  required String workId,
  required String workTitle,
  required WorkAnnotations annotations,
}) => const JsonEncoder.withIndent('  ').convert({
  'format_version': 1,
  'work_id': workId,
  'work_title': workTitle,
  'exported_at': DateTime.now().toUtc().toIso8601String(),
  'bookmarks': [
    for (final bookmark in annotations.bookmarks)
      {
        'id': bookmark.id,
        'file_id': bookmark.fileId,
        'position': bookmark.mediaPosition.toJson(),
        'label': bookmark.label,
        'note': bookmark.note,
        'created_at': bookmark.createdAt.toUtc().toIso8601String(),
      },
  ],
  'highlights': [
    for (final highlight in annotations.highlights)
      {
        'id': highlight.id,
        'file_id': highlight.fileId,
        'position': highlight.mediaPosition.toJson(),
        'quote': highlight.quote,
        'color': highlight.color,
        'note': highlight.note,
        'created_at': highlight.createdAt.toUtc().toIso8601String(),
      },
  ],
});
