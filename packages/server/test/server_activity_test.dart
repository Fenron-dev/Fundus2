import 'dart:async';
import 'package:fundus_server/fundus_server.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  test(
    'active streams are counted while read and released when cancelled',
    () async {
      final metrics = ServerActivity();
      final body = StreamController<List<int>>();
      final handle = metrics.observe((request) => Response.ok(body.stream));
      final response = await handle(
        Request(
          'GET',
          Uri.parse(
            'https://localhost/v1/libraries/example/files/item/content',
          ),
          context: {'fundus_device_id': 'device'},
        ),
      );
      expect(metrics.active('device'), isTrue);
      final first = Completer<void>();
      final subscription = response.read().listen((chunk) => first.complete());
      body.add([1, 2, 3]);
      await first.future;
      expect(metrics.activeTransfers, 1);
      expect(metrics.bytesServed, 3);
      final done = subscription.cancel();
      await body.close();
      await done;
      expect(metrics.activeTransfers, 0);
      final status = metrics.observe((_) => Response.ok('{}'));
      await status(
        Request(
          'GET',
          Uri.parse('https://localhost/v1/libraries/example/progress/work'),
        ),
      );
      expect(metrics.lastSyncRequest, isNotNull);
      expect(metrics.requests, 2);
    },
  );
}
