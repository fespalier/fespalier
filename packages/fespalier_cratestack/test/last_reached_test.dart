import 'dart:io';

import 'package:clock/clock.dart';
import 'package:fespalier/fespalier.dart';
import 'package:fespalier_cratestack/fespalier_cratestack.dart';
import 'package:fespalier_cratestack/hive.dart';
import 'package:fespalier_cratestack/testing.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

class _StatusProbe extends ConsumerWidget {
  const _StatusProbe();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(autoSync);
    return const SizedBox();
  }
}

void main() {
  test(
    'SyncEngine records reachedAt and preserves lastReachedAt offline',
    () async {
      var now = DateTime.utc(2026, 12, 17, 8, 0, 0);
      await withClock(Clock(() => now), () async {
        final server = FakeRowServer();
        final store = InMemoryLocalStore();
        final transport = FakeCrateStackTransport();
        final container = containerFor(
          transport: transport,
          store: store,
          rowServer: server,
          collections: const ['notes'],
          scope: 'u1',
        );

        final engine = container.read(syncEngine);
        expect(engine.lastReachedAt, isNull);

        final first = await engine.sync(SyncReason.manual);
        expect(first.reachedServer, isTrue);
        expect(first.reachedAt, now);
        expect(engine.lastReachedAt, now);

        // Move clock forward and go offline: lastReachedAt must remain at t0.
        final firstTime = now;
        now = now.add(const Duration(hours: 4));
        server.offline = true;
        transport.offline = true;

        final second = await engine.sync(SyncReason.manual);
        expect(second.reachedServer, isFalse);
        expect(second.reachedAt, isNull);
        expect(engine.lastReachedAt, firstTime);
      });
    },
  );

  testWidgets(
    'SyncStatus.lastReachedAt survives offline syncs and restarts via LocalStore',
    (tester) async {
      var now = DateTime.utc(2026, 12, 17, 9, 0, 0);
      final store = InMemoryLocalStore();
      final server = FakeRowServer();
      final transport = FakeCrateStackTransport();

      await withClock(Clock(() => now), () async {
        // Session 1: online start sync succeeds at 09:00 UTC.
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              ...crateStackTestOverrides(
                transport: transport,
                store: store,
                rowServer: server,
                collections: const ['notes'],
                scope: 'user-a',
                lifecycle: true,
              ),
              syncTicker.overrideWith(ManualSyncTicker.new),
            ],
            child: const Directionality(
              textDirection: TextDirection.ltr,
              child: _StatusProbe(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        var container = ProviderScope.containerOf(
          tester.element(find.byType(_StatusProbe)),
        );
        expect(container.read(autoSync).last!.reachedServer, isTrue);
        expect(container.read(autoSync).lastReachedAt, now);

        // Session stays open, network drops 5 hours later: lastReachedAt stays 09:00 UTC.
        final t0 = now;
        now = now.add(const Duration(hours: 5));
        server.offline = true;
        transport.offline = true;
        (container.read(syncTicker.notifier) as ManualSyncTicker).tick();
        await tester.pump();
        await tester.pump();
        await tester.pump();

        var status = container.read(autoSync);
        expect(status.last!.reachedServer, isFalse);
        expect(status.lastReachedAt, t0);

        // Unmount app (simulated restart) while still offline.
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(milliseconds: 1));

        // Session 2: cold start completely offline with the same LocalStore.
        now = now.add(const Duration(hours: 1));
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              ...crateStackTestOverrides(
                transport: transport,
                store: store,
                rowServer: server,
                collections: const ['notes'],
                scope: 'user-a',
                lifecycle: true,
              ),
              syncTicker.overrideWith(ManualSyncTicker.new),
            ],
            child: const Directionality(
              textDirection: TextDirection.ltr,
              child: _StatusProbe(),
            ),
          ),
        );
        // Before any sync completes, persisted lastReachedAt is already present.
        container = ProviderScope.containerOf(
          tester.element(find.byType(_StatusProbe)),
        );
        expect(container.read(autoSync).lastReachedAt, t0);

        await tester.pump();
        await tester.pump();
        status = container.read(autoSync);
        expect(status.last!.reachedServer, isFalse);
        expect(status.lastReachedAt, t0);

        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(milliseconds: 1));
      });
    },
  );

  testWidgets('account clear and scope switch isolate lastReachedAt', (
    tester,
  ) async {
    final now = DateTime.utc(2026, 12, 17, 10, 0, 0);
    final store = InMemoryLocalStore();
    final server = FakeRowServer();
    final transport = FakeCrateStackTransport();

    await withClock(Clock(() => now), () async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: crateStackTestOverrides(
            transport: transport,
            store: store,
            rowServer: server,
            collections: const ['notes'],
            scope: 'alice',
            lifecycle: true,
          ),
          child: const Directionality(
            textDirection: TextDirection.ltr,
            child: _StatusProbe(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      final container = ProviderScope.containerOf(
        tester.element(find.byType(_StatusProbe)),
      );
      expect(container.read(autoSync).lastReachedAt, now);

      // Signing out wipes alice's keys, including sync/last_reached_at.
      await container.read(crateStackAccount).clear();
      expect(store.keys('cs/alice/'), isEmpty);

      // Unmount first scope before mounting bob's scope.
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 1));

      await tester.pumpWidget(
        ProviderScope(
          overrides: crateStackTestOverrides(
            transport: transport,
            store: store,
            rowServer: server,
            collections: const ['notes'],
            scope: 'bob',
            lifecycle: true,
            triggers: const SyncTriggers(
              onStart: false,
              onResume: false,
              onReconnect: false,
              onTick: false,
            ),
          ),
          child: const Directionality(
            textDirection: TextDirection.ltr,
            child: _StatusProbe(),
          ),
        ),
      );
      final bobContainer = ProviderScope.containerOf(
        tester.element(find.byType(_StatusProbe)),
      );
      expect(bobContainer.read(autoSync).lastReachedAt, isNull);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 1));
    });
  });

  test('HiveLocalStore persists lastReachedAt across reopen', () async {
    final dir = Directory.systemTemp.createTempSync('fespalier_last_reached');
    addTearDown(() => dir.deleteSync(recursive: true));

    final t0 = DateTime.utc(2026, 12, 17, 12, 30, 0);
    await withClock(Clock(() => t0), () async {
      var hive = await HiveLocalStore.open(
        name: 'sync_ts',
        directory: dir.path,
      );
      final server = FakeRowServer();
      final transport = FakeCrateStackTransport();
      final c1 = containerFor(
        transport: transport,
        store: hive,
        rowServer: server,
        collections: const ['notes'],
        scope: 'u-hive',
      );
      await c1.read(syncEngine).sync(SyncReason.manual);
      c1.dispose();
      await hive.close();

      hive = await HiveLocalStore.open(name: 'sync_ts', directory: dir.path);
      server.offline = true;
      transport.offline = true;
      final c2 = ProviderContainer(
        overrides: crateStackTestOverrides(
          transport: transport,
          store: hive,
          rowServer: server,
          collections: const ['notes'],
          scope: 'u-hive',
          triggers: const SyncTriggers(
            onStart: false,
            onResume: false,
            onReconnect: false,
            onTick: false,
          ),
        ),
      );
      addTearDown(c2.dispose);
      expect(c2.read(autoSync).lastReachedAt, t0);
      await hive.close();
    });
  });

  testWidgets('async LocalStore restores lastReachedAt without race', (
    tester,
  ) async {
    final t0 = DateTime.utc(2026, 12, 17, 14, 0, 0);
    final backing = InMemoryLocalStore();
    backing.write(
      'cs/async-u/sync/last_reached_at',
      '${t0.millisecondsSinceEpoch}',
    );
    final asyncStore = AsyncStore(backing);

    await withClock(Clock(() => t0.add(const Duration(hours: 2))), () async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: crateStackTestOverrides(
            store: asyncStore,
            scope: 'async-u',
            lifecycle: true,
            triggers: const SyncTriggers(
              onStart: false,
              onResume: false,
              onReconnect: false,
              onTick: false,
            ),
          ),
          child: const Directionality(
            textDirection: TextDirection.ltr,
            child: _StatusProbe(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(_StatusProbe)),
      );
      expect(container.read(autoSync).lastReachedAt, t0);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 1));
    });
  });
}
