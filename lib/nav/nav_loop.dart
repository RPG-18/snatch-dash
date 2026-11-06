import 'dart:async';

import 'package:opendash_dash_engine/opendash_dash_engine.dart';

import 'geo_point.dart';
import 'mapkit_lifecycle.dart';
import 'nav_engine.dart';
import 'route.dart';
import 'router.dart';
import 'voice_manager.dart';

/// Drives the native dash engine's live nav-info while a route is active —
/// the Dart-side counterpart to the original `DashViewModel.tick`'s
/// route-progress half (the camera-smoothing/redraw half stays native, see
/// `DashEngineController.tick` on the Kotlin side).
///
/// Listens to the engine's GPS fixes (published by the native
/// `LocationTracker`) and, at ~1 Hz, recomputes [NavEngine.progress] and
/// pushes the result down via `setNavState`. The route geometry itself is
/// sent once on [start] — see the native-side note in
/// `DashEngineController.setNavState`.
///
/// Also owns off-route reroute: sustained deviation triggers a fresh
/// [Router.route] call to the same destination, throttled/backed off so a
/// long detour doesn't spam the routing API. See
/// `spec/route_restructuring.md` for the chosen thresholds and rationale.
class NavLoop {
  NavLoop(
    this._route, {
    this.onRerouted,
    VoiceManager? voice,
    DateTime Function()? now,
    void Function(bool)? setNavigating,
    Future<Route?> Function(GeoPoint, GeoPoint)? findRoute,
  }) : _voice = voice ?? VoiceManager.instance,
       _now = now ?? DateTime.now,
       _setNavigating = setNavigating ?? MapkitLifecycle.setNavigating,
       _findRoute = findRoute ?? Router.route;

  Route _route;

  final VoiceManager _voice;
  final DateTime Function() _now;
  final void Function(bool) _setNavigating;
  final Future<Route?> Function(GeoPoint, GeoPoint) _findRoute;

  /// Notified with the new route whenever a reroute succeeds, so callers
  /// (`RouteController`) can keep their own copy — used for the in-app map
  /// preview — in sync with whatever actually went to the dash.
  final void Function(Route)? onRerouted;

  static const _offRouteDebounceTicks = 5; // ~5s at the 1Hz tick rate
  static const _rerouteCooldown = Duration(seconds: 15);
  static const _rerouteBackoffCap = Duration(seconds: 60);
  static const _maxBackoffShift = 4; // 15s * 2^4 already clears the cap

  StreamSubscription<DashEngineState>? _sub;
  Timer? _timer;
  double? _lat;
  double? _lng;

  /// Last known ground speed (m/s) from the engine's GPS fixes, fed into
  /// [NavEngine.progress] for the ETA. Held across events like [_lat]/[_lng]
  /// so a momentary null doesn't throw the estimate back to the default.
  double _speedMps = 0;
  bool _stopped = false;

  int _offRouteTicks = 0;
  bool _rerouting = false;
  DateTime? _lastRerouteAttempt;
  int _consecutiveFailures = 0;

  void start() {
    // Keeps MapKit running even with the screen off, which is where this loop
    // does most of its work — see [MapkitLifecycle] for what a stopped MapKit
    // does to [_reroute].
    _setNavigating(true);
    _voice.resetTrip();
    DashEngine.instance.setNavState(
      remainingMeters: _route.totalMeters,
      nextTurnMeters: _route.totalMeters,
      offRoute: false,
      points: _route.geometry
          .map((p) => NavPoint(lat: p.lat, lng: p.lng))
          .toList(),
      jamSegments: _route.jamSegments.map((j) => j.index).toList(),
      roadName: _route.maneuvers.firstOrNull?.roadName,
    );
    _sub = DashEngine.instance.stateStream.listen(_onEngineEvent);
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
  }

  void stop() {
    _stopped = true;
    _setNavigating(false);
    _sub?.cancel();
    _sub = null;
    _timer?.cancel();
    _timer = null;
  }

  void _onEngineEvent(DashEngineState event) {
    final lat = event.riderLat;
    final lng = event.riderLng;
    if (lat != null && lng != null) {
      _lat = lat;
      _lng = lng;
    }
    final speed = event.riderSpeed;
    if (speed != null) _speedMps = speed;
  }

  void _tick() {
    if (_stopped) return;
    final lat = _lat;
    final lng = _lng;
    if (lat == null || lng == null) return;

    final pos = GeoPoint(lat, lng);
    final progress = NavEngine.progress(_route, pos, _speedMps);
    // Re-asserted every tick rather than only in [start]/[stop], because [stop] is
    // reached from exactly one place a rider can tap (the Dash screen's "exit
    // navigation") and arriving is not it: this loop keeps ticking after arrival,
    // so a flag set once in [start] would hold MapKit open for the rest of the
    // process — a battery cost paid with the screen off, which is the whole point
    // of the app. Nothing left to reroute towards once we are there; and if the
    // rider moves off again, `arrived` goes false and this puts MapKit back long
    // before the off-route debounce could ask for a route.
    _setNavigating(!progress.arrived);
    final eta = _now().add(Duration(seconds: progress.etaSeconds.round()));
    final etaHHMM =
        '${eta.hour.toString().padLeft(2, '0')}${eta.minute.toString().padLeft(2, '0')}';

    DashEngine.instance.setNavState(
      remainingMeters: progress.remainingMeters,
      nextTurnMeters: progress.distanceToManeuverM,
      // 0x09 = straight ahead, the dash's confirmed neutral glyph — see the note on
      // `_dashCodeByType` in nav/route.dart for why it is NOT 0x0B (which the firmware
      // renders as "roundabout, clockwise, exit 1").
      maneuver: progress.nextManeuver?.dashCode ?? 0x09,
      etaHHMM: etaHHMM,
      offRoute: progress.offRoute,
      roadName: progress.roadName,
      points: const [],
    );

    unawaited(
      _voice.maybeAnnounce(
        progress.nextManeuver,
        progress.distanceToManeuverM,
        progress.remainingMeters,
      ),
    );

    _handleOffRoute(progress.offRoute, pos);
  }

  void _handleOffRoute(bool offRoute, GeoPoint pos) {
    if (!offRoute) {
      _offRouteTicks = 0;
      return;
    }
    _offRouteTicks++;
    if (_offRouteTicks < _offRouteDebounceTicks || _rerouting) return;

    final last = _lastRerouteAttempt;
    if (last != null && _now().difference(last) < _nextAllowedWait()) {
      return;
    }

    unawaited(_reroute(pos));
  }

  Duration _nextAllowedWait() {
    final shift = _consecutiveFailures > _maxBackoffShift
        ? _maxBackoffShift
        : _consecutiveFailures;
    final wait = _rerouteCooldown * (1 << shift);
    return wait > _rerouteBackoffCap ? _rerouteBackoffCap : wait;
  }

  Future<void> _reroute(GeoPoint pos) async {
    final destination = _route.destination;
    if (destination == null) return;

    _rerouting = true;
    _lastRerouteAttempt = _now();
    try {
      final newRoute = await _findRoute(pos, destination);
      if (_stopped) return;
      if (newRoute == null) {
        _consecutiveFailures++;
        return;
      }

      _route = newRoute;
      _consecutiveFailures = 0;
      _offRouteTicks = 0;
      onRerouted?.call(newRoute);
      _voice.resetTrip();
      // Fire-and-forget on purpose: this is a push down a platform channel from the
      // navigation loop, and the loop's next tick must not wait on the dash side.
      unawaited(
        DashEngine.instance.setNavState(
          remainingMeters: newRoute.totalMeters,
          nextTurnMeters: newRoute.totalMeters,
          offRoute: false,
          points: newRoute.geometry
              .map((p) => NavPoint(lat: p.lat, lng: p.lng))
              .toList(),
          jamSegments: newRoute.jamSegments.map((j) => j.index).toList(),
          roadName: newRoute.maneuvers.firstOrNull?.roadName,
        ),
      );
    } finally {
      _rerouting = false;
    }
  }
}
