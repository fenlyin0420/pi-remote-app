import 'package:app/pairing/storage.dart';
import 'package:app/protocol/protocol.dart';
import 'package:app/ui/home/widgets/session_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _peer = PeerRecord(
  remoteEpk: 'epk_home',
  sessionName: 'pi',
  relayUrl: 'ws://relay',
  pairedAt: '2026-01-01T00:00:00Z',
);

void _noop() {}

void main() {
  testWidgets('tiles show the provider only for its own room', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              SessionTile(
                peer: _peer,
                isLive: true,
                onOpen: _noop,
                room: RoomInfo(
                  roomId: 'explicit',
                  startedAt: 1,
                  model: 'Shared',
                  modelProvider: 'provider-a',
                  modelId: 'id-a',
                ),
              ),
              SessionTile(
                peer: _peer,
                isLive: true,
                onOpen: _noop,
                room: RoomInfo(roomId: 'legacy', startedAt: 1, model: 'Shared'),
              ),
            ],
          ),
        ),
      ),
    );
    expect(find.text('Shared · provider-a'), findsOneWidget);
    expect(find.text('Shared'), findsOneWidget);
  });
}
