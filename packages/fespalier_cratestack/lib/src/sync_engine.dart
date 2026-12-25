import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;
import 'package:fespalier/fespalier.dart' show Provider;

import 'errors.dart';
import 'intent.dart';
import 'intent_queue.dart';
import 'local_store.dart';
import 'owned_rows.dart';
import 'revision.dart';
import 'scope.dart';
import 'row_sync.dart';

/// The [LocalStore] key holding the last server-reach timestamp for [scope].
String lastReachedAtKey(String scope) =>
    '${scopePrefix(scope)}sync/last_reached_at';

/// Encodes a [DateTime] for [LocalStore] persistence.
String encodeLastReachedAt(DateTime at) => '${at.millisecondsSinceEpoch}';

/// Parses a persisted [DateTime] written by [encodeLastReachedAt] (or ISO-8601).
DateTime? parseLastReachedAt(String? raw) {
  if (raw == null || raw.isEmpty) return null;
  final ms = int.tryParse(raw);
  if (ms != null) {
    return DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
  }
  return DateTime.tryParse(raw);
}

/// Why a sync ran (reported, and used for the minimum interval).
enum SyncReason {
  /// The app started (the root layout began to watch `autoSync`).
  start,

  /// The app came back to the foreground.
  resume,

  /// The device went from no network to a network.
  reconnect,

  /// The app's periodic ticker fired.
  tick,

  /// A person or an action asked for it.
  manual,

  /// The server said something changed (since 0.25.0): `autoSync` saw `syncPushSignal` move, for
  /// instance a CrateStack subscription's event. It skips the minimum interval, and one that
  /// arrives while a sync runs is not joined to it: [SyncEngine] runs one more after it.
  push,
}

/// A row that was rolled back to the server's version (or dropped) because the server refused it.
final class RolledBack {
  /// A rolled-back row.
  const RolledBack({
    required this.collection,
    required this.id,
    required this.code,
  });

  /// The row's collection.
  final String collection;

  /// The row's id.
  final String id;

  /// The wire code of the refusal. The server's message is never kept.
  final String code;
}

/// What a sync did.
final class SyncReport {
  /// A report.
  const SyncReport({
    required this.reason,
    this.reachedServer = false,
    this.reachedAt,
    this.pushed = 0,
    this.pulled = 0,
    this.rolledBack = const [],
    this.intents = const DrainReport(),
    this.failure,
    this.skipped = false,
  });

  /// A sync that did nothing because the last one was too recent.
  const SyncReport.skipped(this.reason)
    : reachedServer = false,
      reachedAt = null,
      pushed = 0,
      pulled = 0,
      rolledBack = const [],
      intents = const DrainReport(),
      failure = null,
      skipped = true;

  /// Why it ran.
  final SyncReason reason;

  /// Whether CrateStack answered anything.
  final bool reachedServer;

  /// When CrateStack answered during this run, or null when [reachedServer] is false.
  final DateTime? reachedAt;

  /// How many rows the server took.
  final int pushed;

  /// How many rows came back.
  final int pulled;

  /// The rows the server refused.
  final List<RolledBack> rolledBack;

  /// What the drain of the intent queue did.
  final DrainReport intents;

  /// The first failure, if any. A sync never throws: this says what failed.
  final CrateStackFailure? failure;

  /// Whether it did nothing because of the minimum interval.
  final bool skipped;
}

/// What runs a sync: [SyncEngine], or an app's own (e.g. a Rust core with its own engine behind
/// flutter_rust_bridge).
abstract interface class SyncRunner {
  /// Runs a sync and says what happened. It must not throw.
  Future<SyncReport> sync(SyncReason reason);
}

/// Push the dirty owned rows, pull each collection, then drain the intents, in that order: an
/// intent may name a row made offline, and the server must have it first. The drain runs even if
/// the push failed, and stops at the first sign of no network. A push, a pull or an intent that
/// meets the end of the session (`CrateStackSessionEnded`, since 0.27.0) stops the sync there:
/// nothing after it is sent, and the report's `failure` says so.
final class SyncEngine implements SyncRunner {
  /// An engine over [rows] and [intents]; [rowSync] is null for an app with intents only.
  SyncEngine({
    required OwnedRows rows,
    RowSync? rowSync,
    required IntentQueue intents,
    required List<String> collections,
    required BumpTags bump,
    this.minInterval = const Duration(seconds: 10),
    CrateStackErrors errors = const CrateStackErrors([]),
    String? Function()? scope,
    WipeGenerations? wipes,
    LocalStore? store,
  }) : _wipes = wipes ?? WipeGenerations(),
       _rows = rows,
       _rowSync = rowSync,
       _intents = intents,
       _collections = collections,
       _bump = bump,
       _errors = errors,
       _scope = scope,
       _store = store;

  final OwnedRows _rows;
  final RowSync? _rowSync;
  final IntentQueue _intents;
  final List<String> _collections;
  final BumpTags _bump;
  final CrateStackErrors _errors;

  /// The account a run belongs to; a run whose account changed stops without touching the new one.
  final String? Function()? _scope;
  final WipeGenerations _wipes;
  final LocalStore? _store;

  /// A sync caused by a signal (resume, reconnect, tick) within this long of the last one that
  /// reached the server does nothing. `start`, `manual` and `push` always run.
  final Duration minInterval;

  Future<SyncReport>? _running;

  /// The one sync queued behind the running one by a push (the dirty bit), or null.
  Future<SyncReport>? _queued;
  DateTime? _lastReached;
  SyncReport? _lastReport;

  /// When this engine last reached the server, or null before any sync succeeded.
  DateTime? get lastReachedAt => _lastReached;

  /// Single-flight: a call while one runs joins it (the same `Future`). Never throws: the report
  /// says what failed.
  ///
  /// A [SyncReason.push] is the exception (since 0.25.0): the server changed something that the
  /// running sync may already have pulled past, so joining it could lose the change. A push while a
  /// sync runs marks the engine dirty instead, and one more sync runs after it; every push until
  /// that one starts joins it. A burst of pushes during a run gives two runs, never more, and no
  /// timer: the queued run starts from the running one's `then`. A push skips [minInterval].
  @override
  Future<SyncReport> sync(SyncReason reason) {
    final running = _running;
    if (running != null) {
      if (reason == SyncReason.push) return _queued ??= _after(running);
      return running;
    }
    final bySignal =
        reason == SyncReason.resume ||
        reason == SyncReason.reconnect ||
        reason == SyncReason.tick;
    final last = _lastReached;
    if (bySignal &&
        last != null &&
        clock.now().difference(last) < minInterval) {
      return _unlessRecent(reason);
    }
    return _start(_run(reason));
  }

  /// The push sync that runs once [running] ended, for the account of now: if the account changed
  /// or was wiped meanwhile, or this engine was replaced (its `scope` reads null once its provider
  /// is disposed), it does nothing and answers [SyncReport.skipped], which `autoSync` reads as "not
  /// run" (it keeps its last report, and asks the engine that replaced this one instead).
  Future<SyncReport> _after(Future<SyncReport> running) {
    final scope = _scope?.call();
    final generation = scope == null ? 0 : _wipes.of(scope);
    Future<SyncReport> next(Object? _, [StackTrace? _]) {
      _queued = null;
      if (_scope != null &&
          (_scope() != scope ||
              (scope != null && _wipes.of(scope) != generation))) {
        return Future<SyncReport>.value(
          const SyncReport.skipped(SyncReason.push),
        );
      }
      return sync(SyncReason.push);
    }

    return running.then<SyncReport>(next, onError: next);
  }

  Future<SyncReport> _start(Future<SyncReport> run) {
    _running = run;
    void done(Object? _, [StackTrace? _]) {
      if (identical(_running, run)) _running = null;
    }

    run.then<void>(done, onError: done);
    return run;
  }

  /// A signal inside the minimum interval: it runs anyway when the last sync found no network, or
  /// when there is work that the last one did not leave behind (an intent queued, a row edited).
  Future<SyncReport> _unlessRecent(SyncReason reason) {
    return _start(() async {
      if (await _hasNewWork()) return _run(reason);
      return SyncReport.skipped(reason);
    }());
  }

  Future<bool> _hasNewWork() async {
    final last = _lastReport;
    if (last == null ||
        last.failure is CrateStackOffline ||
        last.intents.offline) {
      return true;
    }
    try {
      final undecided = (await _intents.list())
          .where((i) => i.undecided)
          .length;
      if (undecided > last.intents.retained) return true;
      if (_rowSync != null && _collections.isNotEmpty) {
        return (await _rows.dirty(_collections)).isNotEmpty;
      }
    } on Object {
      return true;
    }
    return false;
  }

  CrateStackFailure _failureOf(Object error) {
    final failure = _errors.classify(error);
    if (failure != null) return failure;
    if (kDebugMode) {
      debugPrint(
        'fespalier_cratestack: a sync failed with an error no reader knows: ${error.runtimeType}',
      );
    }
    return const CrateStackUnavailable(status: 0, code: 'unknown');
  }

  Future<SyncReport> _run(SyncReason reason) async {
    final scope = _scope?.call();
    final generation = scope == null ? 0 : _wipes.of(scope);
    // Thrown between steps when the account changed or was wiped: what came back is gone.
    void ensureSameAccount() {
      if (_scope != null &&
          (_scope() != scope ||
              (scope != null && _wipes.of(scope) != generation))) {
        throw const _AccountChanged();
      }
    }

    final changed = <String>{};
    final rolledBack = <RolledBack>[];
    var pushed = 0;
    var pulled = 0;
    var reached = false;
    var offline = false;
    CrateStackFailure? failure;
    final rowSync = _rowSync;
    if (rowSync != null && _collections.isNotEmpty) {
      try {
        final dirty = await _rows.dirty(_collections);
        if (dirty.isNotEmpty) {
          final result = await rowSync.push(dirty);
          reached = true;
          ensureSameAccount();
          pushed = await _apply(result, rolledBack, changed, ensureSameAccount);
        }
      } on _AccountChanged {
        return SyncReport(reason: reason, rolledBack: rolledBack);
      } on Object catch (error) {
        failure = _failureOf(error);
        offline = failure is CrateStackOffline;
        // A refusal or a server failure is an answer: the server was reached.
        reached = reached || !offline;
      }
      if (!offline && failure is! CrateStackSessionEnded) {
        try {
          for (final collection in _collections) {
            pulled += await _pull(
              rowSync,
              collection,
              changed,
              ensureSameAccount,
            );
            reached = true;
          }
        } on _AccountChanged {
          return SyncReport(reason: reason, rolledBack: rolledBack);
        } on Object catch (error) {
          final f = _failureOf(error);
          failure ??= f;
          offline = f is CrateStackOffline;
          reached = reached || !offline;
        }
      }
    }
    var intents = const DrainReport();
    // A push or a pull that met the end of the session: nothing made for it would be accepted,
    // so the intents wait for that account to sign in again, or for the sign-out's wipe.
    if (failure is! CrateStackSessionEnded) {
      try {
        intents = await _intents.drain();
        reached = reached || intents.reachedServer;
      } on Object catch (error) {
        failure ??= _failureOf(error);
      }
    }
    if (intents.offline) failure ??= const CrateStackOffline();
    if (intents.sessionEnded) failure ??= const CrateStackSessionEnded();
    if (changed.isNotEmpty) _bump(changed);
    DateTime? reachedAt;
    if (reached) {
      reachedAt = clock.now();
      _lastReached = reachedAt;
      await _persistLastReachedAt(reachedAt, scope, generation);
    }
    final report = SyncReport(
      reason: reason,
      reachedServer: reached,
      reachedAt: reachedAt,
      pushed: pushed,
      pulled: pulled,
      rolledBack: rolledBack,
      intents: intents,
      failure: failure,
    );
    _lastReport = report;
    return report;
  }

  Future<void> _persistLastReachedAt(
    DateTime at,
    String? scope,
    int generation,
  ) async {
    final store = _store;
    if (store == null || scope == null) return;
    if (_scope != null &&
        (_scope() != scope || _wipes.of(scope) != generation)) {
      return;
    }
    try {
      await store.write(lastReachedAtKey(scope), encodeLastReachedAt(at));
    } on Object {
      // A persistence hiccup must not fail an otherwise completed sync.
    }
  }

  Future<int> _apply(
    PushResult result,
    List<RolledBack> rolledBack,
    Set<String> changed,
    void Function() ensureSameAccount,
  ) async {
    await _rows.adopt(result.accepted);
    ensureSameAccount();
    for (final row in result.accepted) {
      changed.add(row.collection);
    }
    for (final rejection in result.rejected) {
      // Back to the server's version, or gone: the local edit is undone, and said to be.
      await _rows.discard(rejection.collection, rejection.id);
      ensureSameAccount();
      final server = rejection.server;
      if (server != null) await _rows.adopt([server]);
      ensureSameAccount();
      changed.add(rejection.collection);
      rolledBack.add(
        RolledBack(
          collection: rejection.collection,
          id: rejection.id,
          code: rejection.code,
        ),
      );
    }
    return result.accepted.length;
  }

  Future<int> _pull(
    RowSync rowSync,
    String collection,
    Set<String> changed,
    void Function() ensureSameAccount,
  ) async {
    var cursor = await _rows.cursor(collection);
    var count = 0;
    while (true) {
      final page = await rowSync.pull(collection, cursor);
      ensureSameAccount();
      if (page.rows.isNotEmpty) {
        count += await _rows.adopt(page.rows);
        ensureSameAccount();
        changed.add(collection);
      }
      final next = page.nextCursor;
      if (next != null) {
        await _rows.setCursor(collection, next);
        ensureSameAccount();
      }
      // A server that says "more" and gives the same cursor would otherwise be asked forever.
      if (!page.hasMore || next == null || next == cursor) return count;
      cursor = next;
    }
  }

  /// Push only, awaited: for an action that needs its rows on the server before the server
  /// decides (a checkout that names a row made offline). Unlike [sync] it throws: a
  /// `CrateStackOffline` is the honest answer to "are they there?". Waits for a running sync, and
  /// for the one a push queued behind it, first; while it pushes, it is the engine's running
  /// operation, so no sync starts alongside it (a signal joins it; a push queues behind it).
  Future<PushResult> push() async {
    while (true) {
      final pending = _running ?? _queued;
      if (pending == null) break;
      // These futures never fail (`sync` never throws); the handler keeps the loop alive if one ever does.
      await pending.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    }
    final held = Completer<SyncReport>();
    _running = held.future;
    var pushed = 0;
    CrateStackFailure? failure;
    try {
      final result = await _pushOnly();
      pushed = result.accepted.length;
      return result;
    } on CrateStackFailure catch (error) {
      failure = error;
      rethrow;
    } finally {
      // Free before the report is out, so that a caller that continues after this call finds the
      // engine idle (a `then` registered on the future would run a turn later).
      if (identical(_running, held.future)) _running = null;
      final reached =
          pushed > 0 || (failure != null && failure is! CrateStackOffline);
      final reachedAt = reached ? (_lastReached ?? clock.now()) : null;
      if (reached && _lastReached == null) _lastReached = reachedAt;
      held.complete(
        SyncReport(
          reason: SyncReason.manual,
          reachedServer: reached,
          reachedAt: reachedAt,
          pushed: pushed,
          failure: failure,
        ),
      );
    }
  }

  Future<PushResult> _pushOnly() async {
    final rowSync = _rowSync;
    if (rowSync == null || _collections.isEmpty) return const PushResult();
    final dirty = await _rows.dirty(_collections);
    if (dirty.isEmpty) return const PushResult();
    final scope = _scope?.call();
    final generation = scope == null ? 0 : _wipes.of(scope);
    final PushResult result;
    try {
      result = await rowSync.push(dirty);
    } on Object catch (error, stackTrace) {
      final failure = _errors.classify(error);
      if (failure == null) rethrow;
      Error.throwWithStackTrace(failure, stackTrace);
    }
    void ensure() {
      if (_scope != null &&
          (_scope() != scope ||
              (scope != null && _wipes.of(scope) != generation))) {
        throw const _AccountChanged();
      }
    }

    final changed = <String>{};
    try {
      ensure();
      await _apply(result, [], changed, ensure);
    } on _AccountChanged {
      return result;
    }
    final reachedAt = clock.now();
    _lastReached = reachedAt;
    await _persistLastReachedAt(reachedAt, scope, generation);
    if (changed.isNotEmpty) _bump(changed);
    return result;
  }
}

/// What stops a run whose account changed.
final class _AccountChanged implements Exception {
  const _AccountChanged();
}

/// The engine of the current account: owned rows, the app's [rowSync] and the intent queue. A new
/// account gets a new engine, and a run of the old one stops without touching the new account.
final syncEngine = Provider<SyncEngine>((ref) {
  final scope = ref.watch(crateStackScope);
  return SyncEngine(
    rows: ref.watch(ownedRows),
    rowSync: ref.watch(rowSync),
    intents: ref.watch(intentQueue),
    collections: ref.watch(syncCollections),
    bump: ref.watch(crateStackBump),
    errors: ref.watch(crateStackErrors),
    scope: () => ref.mounted ? scope : null,
    wipes: ref.watch(crateStackWipes),
    store: ref.watch(localStore),
  );
});

/// What `autoSync` runs: the [syncEngine]. Override it with an app's own [SyncRunner] when
/// something else syncs (a Rust core), and keep `autoSync`, the triggers and `Served`.
final syncRunner = Provider<SyncRunner>((ref) => ref.watch(syncEngine));
