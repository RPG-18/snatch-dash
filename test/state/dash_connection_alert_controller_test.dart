import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opendash_dash_engine/opendash_dash_engine.dart';
import 'package:opendash_dash_engine/opendash_dash_engine_platform_interface.dart';
import 'package:snatch_dash/nav/voice_manager.dart';
import 'package:snatch_dash/state/dash_connection_alert_controller.dart';
import 'package:snatch_dash/state/dash_engine_state.dart';

import '../voice_test_support.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late OpendashDashEnginePlatform originalPlatform;
  late _ConnectionVoiceEngine engine;
  late VoicePreferencesDisk disk;
  late ProviderContainer container;
  late bool containerStarted;
  late bool containerDisposed;

  setUp(() async {
    originalPlatform = OpendashDashEnginePlatform.instance;
    engine = _ConnectionVoiceEngine();
    OpendashDashEnginePlatform.instance = engine;
    disk = VoicePreferencesDisk(binding)..install();
    binding.platformDispatcher.localeTestValue = const Locale('en');
    await VoiceManager.instance.initialize();
    containerStarted = false;
    containerDisposed = false;
  });

  tearDown(() async {
    if (containerStarted && !containerDisposed) container.dispose();
    await engine.dispose();
    binding.platformDispatcher.clearLocaleTestValue();
    OpendashDashEnginePlatform.instance = originalPlatform;
    disk.dispose();
  });

  Future<void> publish(
    WidgetTester tester,
    DashStage stage, {
    bool explicitDisconnect = false,
  }) async {
    if (!containerStarted) {
      // Stream callbacks retain their subscription zone. Build inside the
      // testWidgets fake clock, not setUp, so the controller's Timer does too.
      container = ProviderContainer();
      containerStarted = true;
      container.listen(dashConnectionAlertControllerProvider, (_, _) {});
    }
    engine.publish(stage, explicitDisconnect: explicitDisconnect);
    await tester.pump();
    if (!containerDisposed) {
      expect(container.read(dashEngineStateProvider).stage, stage);
      expect(
        container.read(dashEngineStateProvider).explicitDisconnect,
        explicitDisconnect,
      );
    }
  }

  Iterable<String> speech() => engine.requests.map((request) => request.text);

  testWidgets('initial handshake never counts as a lost connection', (
    tester,
  ) async {
    await publish(tester, DashStage.connecting);
    await tester.pump(const Duration(minutes: 1));
    await publish(tester, DashStage.idle);
    await tester.pump(const Duration(minutes: 1));
    await publish(tester, DashStage.streaming);

    expect(engine.requests, isEmpty);
  });

  testWidgets('loss is announced at 12 seconds, once across state changes', (
    tester,
  ) async {
    await publish(tester, DashStage.streaming);
    await publish(tester, DashStage.idle);
    await tester.pump(const Duration(seconds: 11));
    await publish(tester, DashStage.connecting);
    await tester.pump(const Duration(milliseconds: 999));
    expect(engine.requests, isEmpty);

    await tester.pump(const Duration(milliseconds: 1));
    expect(speech(), [_lost]);
    await publish(tester, DashStage.idle);
    await tester.pump(const Duration(minutes: 1));
    await publish(tester, DashStage.connecting);
    await tester.pump(const Duration(minutes: 1));
    expect(speech(), [_lost]);

    await publish(tester, DashStage.streaming);
    await publish(tester, DashStage.streaming);
    expect(speech(), [_lost, _restored]);
    for (final request in engine.requests) {
      expect(request.languageTag, 'en-US');
      expect(request.volume, 0.5);
      expect(request.policy, VoiceMusicPolicy.duck);
    }
  });

  testWidgets('short drop cancels loss and does not announce restoration', (
    tester,
  ) async {
    await publish(tester, DashStage.streaming);
    await publish(tester, DashStage.idle);
    await tester.pump(const Duration(milliseconds: 11999));
    await publish(tester, DashStage.streaming);
    await tester.pump(const Duration(minutes: 1));
    expect(engine.requests, isEmpty);

    // The next drop gets its own full delay, not the first drop's deadline.
    await publish(tester, DashStage.idle);
    await tester.pump(const Duration(milliseconds: 11999));
    expect(engine.requests, isEmpty);
    await tester.pump(const Duration(milliseconds: 1));
    await publish(tester, DashStage.streaming);
    expect(speech(), [_lost, _restored]);
  });

  testWidgets('each recovered connection rearms one sustained-loss alert', (
    tester,
  ) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      await publish(tester, DashStage.streaming);
      await publish(tester, DashStage.idle);
      await tester.pump(const Duration(seconds: 12));
      await publish(tester, DashStage.streaming);
    }

    expect(speech(), [_lost, _restored, _lost, _restored]);
  });

  testWidgets(
    'explicit disconnect cancels the timer and forgets old streaming',
    (tester) async {
      await publish(tester, DashStage.streaming);
      await publish(tester, DashStage.idle);
      await tester.pump(const Duration(seconds: 11));
      await publish(tester, DashStage.idle, explicitDisconnect: true);
      await tester.pump(const Duration(minutes: 1));
      await publish(tester, DashStage.connecting);
      await tester.pump(const Duration(minutes: 1));
      await publish(tester, DashStage.streaming);
      expect(engine.requests, isEmpty);

      await publish(tester, DashStage.idle);
      await tester.pump(const Duration(seconds: 12));
      expect(speech(), [_lost]);
    },
  );

  testWidgets('explicit disconnect after an alert suppresses restored speech', (
    tester,
  ) async {
    final pending = Completer<VoiceSpeechResult>();
    engine.onSpeak = () => pending.future;
    await publish(tester, DashStage.streaming);
    await publish(tester, DashStage.idle);
    await tester.pump(const Duration(seconds: 12));
    expect(speech(), [_lost]);

    await publish(tester, DashStage.idle, explicitDisconnect: true);
    await publish(tester, DashStage.streaming);
    pending.complete(VoiceSpeechResult.cancelled);
    await tester.pump(const Duration(minutes: 1));
    expect(speech(), [_lost]);
  });

  testWidgets('disposing controller cancels pending loss without late speech', (
    tester,
  ) async {
    await publish(tester, DashStage.streaming);
    await publish(tester, DashStage.idle);
    await tester.pump(const Duration(seconds: 11));
    container.dispose();
    containerDisposed = true;
    await tester.pump(const Duration(minutes: 1));
    await publish(tester, DashStage.streaming);

    expect(engine.requests, isEmpty);
  });

  testWidgets(
    'disposing after alert cannot restore on late speech completion',
    (tester) async {
      final pending = Completer<VoiceSpeechResult>();
      engine.onSpeak = () => pending.future;
      await publish(tester, DashStage.streaming);
      await publish(tester, DashStage.idle);
      await tester.pump(const Duration(seconds: 12));
      expect(speech(), [_lost]);

      container.dispose();
      containerDisposed = true;
      await publish(tester, DashStage.streaming);
      pending.complete(VoiceSpeechResult.cancelled);
      await tester.pump(const Duration(minutes: 1));
      expect(speech(), [_lost]);
    },
  );
}

const _lost = 'Dash disconnected. Restart the dash to reconnect.';
const _restored = 'Dash reconnected';

class _ConnectionVoiceEngine extends FakeVoiceEngine {
  final _states = StreamController<DashEngineState>.broadcast();

  void publish(DashStage stage, {bool explicitDisconnect = false}) {
    _states.add(
      idleDashState
        ..stage = stage
        ..explicitDisconnect = explicitDisconnect,
    );
  }

  @override
  Stream<DashEngineState> get stateStream => _states.stream;

  Future<void> dispose() => _states.close();
}
