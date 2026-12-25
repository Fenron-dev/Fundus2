import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fundus/media/phonon_wave.dart';
import 'package:fundus/media/playback_engine.dart';
import 'package:media_kit/media_kit.dart';

void main() {
  test(
    'normal media plays after a speech demuxer was active',
    () async {
      MediaKit.ensureInitialized();
      final root = await Directory.systemTemp.createTemp('fundus-windows-mpv-');
      final player = Player();
      final engine = MediaKitEngine(player: player, attachVideo: false);
      try {
        final tone = PhononWaveBuilder()
          ..append(Float32List.fromList(List<double>.filled(48000, 0.1)));
        final file = File('${root.path}/Film später.wav');
        await file.writeAsBytes(tone.finish());
        final native = player.platform;
        expect(native, isA<NativePlayer>());
        await (native as NativePlayer).setProperty('ao', 'null');
        await native.setProperty('demuxer', 'rawaudio');

        await engine.open(file.uri);
        expect(await native.getProperty('demuxer'), isEmpty);
        await engine.play();
        final position = await engine.positionStream
            .firstWhere((position) => position > Duration.zero)
            .timeout(const Duration(seconds: 10));
        expect(position, greaterThan(Duration.zero));
        // MPEG-4 test pattern, 24 frames at 128x72. Require actual decoded
        // frame parameters with a headless output on the Windows runner.
        await native.setProperty('vo', 'null');
        await native.setProperty('vid', 'auto');
        await engine.open(File('test/fixtures/decode.mp4').absolute.uri);
        await engine.play();
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (DateTime.now().isBefore(deadline)) {
          if (await native.getProperty('video-params/w') == '128' &&
              await native.getProperty('video-params/h') == '72' &&
              (double.tryParse(await native.getProperty('time-pos')) ?? 0) >
                  0) {
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        fail('No decoded 128 × 72 video frame after audio playback.');
      } finally {
        await engine.dispose();
        await root.delete(recursive: true);
      }
    },
    skip: !Platform.isWindows,
  );
}
