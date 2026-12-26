import 'dart:async';
import 'package:fundus_server/fundus_server.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  test(
    'client status is short lived and scoped to the authenticated device',
    () {
      final activity = ServerActivity();
      activity.report('a', '1,1234567');
      final report = activity.statusFor('a')!;
      expect(report.playing, isTrue);
      expect(report.bytes, 1234567);
      expect(activity.statusFor('b'), isNull);
      expect(
        activity.statusFor(
          'a',
          now: report.at.add(const Duration(seconds: 55)),
        ),
        isNull,
      );
      activity.report('a', '1,-1');
      expect(activity.statusFor('a'), report);
      activity.report('a', 'clear');
      expect(activity.statusFor('a'), isNull);
    },
  );
  test('concurrent transfers share one device bandwidth limit', () async {
    final activity = ServerActivity(deviceLimit: (id) => 1);
    final handle = activity.observe(
      (_) => Response.ok(List<int>.filled(65536, 1)),
    );
    final clock = Stopwatch()..start();
    await Future.wait([
      for (var i = 0; i < 2; i++)
        () async {
          final result = await handle(
            Request(
              'GET',
              Uri.parse(
                'https://localhost/v1/libraries/example/files/item/content',
              ),
              context: {'fundus_device_id': 'device'},
              headers: {'x-fundus-transfer': 'download'},
            ),
          );
          await result.read().drain<void>();
        }(),
    ]);
    expect(activity.bytesFor('device'), 131072);
    expect(clock.elapsedMilliseconds, greaterThanOrEqualTo(110));
  });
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
