// ref.serveSavedFirst: the saved copy at once, then the server; a failure that can pass keeps the
// copy and says so, a refusal never hides behind it.
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:fespalier/fespalier.dart';
import 'package:fespalier_cratestack/fespalier_cratestack.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

final _codec = ServedCodec<List<int>>(
  toJson: (v) => v,
  fromJson: (j) => (j! as List<Object?>).cast<int>(),
);

/// What a `data.dart` returning `ref.serveSavedFirst(...)` becomes: an autoDispose
/// `StreamProvider`.
StreamProvider<Served<List<int>>> _read(
  Future<List<int>> Function() fetch, {
  bool withEmpty = true,
  String key = 'orders',
}) => StreamProvider.autoDispose<Served<List<int>>>(
  (ref) => ref.serveSavedFirst(
    key: key,
    codec: _codec,
    fetch: fetch,
    empty: withEmpty ? () => const [] : null,
  ),
);

/// Saves [value] as the server's answer under `orders` for `u1` in [store], at [epoch].
Future<void> _seed(InMemoryLocalStore store, List<int> value) =>
    withClock(Clock.fixed(epoch), () async {
      final container = containerFor(store: store);
      final read = _read(() async => value);
      final sub = container.listen(read, (_, _) {});
      await container.read(read.future);
      // The stream's only value was the network answer: let it finish.
      await pumpEventQueue();
      sub.close();
    });

/// Every value [read] yields in [container] until it settles, and the error it ends on, if any.
Future<(List<Served<List<int>>>, Object?)> _values(
  ProviderContainer container,
  StreamProvider<Served<List<int>>> read,
) async {
  final values = <Served<List<int>>>[];
  Object? error;
  final sub = container.listen<AsyncValue<Served<List<int>>>>(read, (_, next) {
    if (next case AsyncData(:final value)) values.add(value);
    // Riverpod retries a provider that failed with an Exception: the error is on a loading state.
    if (next.hasError) error = next.error;
  }, fireImmediately: true);
  await pumpEventQueue();
  sub.close();
  return (values, error);
}

void main() {
  test(
    'with a saved copy: the copy at once, refreshing, then the answer',
    () async {
      final store = InMemoryLocalStore();
      await _seed(store, [1]);
      final answer = Completer<List<int>>();
      final container = containerFor(store: store);
      final read = _read(() => answer.future);
      final values = <Served<List<int>>>[];
      final sub = container.listen<AsyncValue<Served<List<int>>>>(read, (
        _,
        next,
      ) {
        if (next case AsyncData(:final value)) values.add(value);
      });
      await pumpEventQueue();
      // The server has not answered: the page already has the copy.
      expect(values, hasLength(1));
      expect(values.single.value, [1]);
      expect(values.single.source, ServedFrom.local);
      expect(values.single.refreshing, isTrue);
      expect(values.single.fetchedAt!.isAtSameMomentAs(epoch), isTrue);

      answer.complete([1, 2]);
      await pumpEventQueue();
      sub.close();
      expect(values, hasLength(2));
      expect(values.last.value, [1, 2]);
      expect(values.last.source, ServedFrom.network);
      expect(values.last.refreshing, isFalse);
      expect(values.last.refreshError, isNull);
    },
  );

  test('the answer is saved: the next start opens on it', () async {
    final store = InMemoryLocalStore();
    await _seed(store, [1]);
    await _values(containerFor(store: store), _read(() async => [1, 2]));
    final (values, _) = await _values(
      containerFor(store: store),
      _read(() => Completer<List<int>>().future),
    );
    expect(values.single.value, [1, 2]);
    expect(values.single.refreshing, isTrue);
  });

  test('with nothing saved: only the answer, no copy first', () async {
    final (values, error) = await _values(
      containerFor(),
      _read(() async => [3]),
    );
    expect(error, isNull);
    expect(values.single.value, [3]);
    expect(values.single.source, ServedFrom.network);
  });

  test('offline: the copy again, no longer refreshing and no error', () async {
    final store = InMemoryLocalStore();
    await _seed(store, [1]);
    final (values, error) = await _values(
      containerFor(store: store),
      _read(() => throw const CrateStackOffline()),
    );
    expect(error, isNull);
    expect(values.map((v) => v.refreshing), [true, false]);
    expect(values.last.value, [1]);
    expect(values.last.source, ServedFrom.local);
    expect(values.last.refreshError, isNull);
  });

  test('offline with nothing saved: empty for a list', () async {
    final (values, error) = await _values(
      containerFor(),
      _read(() => throw const CrateStackOffline()),
    );
    expect(error, isNull);
    expect(values.single.value, isEmpty);
    expect(values.single.neverFetched, isTrue);
  });

  test('offline with nothing saved: CrateStackNoLocalData for a row', () async {
    final (values, error) = await _values(
      containerFor(),
      _read(() => throw const CrateStackOffline(), withEmpty: false),
    );
    expect(values, isEmpty);
    expect(error, isA<CrateStackNoLocalData>());
  });

  for (final (name, failure) in [
    ('a server failure', const CrateStackUnavailable(status: 503)),
    ('an answer in flight', const CrateStackInFlight()),
    ('a session being renewed', const CrateStackUnauthenticated()),
  ]) {
    test('$name keeps the copy and says why the refresh failed', () async {
      final store = InMemoryLocalStore();
      await _seed(store, [1]);
      final (values, error) = await _values(
        containerFor(store: store),
        _read(() => throw failure),
      );
      expect(error, isNull);
      expect(values.last.value, [1]);
      expect(values.last.refreshing, isFalse);
      expect(values.last.refreshError, same(failure));
    });

    test('$name with nothing saved fails: there is nothing to keep', () async {
      final (values, error) = await _values(
        containerFor(),
        _read(() => throw failure),
      );
      expect(values, isEmpty);
      expect(error, same(failure));
    });
  }

  for (final (name, failure) in <(String, Object)>[
    (
      'a refusal',
      const CrateStackRefused(status: 403, code: 'FORBIDDEN', message: 'no'),
    ),
    ('a session that ended', const CrateStackSessionEnded()),
    ('a conflict', const CrateStackConflict(code: 'C', message: 'm')),
    ('an error no reader knows', StateError('boom')),
  ]) {
    test(
      '$name is the answer: the stream fails, the copy is not kept',
      () async {
        final store = InMemoryLocalStore();
        await _seed(store, [1]);
        final (values, error) = await _values(
          containerFor(store: store),
          _read(() => throw failure),
        );
        // The copy showed while the server was asked; the refusal replaces it.
        expect(values.single.refreshing, isTrue);
        expect(error, same(failure));
      },
    );
  }

  test("another account's copy is never shown", () async {
    final store = InMemoryLocalStore();
    await _seed(store, [1]);
    final (values, _) = await _values(
      containerFor(store: store, scope: 'u2'),
      _read(() => Completer<List<int>>().future),
    );
    expect(values, isEmpty);
  });

  test('signed out: no copy, and the answer is not saved', () async {
    final store = InMemoryLocalStore();
    final (values, _) = await _values(
      containerFor(store: store, scope: null),
      _read(() async => [5]),
    );
    expect(values.single.value, [5]);
    expect(store.keys('cs/'), isEmpty);
  });

  test(
    'a revision bump starts it again: the newest copy, then the server',
    () async {
      final store = InMemoryLocalStore();
      await _seed(store, [1]);
      var calls = 0;
      final container = containerFor(store: store);
      final read = _read(() async => [1, ++calls]);
      final values = <Served<List<int>>>[];
      final sub = container.listen<AsyncValue<Served<List<int>>>>(read, (
        _,
        next,
      ) {
        if (next case AsyncData(:final value)) values.add(value);
      });
      await pumpEventQueue();
      container.read(crateStackRevision('orders').notifier).bump();
      await pumpEventQueue();
      sub.close();
      expect(calls, 2);
      expect(values.map((v) => '${v.value} ${v.source.name}'), [
        '[1] local',
        '[1, 1] network',
        '[1, 1] local',
        '[1, 2] network',
      ]);
    },
  );
}
