import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';

import 'package:fundus_core/fundus_core.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import 'pairing_code.dart';
import 'pinned_client.dart';

/// What went wrong talking to the other side.
final class FundusRemoteException implements Exception {
  const FundusRemoteException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  /// Whether asking again later could work. A wrong token will not fix
  /// itself; a server that is switched off might.
  bool get isTransient => statusCode == null || statusCode! >= 500;

  @override
  String toString() => message;
}

/// One library on the other side.
final class RemoteLibrary {
  const RemoteLibrary({
    required this.id,
    required this.name,
    this.workCount = 0,
  });

  final String id;
  final String name;
  final int workCount;
}

/// A work as the other side describes it.
final class RemoteWork {
  const RemoteWork({
    required this.id,
    required this.kind,
    required this.title,
    this.subtitle = '',
    this.authors = const [],
    this.series,
    this.fileCount = 0,
    this.hasCover = false,
    this.tags = const [],
  });

  final String id;
  final String kind;
  final String title;
  final String subtitle;
  final List<String> authors;
  final String? series;
  final int fileCount;
  final bool hasCover;
  final List<String> tags;
}

final class NetworkMeasurement {
  const NetworkMeasurement(
    this.latencyMs,
    this.spreadMs,
    this.megabitsPerSecond,
  );
  final double latencyMs, spreadMs, megabitsPerSecond;
  String get quality => latencyMs > 200 || megabitsPerSecond < 3
      ? 'Eingeschränkt'
      : latencyMs > 70 || spreadMs > 150 || megabitsPerSecond < 15
      ? 'Mittel'
      : 'Gut';
}

/// Talking to another Fundus.
///
/// Only the calls the client actually makes, and each one named after what it
/// means rather than after its route. Everything goes through one place so
/// the bearer token, the timeouts and the error shape are decided once.
final class FundusRemoteClient {
  FundusRemoteClient({
    required this.baseUri,
    required this.token,
    http.Client? httpClient,
    String? certificateFingerprint,
    this.timeout = const Duration(seconds: 20),
  }) : _http =
           httpClient ??
           (certificateFingerprint == null || certificateFingerprint.isEmpty
               ? http.Client()
               : pinnedHttpClient(certificateFingerprint));

  final Uri baseUri;
  final String token;
  final Duration timeout;
  final http.Client _http;
  bool? _supportsPublicationManifests;
  bool accessDenied = false;
  Map<String, Object?> _checked(http.Response response) {
    if (response.statusCode == 401 || response.statusCode == 403) {
      accessDenied = true;
    }
    return _decode(response);
  }

  /// Older servers or servers without a configured CPU model return no offer.
  Future<SpeechModelManifest?> speechModel() async {
    try {
      return SpeechModelManifest.fromJson(
        await _getBounded('/v1/tts/model', maxBytes: 1024 * 1024),
      );
    } on FundusRemoteException catch (error) {
      if (error.statusCode == 404) return null;
      rethrow;
    }
  }

  /// Streams to an app-owned staging file. Never buffers model weights in
  /// memory, follows redirects, or accepts bytes differing from the offer.
  ///
  /// With [resume], a shorter file already at [destination] is continued with
  /// a range request instead of being fetched again: a few hundred megabytes
  /// over a phone's Wi-Fi should not start from zero after every hiccup. The
  /// checksum still covers the whole file, the part already on disk included.
  /// A server that ignores the range answers with the whole file, which then
  /// simply replaces the partial one.
  Future<void> downloadSpeechModelFile({
    required SpeechModelManifest model,
    required int index,
    required File destination,
    void Function(int received)? onProgress,
    bool resume = false,
  }) async {
    final entry = model.files[index];
    var have = 0;
    if (resume && await destination.exists()) {
      have = await destination.length();
      if (have >= entry.bytes) {
        // Complete or longer than announced: nothing to continue from.
        await destination.delete();
        have = 0;
      }
    }
    RandomAccessFile? output;
    try {
      final request =
          http.Request(
              'GET',
              baseUri.resolve('/v1/tts/models/${model.id}/files/$index'),
            )
            ..followRedirects = false
            ..headers.addAll({
              ..._headers,
              'accept-encoding': 'identity',
              if (have > 0) 'range': 'bytes=$have-',
            });
      final response = await _http.send(request).timeout(timeout);
      final continued =
          have > 0 &&
          response.statusCode == 206 &&
          (response.headers['content-range'] ?? '').startsWith('bytes $have-');
      final expectedLength = continued ? entry.bytes - have : entry.bytes;
      if ((response.statusCode != 200 && !continued) ||
          (response.contentLength != null &&
              response.contentLength != expectedLength)) {
        await response.stream.listen((_) {}).cancel();
        throw FundusRemoteException(
          'Die Sprachmodell-Datei konnte nicht vollständig vom Server geladen werden.',
          statusCode: response.statusCode,
        );
      }
      final hashResult = _ModelDigestSink();
      final hash = sha256.startChunkedConversion(hashResult);
      var received = 0;
      if (continued) {
        await for (final chunk in destination.openRead(0, have)) {
          hash.add(chunk);
        }
        received = have;
        output = await destination.open(mode: FileMode.append);
        onProgress?.call(received);
      } else {
        output = await destination.open(mode: FileMode.writeOnly);
      }
      await for (final chunk in response.stream.timeout(timeout)) {
        received += chunk.length;
        if (received > entry.bytes) {
          throw const FormatException(
            'Die Sprachmodell-Datei ist größer als angekündigt.',
          );
        }
        hash.add(chunk);
        await output.writeFrom(chunk);
        onProgress?.call(received);
      }
      hash.close();
      await output.flush();
      if (received != entry.bytes) {
        throw const FormatException(
          'Die Sprachmodell-Datei wurde nicht vollständig übertragen.',
        );
      }
      if (hashResult.value?.toString() != entry.sha256) {
        await output.close();
        output = null;
        // A wrong file must not be continued next time.
        if (await destination.exists()) await destination.delete();
        throw const FormatException(
          'Die Prüfsumme der Sprachmodell-Datei stimmt nicht. Bitte erneut laden.',
        );
      }
    } finally {
      await output?.close();
    }
  }

  Future<bool> supportsPublicationManifests() async {
    if (_supportsPublicationManifests != null) {
      return _supportsPublicationManifests!;
    }
    final info = await _get('/v1/capabilities');
    final capabilities = info['capabilities'];
    return _supportsPublicationManifests =
        capabilities is List && capabilities.contains('publication_manifests');
  }

  /// Claims a pairing code and returns the token that follows from it.
  ///
  /// Unauthenticated by nature — this is the call that earns the credentials.
  static Future<({String token, String serverId, String serverName})> claim({
    required FundusPairingCode code,
    required String pin,
    required String deviceId,
    required String deviceName,
    http.Client? httpClient,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    if (code.isExpired) {
      throw const FundusRemoteException(
        'Der Kopplungscode ist abgelaufen. Lass dir auf dem anderen Gerät '
        'einen neuen zeigen.',
      );
    }
    // The code names the certificate; from here on nothing else is accepted.
    final client = httpClient ?? pinnedHttpClient(code.certificateFingerprint);
    final addresses = [code.baseUri, ...code.alternateBaseUris];
    FundusRemoteException? lastFailure;
    try {
      for (var index = 0; index < addresses.length; index++) {
        final address = addresses[index];
        final lastAddress = index == addresses.length - 1;
        try {
          final response = await client
              .post(
                address.resolve('/v1/pairing/claim'),
                headers: const {'content-type': 'application/json'},
                body: jsonEncode({
                  'nonce': code.nonce,
                  'pin': pin.trim(),
                  'device_id': deviceId,
                  'device_name': deviceName,
                }),
              )
              .timeout(timeout);
          final decoded = _decode(response);
          final issued = decoded['token'];
          if (issued is! String || issued.isEmpty) {
            throw const FundusRemoteException(
              'Die Gegenstelle hat kein Zugangstoken ausgestellt.',
            );
          }
          return (
            token: issued,
            serverId: '${decoded['server_id'] ?? code.serverId}',
            serverName: '${decoded['server_name'] ?? code.serverName ?? ''}',
          );
        } on FundusRemoteException catch (error) {
          // HTTP responses (especially a wrong PIN or an expired session)
          // are authoritative and must not be hidden by trying another IP.
          if (error.statusCode != null || lastAddress) rethrow;
          lastFailure = error;
        } on Object catch (error) {
          final unreachable = _unreachable(error);
          if (lastAddress) throw unreachable;
          lastFailure = unreachable;
        }
      }
      throw lastFailure ??
          const FundusRemoteException('Die Gegenstelle antwortet nicht.');
    } finally {
      if (httpClient == null) client.close();
    }
  }

  /// A cheap authenticated request, used as a heartbeat.
  ///
  /// It has to be authenticated: `/health` answers without a token and would
  /// therefore prove nothing and — more to the point — would not tell the
  /// other side that this device is still there. The paired-device list on
  /// the far end is kept alive by requests arriving with the token.
  String? changeHint;
  bool supportsLiveChanges = false;

  /// Use a dedicated client so closing it interrupts the socket immediately.
  Stream<String> changes() async* {
    final request = http.Request('GET', baseUri.resolve('/v1/changes'))
      ..followRedirects = false
      ..headers.addAll({..._headers, 'accept': 'text/event-stream'});
    final response = await _http.send(request).timeout(timeout);
    if (response.statusCode != 200 ||
        response.headers['content-type']?.split(';').first !=
            'text/event-stream') {
      await response.stream.listen((_) {}).cancel();
      throw FundusRemoteException(
        'Live-Abgleich nicht verfügbar.',
        statusCode: response.statusCode,
      );
    }
    final row = <int>[];
    final digest = RegExp(r'^data: ([0-9a-f]{64})$');
    await for (final chunk in response.stream.timeout(
      const Duration(seconds: 55),
    )) {
      for (final byte in chunk) {
        if (byte == 10) {
          if (row.isNotEmpty) {
            final match = digest.firstMatch(ascii.decode(row).trimRight());
            if (match == null) {
              throw const FormatException('Ungültiger Änderungshinweis.');
            }
            yield match[1]!;
            row.clear();
          }
        } else {
          if (row.length >= 96) {
            throw const FormatException('Änderungshinweis zu lang.');
          }
          row.add(byte);
        }
      }
    }
  }

  /// User-initiated test. Three small authenticated round trips, then one
  /// bounded, uncompressed sample on the same connection.
  Future<NetworkMeasurement> diagnose() async {
    Future<int> measure(bool sample) async {
      final clock = Stopwatch()..start();
      final request =
          http.Request(
              'GET',
              baseUri.resolve('/v1/diagnostics${sample ? "?sample=1" : ""}'),
            )
            ..followRedirects = false
            ..headers.addAll({..._headers, 'accept-encoding': 'identity'});
      final response = await _http.send(request).timeout(timeout);
      final expected = sample ? 512 * 1024 : 1;
      if (response.statusCode != 200 ||
          (response.contentLength != null &&
              response.contentLength != expected)) {
        await response.stream.listen((_) {}).cancel();
        throw FundusRemoteException(
          'Verbindung oder Serverversion prüfen.',
          statusCode: response.statusCode,
        );
      }
      var count = 0;
      await for (final part in response.stream.timeout(timeout)) {
        count += part.length;
        if (count > expected || clock.elapsed > timeout) {
          throw const FundusRemoteException('Messung abgebrochen.');
        }
      }
      if (count != expected) {
        throw const FundusRemoteException('Testdaten unvollständig.');
      }
      return clock.elapsedMicroseconds.clamp(1, 1 << 52);
    }

    final times = [for (var i = 0; i < 3; i++) await measure(false)]..sort();
    return NetworkMeasurement(
      times[1] / 1000,
      (times.last - times.first) / 1000,
      512 * 1024 * 8 / await measure(true),
    );
  }

  Future<bool> ping({String? status}) async {
    try {
      accessDenied = false;
      final info = await _getBounded(
        '/v1/capabilities?hint=1',
        maxBytes: 64 * 1024,
        deviceStatus: status,
        deadline: const Duration(seconds: 6),
      );
      changeHint = info['change_hint'] as String?;
      final capabilities = info['capabilities'];
      supportsLiveChanges =
          capabilities is List && capabilities.contains('live_changes');
      _supportsPublicationManifests =
          capabilities is List &&
          capabilities.contains('publication_manifests');
      return true;
    } on Object {
      return false;
    }
  }

  Future<List<RemoteLibrary>> libraries() async {
    final decoded = await _get('/v1/libraries');
    final entries = decoded['libraries'];
    if (entries is! List) return const [];
    return [
      for (final entry in entries)
        if (entry is Map)
          RemoteLibrary(
            id: '${entry['id'] ?? ''}',
            name: '${entry['name'] ?? 'Bibliothek'}',
            workCount: entry['work_count'] is num
                ? (entry['work_count'] as num).round()
                : 0,
          ),
    ];
  }

  Future<List<RemoteWork>> works(String libraryId) async {
    final decoded = await _get('/v1/libraries/$libraryId/works');
    final entries = decoded['works'];
    if (entries is! List) return const [];
    return [
      for (final entry in entries)
        if (entry is Map) _workFrom(entry),
    ];
  }

  static RemoteWork _workFrom(Map<Object?, Object?> entry) => RemoteWork(
    id: '${entry['id'] ?? ''}',
    kind: '${entry['kind'] ?? ''}',
    title: '${entry['title'] ?? ''}',
    subtitle: '${entry['subtitle'] ?? ''}',
    authors: [
      if (entry['authors'] is List)
        for (final author in entry['authors'] as List) '$author',
    ],
    series: entry['series'] is String ? entry['series'] as String : null,
    fileCount: entry['file_count'] is num
        ? (entry['file_count'] as num).round()
        : 0,
    hasCover: entry['has_cover'] == true,
    tags: [
      if (entry['tags'] is List)
        for (final tag in entry['tags'] as List) '$tag',
    ],
  );

  Map<String, ({String? position, String? marks})>? remoteSignatures;
  bool supportsBatch = false;
  Future<Set<String>> worksWorthSyncing(
    String libraryId, {
    Map<String, ({String? position, String? marks})>? known,
  }) async {
    final digest = known == null ? null : syncIndexDigest(known);
    remoteSignatures = null;
    supportsBatch = false;
    final decoded = await _get(
      '/v1/libraries/$libraryId/sync-index',
      query: {'detail': '1', 'known': ?digest},
    );
    if (known != null &&
        decoded['library_id'] == libraryId &&
        decoded['unchanged'] == digest) {
      remoteSignatures = known;
      supportsBatch = decoded['batch'] == true;
      return known.keys.toSet();
    }
    final works = decoded['works'];
    if (works is! List || works.any((id) => id is! String)) {
      throw const FundusRemoteException('Unvollständiger Abgleichsindex.');
    }
    final ids = works.cast<String>().toSet();
    if (decoded['signatures'] case final Map signatures) {
      final values = <String, ({String? position, String? marks})>{};
      for (final id in ids) {
        final row = signatures[id];
        if (row is! List ||
            row.length != 2 ||
            (row.first == null && row.last == null)) {
          throw const FundusRemoteException(
            'Unvollständige Versionsinformationen.',
          );
        }
        values[id] = (
          position: row.first as String?,
          marks: row.last as String?,
        );
      }
      remoteSignatures = values;
      supportsBatch = decoded['batch'] == true;
    }
    return ids;
  }

  /// Legacy peers ignore the revision parameter and return a timestamp list.
  Future<
    ({
      int? next,
      int? nextMarks,
      List<String> marks,
      Map<String, RemoteAnnotations> annotations,
      String? epoch,
      bool more,
      List<({String workId, DateTime updatedAt, RemoteProgress? progress})>
      changes,
    })
  >
  progressPage(
    String libraryId,
    int after, {
    String? epoch,
    int afterMarks = 0,
  }) async {
    final response = await _get(
      '/v1/libraries/$libraryId/progress',
      query: {
        'after_revision': '$after',
        'after_marks': '$afterMarks',
        'inline': '1',
        'epoch': ?epoch,
      },
    );
    final rows = response['changed'];
    final next = response['next_revision'];
    final current = response['epoch'] as String?;
    final raw = response['changed_marks'] ?? const [];
    final marks = response['next_marks'];
    if (raw is! List ||
        raw.length > 25 ||
        raw.any((id) => id is! String || !FundusId.isSafe(id)) ||
        (marks != null &&
            (marks is! int ||
                marks < 0 ||
                (current == epoch && marks < afterMarks)))) {
      throw const FundusRemoteException('Ungültige Seite mit Anmerkungen.');
    }
    if (rows is! List ||
        (next != null &&
            (next is! int || next < 0 || (current == epoch && next < after)))) {
      throw const FundusRemoteException('Ungültige Fortschrittsseite.');
    }
    final changes =
        <({String workId, DateTime updatedAt, RemoteProgress? progress})>[];
    for (final row in rows) {
      if (row is! Map ||
          row['work_id'] is! String ||
          !FundusId.isSafe(row['work_id'] as String)) {
        throw const FundusRemoteException('Ungültiger Fortschritt.');
      }
      final date = DateTime.tryParse('${row['updated_at']}');
      final value = row['progress'];
      final progress = value is Map
          ? RemoteProgress.fromJson(Map<String, Object?>.from(value))
          : null;
      if (date == null ||
          (progress != null && progress.workId != row['work_id'])) {
        throw const FundusRemoteException(
          'Ungültige Zuordnung des Fortschritts.',
        );
      }
      changes.add((
        workId: row['work_id'] as String,
        updatedAt: date.toUtc(),
        progress: progress,
      ));
    }
    return (
      next: next as int?,
      nextMarks: marks as int?,
      marks: raw.cast<String>(),
      annotations: {
        if (response['annotations'] case final Map values)
          for (final id in raw.cast<String>())
            if (values[id] case final Map item)
              id: RemoteAnnotations.fromJson(Map<String, Object?>.from(item)),
      },
      epoch: current,
      more: response['more'] == true,
      changes: changes,
    );
  }

  /// Welche Werke drüben seit [since] einen neuen Stand haben.
  ///
  /// Die eine Frage vor dem Abgleich: danach wird nur das nachgeholt, was
  /// sich bewegt hat, statt jedes Werk einzeln zu erfragen.
  Future<List<({String workId, DateTime updatedAt})>> progressChangedSince(
    String libraryId, {
    DateTime? since,
  }) async {
    final decoded = await _get(
      '/v1/libraries/$libraryId/progress',
      query: since == null
          ? const {}
          : {'since': since.toUtc().toIso8601String()},
    );
    final changed = decoded['changed'];
    if (changed is! List) return const [];
    return [
      for (final entry in changed)
        if (entry is Map && entry['work_id'] is String)
          (
            workId: entry['work_id'] as String,
            updatedAt:
                DateTime.tryParse('${entry['updated_at'] ?? ''}')?.toUtc() ??
                DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
          ),
    ];
  }

  Future<RemoteProgress?> progress(String libraryId, String workId) async {
    final decoded = await _get('/v1/libraries/$libraryId/progress/$workId');
    final progress = decoded['progress'];
    if (progress is! Map) return null;
    return RemoteProgress.fromJson(Map<String, Object?>.from(progress));
  }

  /// All remembered device positions for the work, newest first.
  ///
  /// The single `/progress` resource is intentionally still the compatibility
  /// value used for conflict resolution. The device view needs the journal so
  /// a Mac, phone and tablet can be shown side by side instead of one silently
  /// replacing the other.
  Future<List<RemoteProgress>> progressRevisions(
    String libraryId,
    String workId,
  ) async {
    final decoded = await _get(
      '/v1/libraries/$libraryId/progress/$workId/revisions',
    );
    final revisions = decoded['revisions'];
    if (revisions is! List) return const [];
    final result = <RemoteProgress>[];
    for (final value in revisions) {
      if (value is! Map) continue;
      final progress = RemoteProgress.fromJson(
        Map<String, Object?>.from(value),
      );
      if (progress.checkpoint) result.add(progress);
    }
    return result;
  }

  Future<Map<String, RemoteProgress>> sendNewProgress(
    String libraryId,
    List<LibraryPlaybackProgress> rows,
    String deviceId,
    String deviceName,
  ) async {
    final items = [
      for (final row in rows)
        {
          'work_id': row.workId,
          'file_id': row.fileId,
          'position': row.position.toJson(),
          'device_id': deviceId,
          'device_name': deviceName,
          'updated_at': row.updatedAt.millisecondsSinceEpoch,
          'operation_id': row.operationId ?? FundusId.generate(),
          'finished': row.finished,
          'checkpoint': row.checkpoint,
          'expected_revision': 0,
        },
    ];
    if (utf8.encode(jsonEncode(items)).length > 250 * 1024) {
      if (rows.length == 1) return {};
      final mid = rows.length ~/ 2;
      return {
        ...await sendNewProgress(
          libraryId,
          rows.sublist(0, mid),
          deviceId,
          deviceName,
        ),
        ...await sendNewProgress(
          libraryId,
          rows.sublist(mid),
          deviceId,
          deviceName,
        ),
      };
    }
    final response = await _post(
      '/v1/libraries/$libraryId/progress',
      body: {'items': items},
    );
    final results = response['results'];
    if (results is! Map) {
      throw const FundusRemoteException('Empfangsbestätigung fehlt.');
    }
    final accepted = <String, RemoteProgress>{};
    for (final row in rows) {
      final receipt = results[row.workId];
      if (receipt is Map &&
          receipt['status'] == 200 &&
          receipt['result'] is Map) {
        final saved = RemoteProgress.fromJson(
          Map<String, Object?>.from(receipt['result'] as Map),
        );
        if (saved.workId == row.workId && saved.revision > 0) {
          accepted[row.workId] = saved;
        }
      }
    }
    return accepted;
  }

  Future<RemoteProgress?> saveProgress({
    required String libraryId,
    required String workId,
    required String fileId,
    required MediaPosition position,
    required bool finished,
    required String deviceId,
    String deviceName = '',
    String? operationId,
    DateTime? updatedAt,
    bool checkpoint = false,
    bool confirmCheckpoint = false,
    int? expectedRevision,
  }) async {
    final decoded = await _put(
      '/v1/libraries/$libraryId/progress/$workId',
      body: {
        'file_id': fileId,
        'position': position.toJson(),
        'finished': finished,
        'device_id': deviceId,
        if (deviceName.trim().isNotEmpty) 'device_name': deviceName.trim(),
        // Wann der Stand entstanden ist, nicht wann er ankam. Eine
        // Gegenstelle, die das nicht kennt, ignoriert das Feld.
        if (updatedAt != null)
          'updated_at': updatedAt.toUtc().millisecondsSinceEpoch,
        // Die Gegenstelle verlangt einen Schlüssel je Schreibvorgang: derselbe
        // Stand zweimal gesendet soll einmal zählen, nicht zweimal in der
        // Historie stehen.
        'operation_id': operationId ?? FundusId.generate(),
        'expected_revision': ?expectedRevision,
        'checkpoint': checkpoint,
        if (confirmCheckpoint) 'confirm_checkpoint': true,
      },
    );
    return RemoteProgress.fromJson(decoded);
  }

  Future<RemoteAnnotations> annotations(String libraryId, String workId) async {
    final decoded = await _get('/v1/libraries/$libraryId/annotations/$workId');
    return RemoteAnnotations.fromJson(decoded);
  }

  Future<void> removeMark(
    String libraryId,
    String workId,
    String id,
    String version,
  ) async {
    final result = await _post(
      '/v1/libraries/$libraryId/annotations/$workId/removed',
      body: {'id': id, 'version': version},
    );
    if (result['removed'] != id || result['version'] != version) {
      throw const FundusRemoteException(
        'Löschung nicht bestätigt.',
        statusCode: 409,
      );
    }
  }

  Future<void> saveBookmark({
    required String libraryId,
    required String workId,
    required String fileId,
    String? id,
    DateTime? createdAt,
    required MediaPosition position,
    String? label,
    String? note,
  }) => _post(
    '/v1/libraries/$libraryId/annotations/$workId/bookmarks',
    body: {
      'file_id': fileId,
      'mark_id': ?id,
      'created_at': ?createdAt?.toUtc().toIso8601String(),
      'position': position.toJson(),
      'label': ?label,
      'note': ?note,
    },
  );

  Future<void> saveHighlight({
    required String libraryId,
    required String workId,
    required String fileId,
    String? id,
    DateTime? createdAt,
    required MediaPosition position,
    required String quote,
    String color = '#FFF176',
    String? note,
  }) => _post(
    '/v1/libraries/$libraryId/annotations/$workId/highlights',
    body: {
      'file_id': fileId,
      'mark_id': ?id,
      'created_at': ?createdAt?.toUtc().toIso8601String(),
      'position': position.toJson(),
      'quote': quote,
      'color': color,
      'note': ?note,
    },
  );

  Future<void> saveTags({
    required String libraryId,
    required String workId,
    required List<String> tags,
  }) => _put(
    '/v1/libraries/$libraryId/annotations/$workId/tags',
    body: {'tags': tags},
  );

  Future<void> saveNote({
    required String libraryId,
    required String workId,
    required LibraryNote note,
  }) => _post(
    '/v1/libraries/$libraryId/annotations/$workId/notes',
    body: {
      'id': note.id,
      'markdown': note.markdown,
      'created_at': note.createdAt.toUtc().toIso8601String(),
    },
  );

  Future<void> saveRating({
    required String libraryId,
    required String workId,
    String? fileId,
    required int value,
    DateTime? updatedAt,
  }) async {
    final response = await _put(
      '/v1/libraries/$libraryId/annotations/$workId/rating',
      body: {
        'file_id': ?fileId,
        'value': value,
        'updated_at': ?updatedAt?.toUtc().toIso8601String(),
      },
    );
    _confirmRating(response, fileId, value, updatedAt);
  }

  Future<void> deleteRating({
    required String libraryId,
    required String workId,
    String? fileId,
    DateTime? updatedAt,
  }) async {
    final response = await _delete(
      Uri(
        path: '/v1/libraries/$libraryId/annotations/$workId/rating',
        queryParameters: <String, String>{
          'file_id': ?fileId,
          'updated_at': ?updatedAt?.toUtc().toIso8601String(),
        },
      ).toString(),
    );
    _confirmRating(response, fileId, 0, updatedAt);
  }

  void _confirmRating(
    Map<String, Object?> response,
    String? fileId,
    int value,
    DateTime? stamp,
  ) {
    final actual = RemoteAnnotations.fromJson(
      response,
    ).ratings.where((rating) => rating.fileId == fileId).firstOrNull;
    if (actual == null ||
        actual.value != value ||
        (stamp != null &&
            actual.updatedAt?.millisecondsSinceEpoch !=
                stamp.millisecondsSinceEpoch)) {
      throw const FundusRemoteException(
        'Bewertung hat sich auf dem anderen Gerät geändert.',
        statusCode: 409,
      );
    }
  }

  /// Die Listen der anderen Seite.
  ///
  /// Eine Liste ist keine Ansicht, sondern etwas, das jemand gemacht hat —
  /// sie gehört der Bibliothek und nicht dem Gerät, auf dem sie entstand.
  /// Deshalb reist sie mit.
  Future<List<LibraryPlaylist>> playlists(String libraryId) async {
    final decoded = await _get('/v1/libraries/$libraryId/playlists');
    final rows = decoded['playlists'];
    if (rows is! List) return const [];
    return [
      for (final row in rows)
        if (row is Map<String, Object?>) playlistFromJson(row),
    ];
  }

  /// Legt drüben eine Liste an, die es hier schon gibt — mit derselben
  /// Kennung, damit beide Seiten danach von derselben Liste sprechen.
  Future<LibraryPlaylist> createPlaylist(
    String libraryId,
    LibraryPlaylist playlist,
  ) async {
    final decoded = await _post(
      '/v1/libraries/$libraryId/playlists',
      body: {'id': playlist.id, ..._playlistBody(playlist)},
    );
    return playlistFromJson(decoded);
  }

  /// Schreibt eine Liste drüben fort. [expectedRevision] ist die Fassung, von
  /// der diese Seite ausgeht; stimmt sie nicht, hat jemand anders zuerst
  /// geschrieben und die Gegenstelle sagt das mit 409.
  Future<LibraryPlaylist> updatePlaylist(
    String libraryId,
    LibraryPlaylist playlist, {
    required int expectedRevision,
  }) async {
    final decoded = await _put(
      '/v1/libraries/$libraryId/playlists/${playlist.id}',
      body: {'expected_revision': expectedRevision, ..._playlistBody(playlist)},
    );
    return playlistFromJson(decoded);
  }

  static Map<String, Object?> _playlistBody(LibraryPlaylist playlist) => {
    'name': playlist.name,
    'media_type': ?playlist.mediaType,
    'items': [
      for (final entry in playlist.entries)
        {'work_id': entry.workId, 'file_id': ?entry.fileId},
    ],
  };

  /// Liest eine Liste, wie der Server sie schreibt.
  static LibraryPlaylist playlistFromJson(Map<String, Object?> json) {
    final kindName = json['kind'];
    return LibraryPlaylist(
      id: json['id'] as String,
      name: json['name'] as String,
      kind: LibraryPlaylistKind.values.firstWhere(
        (kind) => kind.name == kindName,
        orElse: () => LibraryPlaylistKind.manual,
      ),
      mediaType: json['media_type'] as String?,
      entries: _entries(json),
      revision: (json['revision'] as num?)?.round() ?? 1,
      createdAt: _time(json['created_at']),
      updatedAt: _time(json['updated_at']),
    );
  }

  /// Die Zeilen einer Liste. `items` ist die genauere Angabe — eine Zeile
  /// darf eine einzelne Datei meinen; eine ältere Gegenstelle schickt nur
  /// `work_ids`, und dann sind es eben ganze Werke.
  static List<PlaylistEntry> _entries(Map<String, Object?> json) {
    final items = json['items'];
    if (items is List) {
      return [
        for (final item in items)
          if (item is Map && item['work_id'] is String)
            PlaylistEntry(
              item['work_id'] as String,
              fileId: item['file_id'] as String?,
            ),
      ];
    }
    final workIds = json['work_ids'];
    if (workIds is! List) return const [];
    return [
      for (final workId in workIds)
        if (workId is String) PlaylistEntry(workId),
    ];
  }

  static DateTime _time(Object? value) => value is String
      ? (DateTime.tryParse(value)?.toUtc() ?? DateTime.now().toUtc())
      : DateTime.now().toUtc();

  /// Löscht eine Liste drüben.
  Future<void> deletePlaylist(String libraryId, String playlistId) async {
    await _delete('/v1/libraries/$libraryId/playlists/$playlistId');
  }

  /// The whole catalogue, works and their files, in one answer.
  ///
  /// This is what a mirror reads. The alternative — the works list, then one
  /// request per work for its files — is a thousand round trips over the very
  /// network the mirror exists to stop depending on.
  Future<List<RemoteWorkRecord>> catalogue(
    String libraryId, {
    Iterable<String>? ids,
    Map<String, String>? receivedHashes,
  }) async {
    // Derive markers from exactly the records installed, even on legacy peers.
    for (var attempt = 0; attempt < 3; attempt++) {
      final records = <RemoteWorkRecord>[];
      final hashes = <String, String>{};
      final seen = <String>{};
      String? cursor;
      String? snapshot;
      bool changed = false;
      do {
        final query = ids != null
            ? '?ids=${ids.join(',')}'
            : '?cursor=${cursor ?? '0'}';
        final decoded = await _get('/v1/libraries/$libraryId/catalogue$query');
        final revision = decoded['snapshot'];
        if (cursor != null && revision != snapshot) {
          changed = true;
          break;
        }
        snapshot = revision as String?;
        final entries = decoded['works'];
        if (entries is! List) {
          throw const FundusRemoteException('Katalog ist unvollständig.');
        }
        for (final row in entries) {
          if (row is! Map) {
            throw const FundusRemoteException('Ungültiger Katalogeintrag.');
          }
          final record = _recordFrom(Map<String, Object?>.from(row));
          if (hashes.containsKey(record.id)) {
            throw const FundusRemoteException('Doppelter Katalogeintrag.');
          }
          records.add(record);
          hashes[record.id] = sha256
              .convert(utf8.encode(jsonEncode(row)))
              .toString()
              .substring(0, 16);
        }
        final next = decoded['next_cursor'];
        cursor = next is String && next.isNotEmpty ? next : null;
        if (cursor != null && !seen.add(cursor)) {
          throw const FundusRemoteException('Ungültige Katalogseite.');
        }
      } while (ids == null && cursor != null);
      if (changed) continue;
      receivedHashes?.addAll(hashes);
      return records;
    }
    throw const FundusRemoteException(
      'Katalog hat sich während der Übertragung geändert.',
    );
  }

  static RemoteWorkRecord _recordFrom(Map<String, Object?> value) {
    final id = '${value['id'] ?? ''}';
    if (!FundusId.isSafe(id)) {
      throw const FormatException(
        'Die Gegenstelle lieferte eine ungültige Werk-ID.',
      );
    }
    final authors = value['authors'];
    final files = value['files'];
    return RemoteWorkRecord(
      id: id,
      kind: '${value['kind'] ?? 'document'}',
      title: '${value['title'] ?? 'Ohne Titel'}',
      author: authors is List && authors.isNotEmpty ? '${authors.first}' : null,
      subtitle: value['subtitle'] is String
          ? value['subtitle'] as String
          : null,
      series: value['series'] is String ? value['series'] as String : null,
      seriesSequence: (value['series_sequence'] as num?)?.toDouble(),
      hasCover: value['has_cover'] == true,
      properties: value['properties'] is List
          ? (value['properties'] as List).cast<Object?>()
          : const [],
      tags: [
        if (value['tags'] case final List tags)
          for (final tag in tags) '$tag',
      ],
      metadata: {
        for (final key in [
          'authors',
          'alternate_titles',
          'external_ids',
          'publication_status',
          'personal_status',
          'content_style',
        ])
          if (value[key] != null) key: value[key],
        if (value['language'] != null) 'language': value['language'],
        if (value['description'] != null) 'description': value['description'],
        if (value['publisher'] != null) 'publisher': value['publisher'],
        if (value['published_year'] != null)
          'published_year': value['published_year'],
        if (value['content_sensitivity'] != null)
          'content_sensitivity': value['content_sensitivity'],
        if (value['content_style'] != null)
          'content_style': value['content_style'],
        if (value['genres'] case final List genres)
          'genres': [for (final genre in genres) '$genre'],
        if (value['narrators'] case final List narrators)
          if (narrators.isNotEmpty)
            'narrators': [for (final name in narrators) '$name'],
      },
      files: [
        if (files is List)
          for (var index = 0; index < files.length; index++)
            if (files[index] case final Map file)
              _fileFrom(Map<String, Object?>.from(file), index),
      ],
    );
  }

  /// More than any real release carries; a catalogue is no place for a list
  /// that grows without end.
  static const _maxSubtitlesPerFile = 64;

  static RemoteFileRecord _fileFrom(
    Map<String, Object?> value,
    int fallback, {
    bool nested = false,
  }) {
    final id = '${value['id'] ?? ''}';
    if (!FundusId.isSafe(id)) {
      throw const FormatException(
        'Die Gegenstelle lieferte eine ungültige Datei-ID.',
      );
    }
    final filename = '${value['title'] ?? ''}';
    final dot = filename.lastIndexOf('.');
    final seconds = (value['duration_seconds'] as num?)?.toDouble();
    return RemoteFileRecord(
      id: id,
      filename: filename,
      position: (value['position'] as num?)?.toInt() ?? fallback,
      extension: dot > 0 ? filename.substring(dot).toLowerCase() : '',
      durationMs: seconds == null ? null : (seconds * 1000).round(),
      sizeBytes: (value['size_bytes'] as num?)?.toInt() ?? 0,
      contentRevision: value['content_revision'] is String
          ? value['content_revision'] as String
          : '',
      subtitles: [
        if (value['subtitles'] case final List subtitles when !nested)
          for (final (index, subtitle)
              in subtitles.take(_maxSubtitlesPerFile).indexed)
            if (subtitle case final Map entry)
              ?_subtitleFrom(Map<String, Object?>.from(entry), index),
      ],
    );
  }

  /// A subtitle that does not look like one is dropped, not trusted.
  static RemoteFileRecord? _subtitleFrom(
    Map<String, Object?> value,
    int index,
  ) {
    final record = _fileFrom(value, index, nested: true);
    final format = record.extension.replaceFirst('.', '');
    return subtitleExtensions.contains(format) ? record : null;
  }

  /// What the player of that machine is doing, for a remote control.
  Future<RemotePlayerState> remotePlayerState() async =>
      RemotePlayerState.fromJson(await _get('/v1/remote/state'));

  /// Starts a work over there, where it was left.
  Future<void> remotePlay({
    required String libraryId,
    required String workId,
  }) => _post(
    '/v1/remote/commands',
    body: {'action': 'play_work', 'library_id': libraryId, 'work_id': workId},
  );

  /// `pause`, `resume`, `seek`, `skip_forward`, `skip_backward`, `next`,
  /// `previous` or `stop`.
  Future<void> remoteCommand(String action, {Duration? position}) => _post(
    '/v1/remote/commands',
    body: {
      'action': action,
      if (position != null) 'position_seconds': position.inMilliseconds / 1000,
    },
  );

  /// Small structural metadata for explicitly followed publications. Never
  /// downloads the book body and never trusts a manifest for another revision.
  Future<PublicationManifest?> publicationManifest(
    String libraryId,
    String fileId,
  ) async {
    try {
      final decoded = await _getBounded(
        '/v1/libraries/$libraryId/files/$fileId/publication-manifest',
        maxBytes: PublicationManifest.maxBytes + 1024,
      );
      return PublicationManifest.fromJson(decoded['manifest']);
    } on FundusRemoteException catch (error) {
      // Older servers and unreadable EPUBs retain honest file-level notices.
      if (error.statusCode == 404 || error.statusCode == 422) return null;
      rethrow;
    }
  }

  /// What the other side holds, as „this work, in this state".
  ///
  /// Thirty-odd bytes per work rather than the record itself, which is what
  /// makes asking „what changed?" cheap enough to ask every time.
  Future<Map<String, String>> catalogueIndex(
    String libraryId, {
    Map<String, String>? preview,
  }) async {
    final decoded = await _get(
      '/v1/libraries/$libraryId/catalogue/index',
      query: preview == null ? const {} : const {'preview': '1'},
    );
    final works = decoded['works'];
    if (works is! List) return const {};
    if (preview != null) {
      for (final entry in works) {
        if (entry is Map && entry['id'] is String && entry['title'] is String) {
          preview[entry['id'] as String] = entry['title'] as String;
        }
      }
    }
    return {
      for (final entry in works)
        if (entry is Map && entry['id'] is String)
          entry['id'] as String: '${entry['hash'] ?? ''}',
    };
  }

  /// The pages of a comic volume, without fetching the volume.
  ///
  /// The other side opens the archive and lists what is in it; a page then
  /// arrives on its own. That is the difference between waiting for one page
  /// and waiting for a hundred and fifty megabytes.
  Future<List<ComicPageRecord>> comicPages(
    String libraryId,
    String fileId,
  ) async {
    final decoded = await _get(
      '/v1/libraries/$libraryId/files/$fileId/comic/pages',
    );
    final pages = decoded['pages'];
    if (pages is! List) return const [];
    return [
      for (final entry in pages)
        if (entry is Map)
          ComicPageRecord(
            id: '${entry['id'] ?? ''}',
            name: '${entry['name'] ?? ''}',
            size: (entry['size'] as num?)?.toInt() ?? 0,
          ),
    ];
  }

  Future<Uint8List> comicPage(String libraryId, String fileId, int index) =>
      getBytes('/v1/libraries/$libraryId/files/$fileId/comic/pages/$index');

  /// Where a work's cover can be fetched, for the catalogue mirror.
  Uri coverUri(String libraryId, String workId) =>
      baseUri.resolve('/v1/libraries/$libraryId/works/$workId/cover');

  /// Fetches raw bytes — a cover, a page, a file.
  Future<Uint8List> getBytes(String path) async {
    final http.Response response;
    try {
      response = await _http
          .get(baseUri.resolve(path), headers: _headers)
          .timeout(timeout);
    } on Object catch (error) {
      throw _unreachable(error);
    }
    if (response.statusCode >= 400) {
      throw FundusRemoteException(
        _messageFor('', response.statusCode),
        statusCode: response.statusCode,
      );
    }
    return response.bodyBytes;
  }

  Future<Map<String, Object?>> _get(
    String path, {
    Map<String, String> query = const {},
  }) async {
    final uri = query.isEmpty
        ? baseUri.resolve(path)
        : baseUri.resolve(path).replace(queryParameters: query);
    // A sleeping network share or a just-woken server can answer one request
    // with 5xx while recovering. GETs are safe to repeat and a short bounded
    // retry avoids forcing the user to restart the app or re-pair the device.
    for (var attempt = 0; attempt < 3; attempt++) {
      final http.Response response;
      try {
        response = await _http.get(uri, headers: _headers).timeout(timeout);
      } on Object catch (error) {
        if (attempt == 2) throw _unreachable(error);
        await Future<void>.delayed(Duration(milliseconds: 250 * (attempt + 1)));
        continue;
      }
      if (response.statusCode >= 500 && attempt < 2) {
        await Future<void>.delayed(Duration(milliseconds: 250 * (attempt + 1)));
        continue;
      }
      return _checked(response);
    }
    throw const FundusRemoteException('Die Gegenstelle antwortet nicht.');
  }

  Future<Map<String, Object?>> _getBounded(
    String path, {
    required int maxBytes,
    String? deviceStatus,
    Duration? deadline,
  }) async {
    final limit = deadline ?? timeout;
    try {
      final request = http.Request('GET', baseUri.resolve(path))
        ..followRedirects = false
        ..headers.addAll({
          ..._headers,
          'accept-encoding': 'identity',
          'x-fundus-status': ?deviceStatus,
        });
      final response = await _http.send(request).timeout(limit);
      if ((response.contentLength ?? 0) > maxBytes) {
        await response.stream.listen((_) {}).cancel();
        throw const FundusRemoteException(
          'Die Antwort überschreitet die Größenbegrenzung.',
          statusCode: 413,
        );
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.stream.timeout(limit)) {
        if (bytes.length + chunk.length > maxBytes) {
          throw const FundusRemoteException(
            'Die Antwort überschreitet die Größenbegrenzung.',
            statusCode: 413,
          );
        }
        bytes.add(chunk);
      }
      return _checked(
        http.Response.bytes(
          bytes.takeBytes(),
          response.statusCode,
          headers: response.headers,
        ),
      );
    } on FundusRemoteException {
      rethrow;
    } on Object catch (error) {
      throw _unreachable(error);
    }
  }

  Future<Map<String, Object?>> _put(
    String path, {
    required Map<String, Object?> body,
  }) async {
    final http.Response response;
    try {
      response = await _http
          .put(
            baseUri.resolve(path),
            headers: {..._headers, 'content-type': 'application/json'},
            body: jsonEncode(body),
          )
          .timeout(timeout);
    } on Object catch (error) {
      throw _unreachable(error);
    }
    return _checked(response);
  }

  Future<Map<String, Object?>> _post(
    String path, {
    required Map<String, Object?> body,
  }) async {
    final http.Response response;
    try {
      response = await _http
          .post(
            baseUri.resolve(path),
            headers: {..._headers, 'content-type': 'application/json'},
            body: jsonEncode(body),
          )
          .timeout(timeout);
    } on Object catch (error) {
      throw _unreachable(error);
    }
    return _checked(response);
  }

  Future<Map<String, Object?>> _delete(String path) async {
    final http.Response response;
    try {
      response = await _http
          .delete(baseUri.resolve(path), headers: _headers)
          .timeout(timeout);
    } on Object catch (error) {
      throw _unreachable(error);
    }
    return _checked(response);
  }

  Map<String, String> get _headers => {'authorization': 'Bearer $token'};

  /// Turns a transport failure into something worth reading.
  ///
  /// A refused handshake is the interesting one: it means the certificate is
  /// not the one the pairing code named. That is either a device that has
  /// been reinstalled since — new key, new certificate — or something else
  /// answering in its place, and the two are worth telling apart from "the
  /// other side is switched off".
  static FundusRemoteException _unreachable(Object error) {
    if (error is HandshakeException ||
        (error is http.ClientException &&
            error.message.contains('CERTIFICATE_VERIFY_FAILED'))) {
      return const FundusRemoteException(
        'Das Zertifikat der Gegenstelle passt nicht zum Kopplungscode. '
        'Wenn dort neu installiert wurde, braucht es eine neue Kopplung.',
      );
    }
    return FundusRemoteException('Die Gegenstelle antwortet nicht: $error');
  }

  static Map<String, Object?> _decode(http.Response response) {
    final Object? decoded;
    try {
      decoded = response.body.isEmpty ? null : jsonDecode(response.body);
    } on FormatException {
      throw FundusRemoteException(
        'Die Gegenstelle hat etwas geantwortet, das kein JSON ist.',
        statusCode: response.statusCode,
      );
    }
    if (response.statusCode >= 400) {
      final code = decoded is Map ? '${decoded['error'] ?? ''}' : '';
      throw FundusRemoteException(
        _messageFor(code, response.statusCode),
        statusCode: response.statusCode,
      );
    }
    return decoded is Map
        ? Map<String, Object?>.from(decoded)
        : const <String, Object?>{};
  }

  static String _messageFor(String code, int status) => switch (code) {
    'pairing_unavailable' =>
      'Das andere Gerät bietet gerade keine Kopplung an.',
    'invalid_pairing_code' => 'Code oder PIN stimmen nicht.',
    'pairing_expired' => 'Der Kopplungscode ist abgelaufen.',
    'pairing_locked' =>
      'Zu viele Fehlversuche. Lass dir einen neuen Code zeigen.',
    'unauthorized' =>
      'Diese Verbindung gilt nicht mehr. Das andere Gerät hat sie vermutlich '
          'entkoppelt.',
    'library_not_found' => 'Diese Bibliothek gibt es dort nicht mehr.',
    'work_not_found' => 'Dieses Werk gibt es dort nicht mehr.',
    'progress_changed' =>
      'Auf der Gegenstelle wurde inzwischen ein anderer Stand gespeichert. Beide Stände bleiben erhalten.',
    'mark_changed' =>
      'Eine Marke wurde gleichzeitig bearbeitet. Bitte erneut vergleichen.',
    _ => 'Die Gegenstelle hat mit $status geantwortet.',
  };

  void close() => _http.close();
}

/// A reading position as the other side keeps it.
final class RemoteProgress {
  const RemoteProgress({
    required this.workId,
    required this.position,
    required this.finished,
    required this.revision,
    required this.updatedAt,
    this.fileId,
    this.deviceId = '',
    this.deviceName = '',
    this.checkpoint = false,
    this.checkpointPersisted = false,
  });

  factory RemoteProgress.fromJson(Map<String, Object?> value) {
    final encoded = value['position'];
    return RemoteProgress(
      workId: '${value['work_id'] ?? ''}',
      fileId: value['file_id'] is String ? value['file_id'] as String : null,
      position: encoded is Map
          ? MediaPosition.fromJson(Map<String, Object?>.from(encoded))
          : const MediaPosition(kind: MediaPositionKind.time, numericValue: 0),
      finished: value['finished'] == true,
      revision: value['revision'] is num
          ? (value['revision'] as num).round()
          : 0,
      updatedAt:
          DateTime.tryParse(
            '${value['updated_at'] ?? value['created_at'] ?? ''}',
          )?.toUtc() ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      deviceId: '${value['device_id'] ?? ''}',
      deviceName: '${value['device_name'] ?? ''}',
      checkpoint: value['checkpoint'] == true,
      checkpointPersisted: value['checkpoint_persisted'] == true,
    );
  }

  final String workId;
  final String? fileId;
  final MediaPosition position;
  final bool finished;
  final int revision;
  final DateTime updatedAt;
  final String deviceId;
  final String deviceName;
  final bool checkpoint;
  final bool checkpointPersisted;
}

/// The marks and notes the other side keeps for a work.
final class RemoteAnnotations {
  const RemoteAnnotations({
    this.tags = const [],
    this.bookmarks = const [],
    this.highlights = const [],
    this.ratings = const [],
    this.notes = const [],
    this.supportsNoteIds = false,
    this.supportsDeletions = false,
    this.deletedMarks = const {},
    this.supportsMarkIds = false,
  });

  factory RemoteAnnotations.fromJson(Map<String, Object?> value) {
    List<Map<String, Object?>> listOf(String key) => [
      if (value[key] is List)
        for (final entry in value[key]! as List)
          if (entry is Map) Map<String, Object?>.from(entry),
    ];
    return RemoteAnnotations(
      tags: [
        if (value['tags'] is List)
          for (final tag in value['tags']! as List) '$tag',
      ],
      bookmarks: [
        for (final entry in listOf('bookmarks')) RemoteMark.fromJson(entry),
      ],
      highlights: [
        for (final entry in listOf('highlights')) RemoteMark.fromJson(entry),
      ],
      supportsNoteIds: value['note_ids'] == true,
      supportsMarkIds: value['deleted_marks'] is Map,
      deletedMarks: Map<String, String>.from(
        value['deleted_marks'] as Map? ?? const {},
      ),
      supportsDeletions: value.containsKey('rating_deletions'),
      notes: [
        for (final entry in listOf('notes'))
          if (entry['id'] is String && entry['markdown'] is String)
            if (DateTime.tryParse('${entry['created_at']}')
                case final DateTime date)
              LibraryNote(
                id: entry['id'] as String,
                markdown: entry['markdown'] as String,
                createdAt: date,
              ),
      ],
      ratings: [
        for (final entry in listOf('ratings')) RemoteRating.fromJson(entry),
        for (final entry in listOf('rating_deletions'))
          RemoteRating.fromJson(entry),
      ],
    );
  }

  final List<String> tags;
  final List<RemoteMark> bookmarks;
  final List<RemoteMark> highlights;
  final List<RemoteRating> ratings;
  final List<LibraryNote> notes;
  final bool supportsNoteIds;
  final bool supportsMarkIds;
  final Map<String, String> deletedMarks;
  final bool supportsDeletions;
}

final class RemoteRating {
  const RemoteRating({
    required this.fileId,
    required this.value,
    this.updatedAt,
  });

  factory RemoteRating.fromJson(Map<String, Object?> value) => RemoteRating(
    fileId: value['file_id'] is String ? value['file_id'] as String : null,
    value: (value['value'] as num?)?.toInt() ?? 0,
    updatedAt: DateTime.tryParse('${value['updated_at'] ?? ''}')?.toUtc(),
  );

  final String? fileId;
  final int value;
  final DateTime? updatedAt;
}

/// A bookmark or a highlight — the same shape either way.
final class RemoteMark {
  const RemoteMark({
    required this.id,
    required this.position,
    this.fileId,
    this.label,
    this.note,
    this.quote,
    this.color,
    this.createdAt,
  });

  factory RemoteMark.fromJson(Map<String, Object?> value) {
    final encoded = value['position'];
    return RemoteMark(
      id: '${value['id'] ?? ''}',
      fileId: value['file_id'] is String ? value['file_id'] as String : null,
      position: encoded is Map
          ? MediaPosition.fromJson(Map<String, Object?>.from(encoded))
          : const MediaPosition(kind: MediaPositionKind.time, numericValue: 0),
      label: value['label'] is String ? value['label'] as String : null,
      note: value['note'] is String ? value['note'] as String : null,
      quote: value['quote'] is String ? value['quote'] as String : null,
      color: value['color'] is String ? value['color'] as String : null,
      createdAt: DateTime.tryParse('${value['created_at'] ?? ''}')?.toUtc(),
    );
  }

  final String id;
  final String? fileId;
  final MediaPosition position;
  final String? label;
  final String? note;
  final String? quote;
  final String? color;
  final DateTime? createdAt;

  /// What makes two marks the same mark across devices.
  ///
  /// Ids are handed out locally, so the same bookmark made on two devices has
  /// two ids. What it *is* — this spot in this file, with this text — is the
  /// only thing both sides agree on.
  String get fingerprint => markVersion(
    position,
    fileId,
    label: label,
    note: note,
    quote: quote,
    color: color,
  );
}

/// One page of a comic, as the other side lists it.
final class ComicPageRecord {
  const ComicPageRecord({
    required this.id,
    required this.name,
    required this.size,
  });

  final String id;
  final String name;
  final int size;
}

final class _ModelDigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

/// The player of a paired machine, as its remote control shows it.
final class RemotePlayerState {
  const RemotePlayerState({
    this.idle = true,
    this.playing = false,
    this.position = Duration.zero,
    this.duration,
    this.libraryId,
    this.workId,
    this.title,
    this.trackTitle,
    this.private = false,
  });

  factory RemotePlayerState.fromJson(Map<String, Object?> value) {
    Duration? seconds(Object? raw) => raw is num && raw.isFinite && raw >= 0
        ? Duration(milliseconds: (raw * 1000).round())
        : null;
    String? text(Object? raw) => raw is String && raw.isNotEmpty ? raw : null;
    return RemotePlayerState(
      idle: value['idle'] != false,
      playing: value['playing'] == true,
      position: seconds(value['position_seconds']) ?? Duration.zero,
      duration: seconds(value['duration_seconds']),
      libraryId: text(value['library_id']),
      workId: text(value['work_id']),
      title: text(value['title']),
      trackTitle: text(value['track_title']),
      private: value['private'] == true,
    );
  }

  final bool idle;
  final bool playing;
  final Duration position;
  final Duration? duration;
  final String? libraryId;
  final String? workId;
  final String? title;
  final String? trackTitle;

  /// Something plays that this device may not see.
  final bool private;
}
