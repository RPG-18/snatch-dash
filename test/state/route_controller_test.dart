import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opendash_dash_engine/opendash_dash_engine.dart';
import 'package:opendash_dash_engine/opendash_dash_engine_platform_interface.dart';
import 'package:snatch_dash/models/shared_location.dart';
import 'package:snatch_dash/nav/geo_point.dart';
import 'package:snatch_dash/nav/nav_loop.dart';
import 'package:snatch_dash/nav/route.dart';
import 'package:snatch_dash/nav/voice_manager.dart';
import 'package:snatch_dash/state/dash_engine_state.dart';
import 'package:snatch_dash/state/route_controller.dart';

void main() {
  late OpendashDashEnginePlatform saved;
  late _Platform platform;
  late _Harness h;
  setUp(() {
    saved = OpendashDashEnginePlatform.instance;
    platform = _Platform();
    OpendashDashEnginePlatform.instance = platform;
    h = _Harness(platform);
  });
  tearDown(() {
    unawaited(platform.events.close());
    OpendashDashEnginePlatform.instance = saved;
  });

  void testNavigation(
    String description,
    Future<void> Function(WidgetTester) body,
  ) {
    testWidgets(description, (tester) async {
      try {
        await body(tester);
      } finally {
        // Dispose inside the callback, before widget binding timer invariants.
        h.dispose();
      }
    });
  }

  testNavigation(
    'select is local; send delivers destination then starts progress; exit clears',
    (tester) async {
      await h.controller.sendToDash();
      expect(platform.calls, isEmpty, reason: 'nothing selected');
      h.controller.selectRoute(_a, h.first);
      expect(h.state.destination, same(_a));
      expect(h.state.route, same(h.first));
      expect(platform.calls, isEmpty);
      await h.controller.sendToDash();
      expect(platform.calls, ['destination:A:0.0:0.01', 'connect']);
      expect(platform.geometries.single.map((p) => p.lng), [0, 0.01]);
      expect(platform.events.hasListener, isTrue);
      platform.fix();
      await tester.pump(const Duration(seconds: 1));
      expect(platform.progress, 1);
      h.controller.exitNavigation();
      expect(h.state.destination, isNull);
      expect(h.state.route, isNull);
      expect(platform.calls.last, 'clear');
      expect(platform.events.hasListener, isFalse);
      await tester.pump(const Duration(seconds: 5));
      expect(platform.progress, 1);
    },
  );

  testNavigation(
    'selection replaces and stops an active loop; repeated send owns only one',
    (tester) async {
      h.controller.selectRoute(_a, h.first);
      await h.controller.sendToDash();
      h.controller.selectRoute(_b, h.second);
      expect(h.state.destination, same(_b));
      expect(h.state.route, same(h.second));
      expect(platform.events.hasListener, isFalse);
      await h.controller.sendToDash();
      await h.controller.sendToDash();
      platform.fix();
      await tester.pump(const Duration(seconds: 1));
      expect(platform.progress, 1, reason: 'old loops must not keep ticking');
      expect(platform.geometries.map((points) => points.last.lng), [
        0.01,
        0.02,
        0.02,
      ]);
      h.dispose();
      expect(platform.events.hasListener, isFalse);
      await tester.pump(const Duration(seconds: 5));
      expect(platform.progress, 1);
    },
  );

  for (final stage in ['destination', 'connect']) {
    for (final action in ['exit', 'dispose', 'replace']) {
      testNavigation('$action while $stage awaits cannot start a stale loop', (
        tester,
      ) async {
        final gate = Completer<void>();
        if (stage == 'destination') {
          platform.destinationGate = gate;
        } else {
          platform.connectGate = gate;
        }
        h.controller.selectRoute(_a, h.first);
        final sending = h.controller.sendToDash();
        await tester.pump();
        expect(platform.geometries, isEmpty);
        switch (action) {
          case 'exit':
            h.controller.exitNavigation();
          case 'dispose':
            h.dispose();
          case 'replace':
            h.controller.selectRoute(_b, h.second);
            await h.controller.sendToDash();
        }
        gate.complete();
        await sending;
        await tester.pump();
        if (action == 'replace') {
          expect(h.state.destination, same(_b));
          expect(h.state.route, same(h.second));
          expect(platform.geometries.single.last.lng, 0.02);
          platform.fix();
          await tester.pump(const Duration(seconds: 1));
          expect(platform.progress, 1);
        } else {
          expect(platform.geometries, isEmpty);
          expect(platform.events.hasListener, isFalse);
          if (action == 'exit') {
            expect(h.state.destination, isNull);
            expect(h.state.route, isNull);
          }
        }
        expect(
          platform.calls.where((call) => call == 'connect'),
          hasLength(
            stage == 'connect'
                ? (action == 'replace' ? 2 : 1)
                : (action == 'replace' ? 1 : 0),
          ),
        );
        expect(tester.takeException(), isNull);
      });
    }
  }

  testNavigation(
    'a newer send invalidates an older pending send without reselecting',
    (tester) async {
      final gate = Completer<void>();
      platform.connectGate = gate;
      h.controller.selectRoute(_a, h.first);
      final firstSend = h.controller.sendToDash();
      await tester.pump();
      await h.controller.sendToDash();
      expect(platform.geometries, hasLength(1));
      platform.fix();
      await tester.pump(const Duration(seconds: 1));
      expect(platform.progress, 1);
      gate.complete();
      await firstSend;
      expect(
        platform.geometries,
        hasLength(1),
        reason:
            'late send must not replace even a route with the same identity',
      );
      await tester.pump(const Duration(seconds: 1));
      expect(platform.progress, 2, reason: 'exactly one live timer remains');
    },
  );

  for (final stage in ['destination', 'connect']) {
    testNavigation('$stage failure surfaces without starting navigation', (
      tester,
    ) async {
      final gate = Completer<void>();
      if (stage == 'destination') {
        platform.destinationGate = gate;
      } else {
        platform.connectGate = gate;
      }
      h.controller.selectRoute(_a, h.first);
      final sending = h.controller.sendToDash();
      final failure = expectLater(sending, throwsStateError);
      await tester.pump();
      gate.completeError(StateError('native failed'));
      await failure;
      expect(h.state.route, same(h.first));
      expect(platform.geometries, isEmpty);
      expect(platform.events.hasListener, isFalse);
    });
  }

  testNavigation('reroute updates controller state and geometry', (
    tester,
  ) async {
    h.controller.selectRoute(_a, h.first);
    await h.controller.sendToDash();
    platform.fix(offRoute: true);
    await _ticks(tester, 5);
    expect(h.requests, hasLength(1));
    final replacement = _route(0.01, latitude: 0.002);
    h.requests.single.complete(replacement);
    await tester.pump();
    expect(h.state.route, same(replacement));
    expect(h.state.destination, same(_a));
    expect(platform.geometries.last.first.lat, 0.002);
  });

  for (final action in ['exit', 'dispose', 'replace']) {
    testNavigation('$action drops a pending reroute owned by the old loop', (
      tester,
    ) async {
      h.controller.selectRoute(_a, h.first);
      await h.controller.sendToDash();
      platform.fix(offRoute: true);
      await _ticks(tester, 5);
      expect(h.requests, hasLength(1));
      switch (action) {
        case 'exit':
          h.controller.exitNavigation();
        case 'dispose':
          h.dispose();
        case 'replace':
          h.controller.selectRoute(_b, h.second);
          await h.controller.sendToDash();
      }
      final count = platform.geometries.length;
      h.requests.single.complete(_route(0.01, latitude: 1));
      await tester.pump();
      expect(platform.geometries, hasLength(count));
      if (action != 'dispose') {
        expect(h.state.route, action == 'exit' ? isNull : same(h.second));
      }
      expect(tester.takeException(), isNull);
    });
  }
}

const _a = SharedLocation(name: 'A', lat: 0, lng: 0.01);
const _b = SharedLocation(name: 'B', lat: 0, lng: 0.02);

Future<void> _ticks(WidgetTester tester, int count) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(seconds: 1));
  }
}

Route _route(double longitude, {double latitude = 0}) {
  final geometry = [GeoPoint(latitude, 0), GeoPoint(latitude, longitude)];
  final length = GeoPoint.distMeters(geometry.first, geometry.last);
  return Route(
    geometry: geometry,
    maneuvers: [
      Maneuver(
        type: ManeuverType.arrive,
        location: geometry.last,
        cumulativeMeters: length,
      ),
    ],
    totalMeters: length,
    totalSeconds: 120,
    cumulative: [0, length],
  );
}

class _Harness {
  _Harness(this.platform) {
    container = ProviderContainer(
      overrides: [
        routeControllerProvider.overrideWith(
          () => RouteController(
            createLoop: (route, {onRerouted}) => NavLoop(
              route,
              onRerouted: onRerouted,
              voice: VoiceManager(),
              setNavigating: (_) {},
              findRoute: (from, to) {
                final request = Completer<Route?>();
                requests.add(request);
                return request.future;
              },
            ),
          ),
        ),
      ],
    );
    controller = container.read(routeControllerProvider.notifier);
  }
  final _Platform platform;
  final first = _route(0.01);
  final second = _route(0.02);
  final requests = <Completer<Route?>>[];
  late final ProviderContainer container;
  late final RouteController controller;
  bool disposed = false;
  RouteState get state => container.read(routeControllerProvider);
  void dispose() {
    if (disposed) return;
    disposed = true;
    container.dispose();
  }
}

class _Platform extends OpendashDashEnginePlatform {
  final events = StreamController<DashEngineState>.broadcast(sync: true);
  final calls = <String>[];
  final geometries = <List<NavPoint>>[];
  int progress = 0;
  Completer<void>? destinationGate;
  Completer<void>? connectGate;

  void fix({bool offRoute = false}) {
    events.add(
      idleDashState
        ..riderLat = (offRoute ? 0.002 : 0)
        ..riderLng = 0.004,
    );
  }

  @override
  Stream<DashEngineState> get stateStream => events.stream;
  @override
  Future<void> setDestination({String? name, double? lat, double? lng}) {
    calls.add('destination:$name:$lat:$lng');
    final gate = destinationGate;
    destinationGate = null;
    return gate?.future ?? Future.value();
  }

  @override
  Future<void> connect() {
    calls.add('connect');
    final gate = connectGate;
    connectGate = null;
    return gate?.future ?? Future.value();
  }

  @override
  Future<void> clearDestination() async => calls.add('clear');
  @override
  Future<void> setNavState({
    double? remainingMeters,
    double? nextTurnMeters,
    int maneuver = 0x09,
    String? etaHHMM,
    bool offRoute = false,
    List<NavPoint> points = const [],
    List<int> jamSegments = const [],
    String? roadName,
  }) async {
    if (points.isEmpty) {
      progress++;
    } else {
      geometries.add(points);
    }
  }
}
