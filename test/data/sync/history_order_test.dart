// Regression tests for the 2026-12-20 phone report: turns shaped like
// `thinking,toolCall` / `thinking,text,toolCall` / `thinking,text` came back
// scrambled or with the answer bubble missing. Two merge holes:
//  - a delta reply with no stored frontier cut the whole box as "already
//    replayed", so its copies piled on top of the live rows instead of
//    folding into them (doubled tail, tool rows missing from the copy);
//  - a full replay answered on an empty buffer (fresh session, nothing
//    persisted yet) erased the live rows of the in-flight turn, truncating
//    the transcript at a tool card with no answer after it.

import 'dart:async';
import 'dart:io';

import 'package:app/data/local/boxes.dart';
import 'package:app/data/local/records/message_record.dart';
import 'package:app/data/sync/sync_service.dart';
import 'package:app/data/transport/channel.dart';
import 'package:app/data/transport/connection_manager.dart';
import 'package:app/pairing/storage.dart';
import 'package:app/protocol/protocol.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

class _FakeChannel implements IChannel, IControlLink {
  final _ctrl = StreamController<ServerMessage>.broadcast();
  final _control = StreamController<ControlInbound>.broadcast();
  final List<ClientMessage> sent = [];
  @override
  Stream<ServerMessage> get serverMessages => _ctrl.stream;
  @override
  Stream<ControlInbound> get controlFrames => _control.stream;
  @override
  Future<void> send(ClientMessage msg) async => sent.add(msg);
  @override
  void sendControl(Map<String, dynamic> json) {}
  @override
  Future<void> close() async {
    await _ctrl.close();
    await _control.close();
  }

  void push(ServerMessage m) => _ctrl.add(m);
}

class _FakeStorage extends PairingStorage {
  @override
  Future<List<PeerRecord>> listPeers() async => const [];
}

int _counter = 0;
late Directory _dir;

Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 30));

void main() {
  setUpAll(() async {
    _dir = Directory.systemTemp.createTempSync('rp_order_');
    await LocalBoxes.initForTest(_dir.path);
  });
  tearDownAll(() async {
    await Hive.close();
    await _dir.delete(recursive: true);
  });

  Future<
      ({ConnectionManager conn, _FakeChannel ch, SyncService sync, String epk})
    >
  setup() async {
    final ch = _FakeChannel();
    final conn = ConnectionManager(
      factory: (_, _) async => ch,
      storage: _FakeStorage(),
      emitDebounce: Duration.zero,
    );
    final boxes = LocalBoxes();
    final sync = SyncService(conn, boxes);
    final epk = 'epk_order_${++_counter}';
    conn.adopt(
      ch,
      PeerRecord(
        remoteEpk: epk,
        sessionName: 'Pi',
        relayUrl: 'ws://localhost',
        pairedAt: '2026-01-01T00:00:00Z',
      ),
    );
    await _settle();
    return (conn: conn, ch: ch, sync: sync, epk: epk);
  }

  List<MessageRecord> messages(String epk, [String room = 'main']) {
    final box = LocalBoxes().openMsgsBox(epk, room);
    final out = [
      for (final v in box.values)
        MessageRecord.fromJson((v as Map).cast<String, dynamic>()),
    ];
    out.sort((a, b) => a.seq.compareTo(b.seq));
    return out;
  }

  String label(MessageRecord r) =>
      r.role == MsgRole.tool ? '[${r.tool?.toolCallId}]' : r.text;
  String dump(List<MessageRecord> rows) =>
      rows.map(label).join(' | ');

  test('live-only multi-message turn keeps block order', () async {
    final s = await setup();
    await s.sync.sendMessage('q');
    final L = s.ch.sent.whereType<UserMessage>().last.id;
    s.ch.push(UserInput(id: L, text: 'q'));
    s.ch.push(AgentThinking(inReplyTo: L, delta: 'think1'));
    s.ch.push(ToolRequest(toolCallId: 'c1', tool: 'bash', args: const {}));
    s.ch.push(ToolResult(toolCallId: 'c1', result: 'out1'));
    s.ch.push(AgentThinking(inReplyTo: L, delta: 'think2'));
    s.ch.push(AgentChunk(inReplyTo: L, delta: 'ans2'));
    s.ch.push(ToolRequest(toolCallId: 'c2', tool: 'bash', args: const {}));
    s.ch.push(ToolResult(toolCallId: 'c2', result: 'out2'));
    s.ch.push(AgentThinking(inReplyTo: L, delta: 'think3'));
    s.ch.push(AgentChunk(inReplyTo: L, delta: 'ans3'));
    s.ch.push(AgentDone(inReplyTo: L));
    await _settle();
    final rows = messages(s.epk);
    debugPrint('LIVE-ONLY: ${dump(rows)}');
    expect(
      rows.map(label).toList(),
      ['q', 'think1', '[c1]', 'think2', 'ans2', '[c2]', 'think3', 'ans3'],
    );
    expect(
      rows.map((r) => r.role).toList(),
      [
        MsgRole.user,
        MsgRole.thinking,
        MsgRole.tool,
        MsgRole.thinking,
        MsgRole.assistant,
        MsgRole.tool,
        MsgRole.thinking,
        MsgRole.assistant,
      ],
    );
    s.conn.dispose();
    s.sync.dispose();
  });

  test('delta reply mid-turn keeps order and does not double', () async {
    final s = await setup();
    s.ch.push(
      SessionHistory(
        inReplyTo: 'sync0',
        sessionStartedAt: 100,
        events: const [UserInputEvt(ts: 10, id: 'sync_10', text: 'base')],
        eos: true,
        cursor: '100:aaaa',
      ),
    );
    await _settle();
    final req = _askForSync(s.ch, s.sync);
    await s.sync.sendMessage('q');
    final L = s.ch.sent.whereType<UserMessage>().last.id;
    s.ch.push(UserInput(id: L, text: 'q'));
    s.ch.push(AgentThinking(inReplyTo: L, delta: 'think1'));
    s.ch.push(ToolRequest(toolCallId: 'c1', tool: 'bash', args: const {}));
    s.ch.push(ToolResult(toolCallId: 'c1', result: 'out1'));
    s.ch.push(AgentThinking(inReplyTo: L, delta: 'think2'));
    s.ch.push(AgentChunk(inReplyTo: L, delta: 'ans2'));
    await _settle();
    // Replay lands inside the turn: it re-delivers M1 + M2 (text already on
    // disk live), while M2's tool and M3 are still streaming.
    s.ch.push(
      SessionHistory(
        inReplyTo: req,
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 20, id: 'sync_20', text: 'q'),
          AgentThinkingEvt(ts: 21, inReplyTo: 'sync_20', text: 'think1'),
          ToolRequestEvt(ts: 22, toolCallId: 'c1', tool: 'bash', args: {}),
          ToolResultEvt(ts: 23, toolCallId: 'c1', result: 'out1'),
          AgentThinkingEvt(ts: 24, inReplyTo: 'sync_20', text: 'think2'),
          AgentMessageEvt(ts: 25, inReplyTo: 'sync_20', text: 'ans2'),
        ],
        eos: true,
        isDelta: true,
        cursor: '100:bbbb',
      ),
    );
    await _settle();
    s.ch.push(ToolRequest(toolCallId: 'c2', tool: 'bash', args: const {}));
    s.ch.push(ToolResult(toolCallId: 'c2', result: 'out2'));
    s.ch.push(AgentThinking(inReplyTo: L, delta: 'think3'));
    s.ch.push(AgentChunk(inReplyTo: L, delta: 'ans3'));
    s.ch.push(AgentDone(inReplyTo: L));
    await _settle();
    final rows = messages(s.epk);
    debugPrint('DELTA-MID: ${dump(rows)}');
    expect(
      rows.map(label).toList(),
      ['base', 'q', 'think1', '[c1]', 'think2', 'ans2', '[c2]', 'think3', 'ans3'],
    );
    s.conn.dispose();
    s.sync.dispose();
  });

  test('delta reply after done keeps order and does not double', () async {
    final s = await setup();
    await s.sync.sendMessage('q');
    final L = s.ch.sent.whereType<UserMessage>().last.id;
    s.ch.push(UserInput(id: L, text: 'q'));
    s.ch.push(AgentThinking(inReplyTo: L, delta: 'think1'));
    s.ch.push(ToolRequest(toolCallId: 'c1', tool: 'bash', args: const {}));
    s.ch.push(ToolResult(toolCallId: 'c1', result: 'out1'));
    s.ch.push(AgentThinking(inReplyTo: L, delta: 'think2'));
    s.ch.push(AgentChunk(inReplyTo: L, delta: 'ans2'));
    s.ch.push(ToolRequest(toolCallId: 'c2', tool: 'bash', args: const {}));
    s.ch.push(ToolResult(toolCallId: 'c2', result: 'out2'));
    s.ch.push(AgentThinking(inReplyTo: L, delta: 'think3'));
    s.ch.push(AgentChunk(inReplyTo: L, delta: 'ans3'));
    s.ch.push(AgentDone(inReplyTo: L));
    await _settle();
    final req = _askForSync(s.ch, s.sync);
    s.ch.push(
      SessionHistory(
        inReplyTo: req,
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 20, id: 'sync_20', text: 'q'),
          AgentThinkingEvt(ts: 21, inReplyTo: 'sync_20', text: 'think1'),
          ToolRequestEvt(ts: 22, toolCallId: 'c1', tool: 'bash', args: {}),
          ToolResultEvt(ts: 23, toolCallId: 'c1', result: 'out1'),
          AgentThinkingEvt(ts: 24, inReplyTo: 'sync_20', text: 'think2'),
          AgentMessageEvt(ts: 25, inReplyTo: 'sync_20', text: 'ans2'),
          ToolRequestEvt(ts: 26, toolCallId: 'c2', tool: 'bash', args: {}),
          ToolResultEvt(ts: 27, toolCallId: 'c2', result: 'out2'),
          AgentThinkingEvt(ts: 28, inReplyTo: 'sync_20', text: 'think3'),
          AgentMessageEvt(ts: 29, inReplyTo: 'sync_20', text: 'ans3'),
        ],
        eos: true,
        isDelta: true,
        cursor: '100:cccc',
      ),
    );
    await _settle();
    final rows = messages(s.epk);
    debugPrint('DELTA-AFTER: ${dump(rows)}');
    expect(
      rows.map(label).toList(),
      ['q', 'think1', '[c1]', 'think2', 'ans2', '[c2]', 'think3', 'ans3'],
      reason: 'the re-delivered prefix must fold, not pile on',
    );
    s.conn.dispose();
    s.sync.dispose();
  });
}

String _askForSync(_FakeChannel ch, SyncService sync) {
  ch.sent.clear();
  sync.requestSync();
  return ch.sent.whereType<SessionSync>().single.id;
}