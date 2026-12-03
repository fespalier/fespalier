import 'dart:async';

import 'package:clock/clock.dart';
import 'package:fespalier/fespalier.dart' show Ref;
import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;

import 'errors.dart';
import 'future_or.dart';
import 'read_cache.dart';
import 'revision.dart';
import 'scope.dart';

/// Where a served value came from.
enum ServedFrom {
  /// The server answered now.
  network,

  /// The store: the server's last answer on this device, or nothing yet.
  local,
}

/// A read's value and how current it is, for a page to show ("offline copy, as of 10:42").
///
/// The name avoids clashing with fespalier's `Freshness`, which says when a read runs again.
final class Served<T> {
  /// A [value] from [source]. [fetchedAt] is when the server last answered this read for this
  /// account (null when never, on this device); [stale] says it is older than the read's `maxAge`.
  ///
  /// [refreshing] and [refreshError] are set only by `serveSavedFirst` (since the release after
  /// 0.26.0); `serve` leaves them at their defaults.
  const Served(
    this.value, {
    required this.source,
    required this.fetchedAt,
    required this.stale,
    this.refreshing = false,
    this.refreshError,
  });

  /// The value.
  final T value;

  /// Where [value] came from.
  final ServedFrom source;

  /// When the server last answered this read for this account, on this device.
  final DateTime? fetchedAt;

  /// Whether [fetchedAt] is older than the read's `maxAge`.
  final bool stale;

  /// Whether the server has never answered this read on this device (an empty list offline, say).
  bool get neverFetched => fetchedAt == null;

  /// Whether this is the saved copy, shown while the server is asked again (`serveSavedFirst`): a
  /// newer value follows. A page shows a thin progress line, never a full-page spinner.
  final bool refreshing;

  /// Why asking the server again failed, when the saved copy is kept on screen anyway
  /// (`serveSavedFirst`): the server failed for now (`CrateStackUnavailable`, `CrateStackInFlight`)
  /// or the session is being renewed (`CrateStackUnauthenticated`). A page says so next to the
  /// copy, with a retry. Null when the server answered, and when it could not be reached: being
  /// offline is [source] `local` with no error.
  final CrateStackFailure? refreshError;
}

/// Where a read looks first.
enum ReadPolicy {
  /// The server, then the store on a connection failure (the default): anything others can change.
  networkFirst,

  /// The store, then the server when the store has nothing: data that does not change once cached.
  cacheFirst,

  /// The store only: rows this device owns and syncs.
  localOnly,

  /// The server only; offline is `CrateStackOffline`, never a guess.
  serverOnly,
}

/// How a read's value is saved in the `ReadCache` (JSON, like `DataCache.json`).
final class ServedCodec<T> {
  /// A codec; change [version] when the saved shape changes, and old answers are dropped.
  const ServedCodec({
    required this.toJson,
    required this.fromJson,
    this.version = '1',
  });

  /// The JSON-encodable form of a value.
  final Object? Function(T value) toJson;

  /// The value of [toJson]'s result.
  final T Function(Object? json) fromJson;

  /// The saved shape's version.
  final String version;
}

/// A read with a copy on the device.
extension CrateStackServeRef on Ref {
  /// Runs a read under [policy]: on a network answer it saves the value with `fetchedAt` =
  /// `clock.now()` under [key] for the current [crateStackScope]; on `CrateStackOffline` only, it
  /// serves the saved value, or [empty] for a list (an empty list offline is an answer), or throws
  /// `CrateStackNoLocalData`. A refusal is the answer: it is rethrown, never papered over with the
  /// cache, and so is any error the app's readers do not know.
  ///
  /// Watches [crateStackScope] and `crateStackRevision(tag)` so a sign-in change or a sync
  /// rebuilds it. Nothing is saved or read while nobody is signed in (a null scope).
  ///
  /// Sync stays sync: with [ReadPolicy.localOnly], or [ReadPolicy.cacheFirst] with a hit, on a store
  /// that answers synchronously it returns a `Served<T>`, not a `Future`.
  ///
  /// [fetch] is required unless [policy] is [ReadPolicy.localOnly]. [maxAge] drives
  /// `Served.stale` (null: never stale). [tag] is the revision tag; it defaults to [key]'s prefix
  /// before the first `:`.
  FutureOr<Served<T>> serve<T>({
    required String key,
    required ServedCodec<T> codec,
    Future<T> Function()? fetch,
    ReadPolicy policy = ReadPolicy.networkFirst,
    T Function()? empty,
    Duration? maxAge,
    String? tag,
  }) {
    if (fetch == null && policy != ReadPolicy.localOnly) {
      throw ArgumentError.value(
        policy,
        'policy',
        'fespalier_cratestack: serve needs a fetch unless the policy is localOnly',
      );
    }
    final read = _Read<T>(this, key, codec, fetch, empty, maxAge, tag);

    Future<Served<T>> fromNetwork() async {
      final T value;
      try {
        value = await fetch!();
      } on Object catch (error) {
        final failure = read.errors.classify(error);
        if (failure is! CrateStackOffline || policy == ReadPolicy.serverOnly) {
          if (failure is CrateStackOffline) throw failure;
          rethrow;
        }
        final hit = read.fromCache(await read.saved());
        return hit ?? read.nothingStored();
      }
      return read.save(value);
    }

    switch (policy) {
      case ReadPolicy.localOnly:
        return andThen<CachedAnswer?, Served<T>>(
          read.saved(),
          (hit) => read.fromCache(hit) ?? read.nothingStored(),
        );
      case ReadPolicy.cacheFirst:
        return andThen<CachedAnswer?, Served<T>>(read.saved(), (hit) {
          final served = read.fromCache(hit);
          return served ?? fromNetwork();
        });
      case ReadPolicy.networkFirst:
      case ReadPolicy.serverOnly:
        return fromNetwork();
    }
  }

  /// The saved copy at once, then the server's answer (since the release after 0.26.0): for a
  /// `data.dart` that returns a `Stream`, so a page that was shown before (on this run or the last
  /// one) opens on what it showed instead of a loading page, and never goes blank while it loads.
  ///
  /// With a saved answer for [key] (this account's, under [crateStackScope]) it yields it first
  /// with `refreshing: true`, then asks the server:
  ///
  /// - **The server answers:** the answer, saved like `serve` saves it, `source: network`.
  /// - **`CrateStackOffline`:** the copy again, `refreshing: false`: offline is `source: local`.
  /// - **A failure that can pass** (`CrateStackUnavailable`, `CrateStackInFlight`, a
  ///   `CrateStackUnauthenticated` that is not `CrateStackSessionEnded`): the copy again with that
  ///   failure as `refreshError`, for the page to say next to the data.
  /// - **Anything else** (a refusal, a session that ended, a conflict, an error no reader knows):
  ///   the stream fails with it, and the page shows `error.dart`. A refusal is the answer: it is
  ///   never kept behind the copy.
  ///
  /// With nothing saved it is `serve` with `ReadPolicy.networkFirst`, as one value: the page shows
  /// `loading.dart` until the server answers, and offline it serves [empty] or fails with
  /// `CrateStackNoLocalData`.
  ///
  /// It watches what `serve` watches ([crateStackScope], `crateStackRevision(tag)`), so a sign-in
  /// change or a bump of [tag] starts it again: the copy (now the newest answer) at once, then the
  /// server. Each start asks the server once; there is no `freshness` on a `Stream`, so the app
  /// decides when to start it again (a pull, a timer of its own, a revision bump).
  Stream<Served<T>> serveSavedFirst<T>({
    required String key,
    required ServedCodec<T> codec,
    required Future<T> Function() fetch,
    T Function()? empty,
    Duration? maxAge,
    String? tag,
  }) {
    // Everything watched is watched now, while the provider builds; the stream runs later.
    final read = _Read<T>(this, key, codec, fetch, empty, maxAge, tag);
    return _savedFirst(read, fetch);
  }

  Stream<Served<T>> _savedFirst<T>(
    _Read<T> read,
    Future<T> Function() fetch,
  ) async* {
    final copy = read.fromCache(await read.saved());
    if (copy != null) yield _copy(copy, refreshing: true);
    final T value;
    try {
      value = await fetch();
    } on Object catch (error) {
      final failure = read.errors.classify(error);
      if (failure is CrateStackOffline) {
        yield copy ?? read.nothingStored();
        return;
      }
      if (copy != null && _passes(failure)) {
        yield _copy(copy, refreshError: failure);
        return;
      }
      rethrow;
    }
    yield await read.save(value);
  }
}

/// Whether [failure] can go away by itself, so a page keeps its copy and says the refresh failed.
bool _passes(CrateStackFailure? failure) => switch (failure) {
  CrateStackUnavailable() || CrateStackInFlight() => true,
  CrateStackSessionEnded() => false,
  CrateStackUnauthenticated() => true,
  _ => false,
};

/// [served] marked as shown while the server is asked again, or as kept after [refreshError].
Served<T> _copy<T>(
  Served<T> served, {
  bool refreshing = false,
  CrateStackFailure? refreshError,
}) => Served<T>(
  served.value,
  source: served.source,
  fetchedAt: served.fetchedAt,
  stale: served.stale,
  refreshing: refreshing,
  refreshError: refreshError,
);

/// One read's place in the store, for `serve` and `serveSavedFirst`: what both watch, and how a
/// value is saved and read back.
final class _Read<T> {
  _Read(
    this.ref,
    this.key,
    this.codec,
    this.fetch,
    this.empty,
    this.maxAge,
    String? tag,
  ) : scope = ref.watch(crateStackScope),
      wipes = ref.read(crateStackWipes),
      errors = ref.read(crateStackErrors) {
    generation = scope == null ? 0 : wipes.of(scope!);
    ref.watch(crateStackRevision(tag ?? _tagOf(key)));
    cache = ref.watch(readCache);
  }

  final Ref ref;
  final String key;
  final ServedCodec<T> codec;
  final Future<T> Function()? fetch;
  final T Function()? empty;
  final Duration? maxAge;
  final String? scope;
  final WipeGenerations wipes;
  final CrateStackErrors errors;
  late final int generation;
  late final ReadCache cache;

  Served<T>? fromCache(CachedAnswer? hit) {
    if (hit == null) return null;
    try {
      return Served<T>(
        codec.fromJson(hit.json),
        source: ServedFrom.local,
        fetchedAt: hit.fetchedAt,
        stale: _stale(hit.fetchedAt, maxAge),
      );
    } on Object {
      // A saved answer that no longer decodes is as good as none.
      return null;
    }
  }

  Served<T> nothingStored() {
    final empty = this.empty;
    if (empty != null) {
      return Served<T>(
        empty(),
        source: ServedFrom.local,
        fetchedAt: null,
        stale: false,
      );
    }
    throw CrateStackNoLocalData(key);
  }

  FutureOr<CachedAnswer?> saved() {
    final scope = this.scope;
    return scope == null ? null : cache.read(scope, key, codec.version);
  }

  /// [value] as the server's answer now, saved for this account unless it signed out (or the read
  /// was rebuilt) while the call was in the air: its sign-out wipe must stay done.
  Future<Served<T>> save(T value) async {
    final at = clock.now();
    final scope = this.scope;
    if (scope != null &&
        ref.mounted &&
        ref.read(crateStackScope) == scope &&
        wipes.of(scope) == generation) {
      try {
        await cache.write(scope, key, codec.version, codec.toJson(value), at);
      } on Object catch (error) {
        // A cache that cannot save is a missing cache, not a failed read.
        if (kDebugMode) {
          debugPrint(
            'fespalier_cratestack: could not save the read $key: $error',
          );
        }
      }
    }
    return Served<T>(
      value,
      source: ServedFrom.network,
      fetchedAt: at,
      stale: false,
    );
  }
}

String _tagOf(String key) {
  final colon = key.indexOf(':');
  return colon < 0 ? key : key.substring(0, colon);
}

bool _stale(DateTime fetchedAt, Duration? maxAge) =>
    maxAge != null && clock.now().difference(fetchedAt) > maxAge;
