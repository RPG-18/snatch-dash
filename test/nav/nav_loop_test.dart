import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:opendash_dash_engine/opendash_dash_engine.dart';
import 'package:opendash_dash_engine/opendash_dash_engine_platform_interface.dart';
import 'package:snatch_dash/nav/geo_point.dart';
import 'package:snatch_dash/nav/nav_loop.dart';
import 'package:snatch_dash/nav/route.dart';
import 'package:snatch_dash/nav/voice_manager.dart';
import 'package:snatch_dash/state/dash_engine_state.dart';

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
        // Widget binding checks pending timers before package:test tearDown.
        h.loop.stop();
      }
    });
  }

  testNavigation('start sends geometry but waits for a full GPS pair', (
    tester,
  ) async {
    h.loop.start();
    expect(platform.nav.single.points.map((p) => (p.lat, p.lng)), [
      (0.0, 0.0),
      (0.0, 0.01),
    ]);
    expect(platform.nav.single.road, 'First road');
    expect(platform.nav.single.jams, [JamLevel.hard.index]);
    expect(h.voice.resets, 1);
    await h.tick(tester, 8);
    platform.fix(lat: 0);
    await h.tick(tester, 8);
    platform.fix(lng: 0.005);
    await h.tick(tester, 8);
    expect(platform.nav, hasLength(1));
    expect(h.voice.cues, isEmpty);
    expect(h.requests, isEmpty);

    platform.fix(lat: 0, lng: 0.005, speed: 10);
    await h.tick(tester);
    final update = platform.nav.last;
    expect(update.points, isEmpty);
    expect(update.remaining, closeTo(h.route.totalMeters / 2, 1));
    expect(update.turn, closeTo(h.route.totalMeters / 2, 1));
    expect(update.offRoute, isFalse);
    expect(update.maneuver, 0x00);
    expect(update.eta, '1201');
    expect(h.voice.cues.single.$2, closeTo(update.turn!, 0.01));
    expect(h.voice.cues.single.$3, update.remaining);
    expect(h.requests, isEmpty);

    // An incomplete event must not erase the last complete fix or speed.
    platform.fix(lat: 1);
    await h.tick(tester);
    expect(platform.nav.last.remaining, closeTo(update.remaining!, 0.01));
    expect(platform.nav.last.eta, '1201');
  });

  testNavigation(
    'five consecutive off-route ticks debounce and single-flight',
    (tester) async {
      h.loop.start();
      platform.fix(lat: 0.002, lng: 0.004);
      await h.tick(tester, 4);
      expect(h.requests, isEmpty);
      platform.fix(lat: 0, lng: 0.004);
      await h.tick(tester);
      platform.fix(lat: 0.002, lng: 0.004);
      await h.tick(tester, 4);
      expect(h.requests, isEmpty, reason: 'on-route tick resets the debounce');
      await h.tick(tester);
      expect(h.requests, hasLength(1));
      expect(h.origins.single, const GeoPoint(0.002, 0.004));
      expect(h.destinations.single, h.route.destination);
      await h.tick(tester, 90);
      expect(
        h.requests,
        hasLength(1),
        reason: 'one unresolved SDK request only',
      );
      expect(platform.nav.last.offRoute, isTrue);
    },
  );

  testNavigation(
    'null retains route; failures back off at 30 then capped 60 seconds',
    (tester) async {
      h.loop.start();
      platform.fix(lat: 0.002, lng: 0.004);
      await h.tick(tester, 5);
      h.requests[0].complete(null);
      await tester.pump();
      await h.tick(tester, 29);
      expect(h.requests, hasLength(1));
      expect(platform.nav.last.remaining, greaterThan(600));
      expect(platform.nav.where((n) => n.points.isNotEmpty), hasLength(1));
      expect(h.rerouted, isEmpty);
      expect(h.voice.resets, 1);
      await h.tick(tester);
      expect(h.requests, hasLength(2));
      h.requests[1].complete(null);
      await tester.pump();
      await h.tick(tester, 59);
      expect(h.requests, hasLength(2));
      await h.tick(tester);
      expect(h.requests, hasLength(3));
      h.requests[2].complete(null);
      await tester.pump();
      await h.tick(tester, 59);
      expect(h.requests, hasLength(3));
      await h.tick(tester);
      expect(
        h.requests,
        hasLength(4),
        reason: 'backoff stays capped at 60 seconds',
      );
    },
  );

  testNavigation(
    'success replaces geometry, resets voice/debounce and failure backoff',
    (tester) async {
      h.loop.start();
      platform.fix(lat: 0.002, lng: 0.004);
      await h.tick(tester, 5);
      h.requests[0].complete(null);
      await tester.pump();
      await h.tick(tester, 30);
      final replacement = _route(latitude: 0.002, road: null);
      h.requests[1].complete(replacement);
      await tester.pump();
      expect(h.rerouted, [same(replacement)]);
      expect(h.voice.resets, 2);
      final geometry = platform.nav.last;
      expect(geometry.points.map((p) => p.lat), everyElement(0.002));
      expect(geometry.remaining, replacement.totalMeters);
      expect(geometry.offRoute, isFalse);
      expect(
        geometry.road,
        isNull,
        reason: 'unnamed street clears the old name',
      );
      expect(geometry.jams, [JamLevel.hard.index]);
      await h.tick(tester);
      expect(platform.nav.last.offRoute, isFalse);
      expect(
        platform.nav.last.remaining,
        closeTo(replacement.totalMeters * 0.6, 1),
      );

      // Stay off the replacement route: success restores the 15 second cooldown.
      platform.fix(lat: 0.004, lng: 0.004);
      await h.tick(tester, 13);
      expect(h.requests, hasLength(2));
      await h.tick(tester);
      expect(h.requests, hasLength(3));
      // A success after a long request still requires five fresh off-route ticks.
      await h.tick(tester, 20);
      h.requests[2].complete(replacement);
      await tester.pump();
      await h.tick(tester, 4);
      expect(h.requests, hasLength(3));
      await h.tick(tester);
      expect(h.requests, hasLength(4));
    },
  );

  testNavigation('arrival releases MapKit and departure re-enables it', (
    tester,
  ) async {
    h.loop.start();
    platform.fix(lat: 0, lng: 0.01);
    await h.tick(tester);
    expect(h.navigating.last, isFalse);
    expect(platform.nav.last.remaining, closeTo(0, 0.01));
    platform.fix(lat: 0.002, lng: 0.01);
    await h.tick(tester);
    expect(h.navigating.last, isTrue);
    expect(platform.nav.last.remaining, greaterThan(200));
  });

  testNavigation('stop cancels GPS/timer and drops an in-flight reroute', (
    tester,
  ) async {
    h.loop.start();
    platform.fix(lat: 0.002, lng: 0.004);
    await h.tick(tester, 5);
    expect(platform.events.hasListener, isTrue);
    h.loop.stop();
    expect(platform.events.hasListener, isFalse);
    expect(h.navigating.last, isFalse);
    final count = platform.nav.length;
    h.requests.single.complete(_route(latitude: 0.002));
    await tester.pump();
    platform.fix(lat: 0, lng: 0.008);
    await h.tick(tester, 90);
    expect(platform.nav, hasLength(count));
    expect(h.rerouted, isEmpty);
    expect(h.voice.resets, 1, reason: 'stop does not reset or stop voice');
    expect(h.requests, hasLength(1));
  });
}

Route _route({double latitude = 0, String? road = 'First road'}) {
  final geometry = [GeoPoint(latitude, 0), GeoPoint(latitude, 0.01)];
  final length = GeoPoint.distMeters(geometry.first, geometry.last);
  return Route(
    geometry: geometry,
    maneuvers: [
      Maneuver(
        type: ManeuverType.arrive,
        location: geometry.last,
        cumulativeMeters: length,
        roadName: road,
      ),
    ],
    totalMeters: length,
    totalSeconds: 120,
    cumulative: [0, length],
    jamSegments: const [JamLevel.hard],
  );
}

class _Harness {
  _Harness(this.platform) {
    loop = NavLoop(
      route,
      voice: voice,
      now: () => now,
      setNavigating: navigating.add,
      findRoute: (from, to) {
        origins.add(from);
        destinations.add(to);
        final result = Completer<Route?>();
        requests.add(result);
        return result.future;
      },
      onRerouted: rerouted.add,
    );
  }
  final _Platform platform;
  final route = _route();
  final voice = _Voice();
  final navigating = <bool>[];
  final requests = <Completer<Route?>>[];
  final origins = <GeoPoint>[];
  final destinations = <GeoPoint>[];
  final rerouted = <Route>[];
  DateTime now = DateTime(2026, 11, 6, 12);
  late final NavLoop loop;

  Future<void> tick(WidgetTester tester, [int count = 1]) async {
    for (var i = 0; i < count; i++) {
      now = now.add(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
    }
  }
}

class _Voice extends VoiceManager {
  int resets = 0;
  final cues = <(Maneuver?, double, double)>[];
  @override
  void resetTrip() => resets++;
  @override
  Future<void> maybeAnnounce(
    Maneuver? maneuver,
    double distance,
    double remaining,
  ) async {
    cues.add((maneuver, distance, remaining));
  }
}

typedef _Nav = ({
  double? remaining,
  double? turn,
  bool offRoute,
  int maneuver,
  String? eta,
  String? road,
  List<NavPoint> points,
  List<int> jams,
});

class _Platform extends OpendashDashEnginePlatform {
  final events = StreamController<DashEngineState>.broadcast(sync: true);
  final nav = <_Nav>[];
  void fix({double? lat, double? lng, double? speed}) {
    events.add(
      idleDashState
        ..riderLat = lat
        ..riderLng = lng
        ..riderSpeed = speed,
    );
  }

  @override
  Stream<DashEngineState> get stateStream => events.stream;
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
    nav.add((
      remaining: remainingMeters,
      turn: nextTurnMeters,
      offRoute: offRoute,
      maneuver: maneuver,
      eta: etaHHMM,
      road: roadName,
      points: points,
      jams: jamSegments,
    ));
  }
}
