import 'package:flutter_test/flutter_test.dart';
import 'package:snatch_dash/nav/router.dart';

// Exercise the exact callback/session owner used by Router, before SDK route
// conversion. No MapKit FFI factories, network, keys, or native libraries.
void main() {
  testWidgets(
    'success retains each pending session and releases only its own',
    (tester) async {
      final requests = RouteRequests<String>();
      final first = _Session();
      final second = _Session();
      final a = requests.run(first.start);
      final b = requests.run(second.start);
      expect(requests.pendingCount, 2);
      first.success(['fast', 'scenic']);
      expect(await a, [
        'fast',
        'scenic',
      ], reason: 'alternatives preserve SDK order');
      expect(requests.pendingCount, 1);
      expect(first.cancellations, 0);
      second.success(['other']);
      expect(await b, ['other']);
      expect(requests.pendingCount, 0);
      expect(second.cancellations, 0);
    },
  );

  testWidgets('SDK error and empty success return null and release sessions', (
    tester,
  ) async {
    final requests = RouteRequests<String>();
    final failed = _Session();
    final failure = requests.run(failed.start);
    failed.error(StateError('offline'));
    expect(await failure, isNull);
    expect(requests.pendingCount, 0);
    expect(failed.cancellations, 0);
    final empty = _Session();
    final result = requests.run(empty.start);
    empty.success([]);
    expect(await result, isNull);
    expect(requests.pendingCount, 0);
  });

  testWidgets('timeout cancels once, closes callbacks, and frees the session', (
    tester,
  ) async {
    final requests = RouteRequests<String>();
    final session = _Session();
    final result = requests.run(session.start);
    var settled = false;
    final observed = result.then((value) {
      settled = true;
      return value;
    });
    session.onCancel = () => session.success(['queued during cancel']);
    await tester.pump(const Duration(seconds: 29));
    expect(settled, isFalse);
    expect(requests.pendingCount, 1);
    expect(session.cancellations, 0);
    await tester.pump(const Duration(seconds: 1));
    expect(await observed, isNull);
    expect(requests.pendingCount, 0);
    expect(session.cancellations, 1);
    session.success(['too late']);
    session.error(StateError('late error'));
    await tester.pump(const Duration(minutes: 1));
    expect(session.cancellations, 1);
    expect(tester.takeException(), isNull);

    // The owner is not latched by a timed-out request.
    final next = _Session();
    final retry = requests.run(next.start);
    next.success(['retry']);
    expect(await retry, ['retry']);
    expect(requests.pendingCount, 0);
  });

  testWidgets(
    'first callback wins, including duplicate and late SDK callbacks',
    (tester) async {
      final requests = RouteRequests<String>();
      final session = _Session();
      final result = requests.run(session.start);
      session.success(['first']);
      session.success(['duplicate']);
      session.error(StateError('duplicate error'));
      expect(await result, ['first']);
      session.success(['late']);
      session.error(StateError('late error'));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(requests.pendingCount, 0);

      final failed = _Session();
      final failure = requests.run(failed.start);
      failed.error(StateError('first error'));
      failed.success(['must not win']);
      expect(await failure, isNull);
      expect(requests.pendingCount, 0);
    },
  );

  testWidgets('synchronous SDK completion and startup throw do not leak', (
    tester,
  ) async {
    final requests = RouteRequests<String>();
    final token = Object();
    expect(
      await requests.run((success, error) {
        success(['synchronous']);
        return (
          keepAlive: token,
          cancel: () => fail('completed request cancelled'),
        );
      }),
      ['synchronous'],
    );
    expect(requests.pendingCount, 0);
    expect(
      await requests.run(
        (success, error) => throw StateError('SDK unavailable'),
      ),
      isNull,
    );
    expect(requests.pendingCount, 0);
  });
}

class _Session {
  late void Function(List<String>) success;
  late void Function(Object) error;
  int cancellations = 0;
  void Function()? onCancel;

  ({Object keepAlive, void Function() cancel}) start(
    void Function(List<String>) onSuccess,
    void Function(Object) onError,
  ) {
    success = onSuccess;
    error = onError;
    return (
      keepAlive: this,
      cancel: () {
        cancellations++;
        onCancel?.call();
      },
    );
  }
}
