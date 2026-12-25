import 'dart:io';
import 'dart:typed_data';
import 'package:path/path.dart' as p;

/// Read container timing without decoding frames. Bound both the number of
/// atoms and the bytes read, including for files with bogus lengths.
Duration? videoDuration(File file) {
  RandomAccessFile? input;
  try {
    final stream = input = file.openSync();
    final length = stream.lengthSync();
    Duration? valid(num milliseconds) =>
        milliseconds.isFinite && milliseconds >= 1 && milliseconds <= 604800000
        ? Duration(milliseconds: milliseconds.round())
        : null;
    if ({
      '.mp4',
      '.m4v',
      '.mov',
    }.contains(p.extension(file.path).toLowerCase())) {
      var cursor = 0, end = length;
      var movie = false;
      for (var i = 0; i < 4096 && cursor + 8 <= end; i++) {
        stream.setPositionSync(cursor);
        final data = ByteData.sublistView(stream.readSync(40));
        final size = data.getUint32(0);
        final type = data.getUint32(4);
        final header = size == 1 ? 16 : 8;
        final bytes = size == 1
            ? data.getUint64(8)
            : size == 0
            ? end - cursor
            : size;
        if (bytes < header || bytes > end - cursor) return null;
        if (type == 0x6d6f6f76 && !movie) {
          movie = true;
          end = cursor + bytes;
          cursor += header;
          continue;
        }
        if (movie && type == 0x6d766864) {
          stream.setPositionSync(cursor + header);
          final box = ByteData.sublistView(stream.readSync(32));
          final long = box.getUint8(0) == 1;
          if (bytes < header + (long ? 32 : 20) || box.getUint8(0) > 1) {
            return null;
          }
          final scale = box.getUint32(long ? 20 : 12);
          final ticks = long ? box.getUint64(24) : box.getUint32(16);
          return valid(ticks / scale * 1000);
        }
        cursor += bytes;
      }
    } else if ({
      '.mkv',
      '.webm',
    }.contains(p.extension(file.path).toLowerCase())) {
      final data = ByteData.sublistView(stream.readSync(1024 * 1024));
      var cursor = 0, limit = data.lengthInBytes, scale = 1000000;
      var info = false;
      double? ticks;
      int read(int bytes) {
        var value = 0;
        for (var i = 0; i < bytes; i++) {
          value = value * 256 + data.getUint8(cursor++);
        }
        return value;
      }

      int vint(bool id) {
        final first = read(1);
        if (first == 0) throw const FormatException();
        final extra = 8 - first.bitLength;
        if (id && extra > 3) throw const FormatException();
        final high = id ? first : first & (0x7f >> extra);
        return (high << (8 * extra)) | read(extra);
      }

      for (var i = 0; i < 4096 && cursor < limit; i++) {
        final id = vint(true), size = vint(false);
        if (size < 0) return null;
        if (id == 0x18538067) continue;
        if (id == 0x1549a966) {
          info = true;
          if (size > limit - cursor) return null;
          limit = cursor + size;
          continue;
        }
        if (size > limit - cursor) return null;
        if (info && id == 0x2ad7b1 && size <= 8) {
          scale = read(size);
          continue;
        }
        if (info && id == 0x4489 && (size == 4 || size == 8)) {
          ticks = size == 4 ? data.getFloat32(cursor) : data.getFloat64(cursor);
        }
        cursor += size;
      }
      if (ticks != null) return valid(ticks * scale / 1000000);
    }
  } on Object {
    return null;
  } finally {
    input?.closeSync();
  }
  return null;
}
