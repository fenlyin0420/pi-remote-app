// The Home card is the app's whole update surface — this pins the one
// promise it makes: when the checker answers with a newer version, the
// card renders at the top of the room list. The plumbing around it
// (route-level ViewmodelProvider, check on mount, re-check on resume)
// is what a silent "no card" hides, so it gets tested here rather than
// left to the live feed.

import 'package:app/data/preferences/preferences.dart';
import 'package:app/data/transport/connection_manager.dart';
import 'package:app/domain/contracts/apk_installer.dart';
import 'package:app/domain/contracts/dismissed_update_store.dart';
import 'package:app/domain/contracts/update_checker.dart';
import 'package:app/domain/entities/update_info.dart';
import 'package:app/pairing/storage.dart';
import 'package:app/routing/adaptive.dart';
import 'package:app/ui/home/home_page.dart';
import 'package:app/ui/home/viewmodels/home_viewmodel.dart';
import 'package:app/ui/update/viewmodels/update_banner_viewmodel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../../support/fake_secure_storage.dart';

/// Answers every check with the same canned query.
class _FixedUpdateChecker implements UpdateChecker {
  _FixedUpdateChecker(this.result);

  final UpdateQuery result;

  @override
  Future<UpdateQuery> fetchLatest({bool force = false}) async => result;
}

/// Fails the first check with [first] and answers [then] after that —
/// the shape of the launch-time network race the retry exists for.
class _FlakyUpdateChecker implements UpdateChecker {
  _FlakyUpdateChecker(this.first, this.then);

  final UpdateQuery first;
  final UpdateQuery then;
  int _calls = 0;

  @override
  Future<UpdateQuery> fetchLatest({bool force = false}) async =>
      _calls++ == 0 ? first : then;
}

class _NothingDismissed implements DismissedUpdateStore {
  @override
  Future<String?> dismissedVersion() async => null;
  @override
  Future<void> dismiss(String version) async {}
  @override
  Future<void> clear() async {}
}

class _NoopApkInstaller implements ApkInstaller {
  @override
  Future<String> updateDownloadsDir() async => '';
  @override
  Future<bool> canInstall() async => false;
  @override
  Future<void> install(String path) async {}
  @override
  Future<void> openInstallSettings() async {}
  @override
  Future<void> publishToDownloads(String path, String fileName) async {}
}

class _EmptyStorage extends PairingStorage {
  @override
  Future<List<PeerRecord>> listPeers() async => const [];
  @override
  Future<void> savePeer(PeerRecord r) async {}
  @override
  Future<void> deletePeer(String epk) async {}
  @override
  Future<void> saveRooms(String epk, List<PersistedRoom> rooms) async {}
  @override
  Future<List<PersistedRoom>> loadRooms(String epk) async => const [];
  @override
  Future<void> deleteRooms(String epk) async {}
}

/// Pumps the real HomePage with the update banner enabled, a checker
/// pinned to [query] and the app on [currentVersion], runs [body], then
/// tears the ConnectionManager down INSIDE the test body — its watchdog
/// periodic timer would otherwise fail the `!timersPending` invariant
/// (tearDown runs too late). The channel is never connected: Home sits
/// in its no-peer state, which is irrelevant to the banner.
Future<void> pumpHome(
  WidgetTester tester, {
  required UpdateQuery query,
  required String currentVersion,
  required Future<void> Function() body,
}) async {
  final conn = ConnectionManager(
    factory: (_, _) async => throw UnimplementedError(),
    storage: _EmptyStorage(),
    emitDebounce: Duration.zero,
  );
  final prefs = Preferences(FakeSecureStorage());
  final homeVm = HomeViewModel(_EmptyStorage(), prefs, conn);
  final bannerVm = UpdateBannerViewModel(
    _FixedUpdateChecker(query),
    _NothingDismissed(),
    _NoopApkInstaller(),
    currentVersion: currentVersion,
    enabled: true, // the production gate is Platform.isAndroid
  );

  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = const Size(400, 800);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<HomeViewModel>.value(value: homeVm),
        ChangeNotifierProvider<Preferences>.value(value: prefs),
        ChangeNotifierProvider<SessionSelection>.value(
          value: SessionSelection(),
        ),
        ChangeNotifierProvider<ShellLayout>.value(value: ShellLayout()),
        ChangeNotifierProvider<UpdateBannerViewModel>.value(
          value: bannerVm,
        ),
      ],
      child: const MaterialApp(home: HomePage()),
    ),
  );
  await tester.pumpAndSettle();
  try {
    await body();
  } finally {
    homeVm.dispose();
    bannerVm.dispose();
    conn.dispose();
  }
}

UpdateQuery _ok(String version) => UpdateQueryOk(
      UpdateInfo(
        version: version,
        date: '2026-12-18',
        notes: '',
        artifacts: const [],
      ),
    );

void main() {
  testWidgets('a newer release renders the update card on Home',
      (tester) async {
    await pumpHome(
      tester,
      query: _ok('1.12.0'),
      currentVersion: '1.11.1',
      body: () async {
        expect(find.text('Update available'), findsOneWidget);
        expect(find.text('v1.12.0 · tap to install'), findsOneWidget);
      },
    );
  });

  testWidgets('an up-to-date app renders no card', (tester) async {
    await pumpHome(
      tester,
      query: _ok('1.11.1'),
      currentVersion: '1.11.1',
      body: () async {
        expect(find.text('Update available'), findsNothing);
      },
    );
  });

  testWidgets('a failed launch check retries and the card shows up',
      (tester) async {
    // The mount check is the app's first network call; on a phone whose
    // radio is not up yet it answers "unreachable" and the card would
    // never appear. The delayed retry re-asks once.
    final conn = ConnectionManager(
      factory: (_, _) async => throw UnimplementedError(),
      storage: _EmptyStorage(),
      emitDebounce: Duration.zero,
    );
    final prefs = Preferences(FakeSecureStorage());
    final homeVm = HomeViewModel(_EmptyStorage(), prefs, conn);
    final bannerVm = UpdateBannerViewModel(
      _FlakyUpdateChecker(
        const UpdateQueryUnreachable('connection error (update feed)'),
        _ok('1.12.0'),
      ),
      _NothingDismissed(),
      _NoopApkInstaller(),
      currentVersion: '1.11.1',
      enabled: true,
    );

    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 800);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<HomeViewModel>.value(value: homeVm),
          ChangeNotifierProvider<Preferences>.value(value: prefs),
          ChangeNotifierProvider<SessionSelection>.value(
            value: SessionSelection(),
          ),
          ChangeNotifierProvider<ShellLayout>.value(value: ShellLayout()),
          ChangeNotifierProvider<UpdateBannerViewModel>.value(
            value: bannerVm,
          ),
        ],
        child: const MaterialApp(home: HomePage()),
      ),
    );
    await tester.pumpAndSettle();
    try {
      expect(find.text('Update available'), findsNothing);

      await tester.pump(const Duration(seconds: 30)); // the retry delay
      await tester.pumpAndSettle();

      expect(find.text('Update available'), findsOneWidget);
    } finally {
      homeVm.dispose();
      bannerVm.dispose();
      conn.dispose();
    }
  });
}