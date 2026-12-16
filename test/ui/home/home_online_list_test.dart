// Home lists the sessions that are LIVE on the relay — no All/Offline
// tabs, no per-tab empty state. Harness: the real HomeViewModel over a
// fake PairingStorage + a controllable ConnectionManager, like
// home_viewmodel_test.

import 'dart:async';

import 'package:app/data/preferences/preferences.dart';
import 'package:app/data/transport/channel.dart';
import 'package:app/data/transport/connection_manager.dart';
import 'package:app/domain/contracts/apk_installer.dart';
import 'package:app/domain/contracts/dismissed_update_store.dart';
import 'package:app/domain/contracts/update_checker.dart';
import 'package:app/pairing/storage.dart';
import 'package:app/protocol/protocol.dart';
import 'package:app/routing/adaptive.dart';
import 'package:app/ui/home/home_page.dart';
import 'package:app/ui/home/viewmodels/home_viewmodel.dart';
import 'package:app/ui/update/viewmodels/update_banner_viewmodel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

const _peer = PeerRecord(
  remoteEpk: 'epk_A',
  sessionName: 'Pi A',
  relayUrl: 'ws://localhost',
  pairedAt: '2026-01-01T00:00:00Z',
);

class _FakeStorage extends PairingStorage {
  List<PeerRecord> peers;
  _FakeStorage(this.peers);

  @override
  Future<List<PeerRecord>> listPeers() async => List.of(peers);

  @override
  Future<void> savePeer(PeerRecord r) async {
    peers = [r, ...peers.where((p) => p.remoteEpk != r.remoteEpk)];
  }

  @override
  Future<void> deletePeer(String epk) async {
    peers = peers.where((p) => p.remoteEpk != epk).toList();
  }

  @override
  Future<void> saveRooms(String epk, List<PersistedRoom> rooms) async {}
  @override
  Future<List<PersistedRoom>> loadRooms(String epk) async => const [];
  @override
  Future<void> deleteRooms(String epk) async {}
}

class _FakeSecureStorage implements FlutterSecureStorage {
  final Map<String, String> _store = {};
  @override
  Future<String?> read({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => _store[key];
  @override
  Future<void> write({
    required String key,
    required String? value,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (value == null) {
      _store.remove(key);
    } else {
      _store[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => _store.remove(key);
  @override
  Future<Map<String, String>> readAll({
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => Map.from(_store);
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// Lets a test inject relay control frames (room_announced / …) into a
/// real ConnectionManager.
class _ControllableChannel implements IChannel, IControlLink {
  final _serverCtrl = StreamController<ServerMessage>.broadcast();
  final _controlCtrl = StreamController<ControlInbound>.broadcast();

  @override
  Stream<ServerMessage> get serverMessages => _serverCtrl.stream;
  @override
  Stream<ControlInbound> get controlFrames => _controlCtrl.stream;
  @override
  Future<void> send(ClientMessage msg) async {}
  @override
  void sendControl(Map<String, dynamic> json) {}
  @override
  Future<void> close() async {
    await _serverCtrl.close();
    await _controlCtrl.close();
  }

  void pushControl(ControlInbound m) => _controlCtrl.add(m);
}

class _NoopUpdateChecker implements UpdateChecker {
  @override
  Future<UpdateQuery> fetchLatest({bool force = false}) async =>
      const UpdateQueryUnreachable();
}

class _NoopDismissedStore implements DismissedUpdateStore {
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

/// Pumps the real HomePage on a phone-sized viewport with one paired Pi
/// and the given relay frames, runs [body], then tears the
/// ConnectionManager down INSIDE the test body — its watchdog/ping
/// periodic timers would otherwise fail the `!timersPending` invariant
/// (tearDown runs too late).
Future<void> withPairedHome(
  WidgetTester tester,
  List<ControlInbound> frames,
  Future<void> Function(HomeViewModel vm) body,
) async {
  final ch = _ControllableChannel();
  final storage = _FakeStorage([_peer]);
  final conn = ConnectionManager(
    factory: (_, _) async => ch,
    storage: storage,
    emitDebounce: Duration.zero,
  );
  final prefs = Preferences(_FakeSecureStorage());
  final vm = HomeViewModel(storage, prefs, conn);
  await conn.connectTo(_peer);
  for (final f in frames) {
    ch.pushControl(f);
  }

  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = const Size(400, 800); // phone → single pane
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<HomeViewModel>.value(value: vm),
        ChangeNotifierProvider<Preferences>.value(value: prefs),
        ChangeNotifierProvider<SessionSelection>.value(
          value: SessionSelection(),
        ),
        ChangeNotifierProvider<ShellLayout>.value(value: ShellLayout()),
        ChangeNotifierProvider<UpdateBannerViewModel>.value(
          value: UpdateBannerViewModel(
            _NoopUpdateChecker(),
            _NoopDismissedStore(),
            _NoopApkInstaller(),
            currentVersion: '0.0.0',
            enabled: false, // Android gate off → banner stays hidden
          ),
        ),
      ],
      child: const MaterialApp(home: HomePage()),
    ),
  );
  await tester.pumpAndSettle();
  try {
    await body(vm);
  } finally {
    vm.dispose();
    conn.dispose();
  }
}

void main() {
  testWidgets('only the live room is listed; no presence tabs', (tester) async {
    await withPairedHome(tester, [
      const RoomAnnounced(
        peer: 'epk_A',
        roomId: 'r1',
        startedAt: 1,
        name: 'room-one',
      ),
      const RoomAnnounced(
        peer: 'epk_A',
        roomId: 'r2',
        startedAt: 2,
        name: 'room-two',
      ),
      const RoomEnded(peer: 'epk_A', roomId: 'r2', sinceTs: 3),
    ], (vm) async {
      expect(find.text('room-one'), findsOneWidget);
      // r2 is cached/offline → out of the online-only list.
      expect(find.text('room-two'), findsNothing);
      // The All/Offline pills are gone.
      expect(find.text('All'), findsNothing);
      expect(find.text('Offline'), findsNothing);
    });
  });

  testWidgets('no live room → the lonely empty state, no tabs', (tester) async {
    await withPairedHome(tester, [
      const RoomAnnounced(peer: 'epk_A', roomId: 'r1', startedAt: 1),
      const RoomEnded(peer: 'epk_A', roomId: 'r1', sinceTs: 2),
    ], (vm) async {
      expect(find.text('Nothing here…'), findsOneWidget);
      expect(find.text('All'), findsNothing);
      expect(find.text('Online'), findsNothing);
      expect(find.text('Offline'), findsNothing);
    });
  });
}