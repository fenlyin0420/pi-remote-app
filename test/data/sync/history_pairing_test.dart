// Regression tests for the "last few messages duplicated or reordered" bug:
// session_sync replies interleave with rows this device wrote live, and the
// merge must fold one into the other instead of piling a second copy on.
//
// Two interleavings broke it:
//  - A FULL replay answered while a turn was in flight: the reply is built on
//    the Pi AFTER the request, so rows written during the round trip can be in
//    it — but the old merge kept every row newer than the request time on top
//    of the reply's own copy of the same rows (duplicated tail).
//  - A DELTA reply re-delivering rows that sit BELOW the frontier (a previous
//    reply could not cover them — their events had not persisted yet): the id
//    fold never recognises a live row's app-side id, so the reply's copy was
//    appended instead of folded (duplicated tail, apparent position swap).

import 'dart:async';
import 'dart:io';

import 'package:app/data/local/boxes.dart';
import 'package:app/data/local/records/message_record.dart';
import 'package:app/data/local/records/session_index_record.dart';
import 'package:app/data/sync/sync_service.dart';
import 'package:app/data/transport/channel.dart';
import 'package:app/data/transport/connection_manager.dart';
import 'package:app/domain/session_state.dart';
import 'package:app/pairing/storage.dart';
import 'package:app/protocol/protocol.dart';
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
    _dir = Directory.systemTemp.createTempSync('rp_pairing_');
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
    final epk = 'epk_pairing_${++_counter}';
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

  SessionIndexRecord? index(String epk) {
    final raw = LocalBoxes().sessionsIndexBox().get('$epk:main');
    return raw is Map
        ? SessionIndexRecord.fromJson(raw.cast<String, dynamic>())
        : null;
  }

  Future<void> waitUntil(bool Function() done) async {
    for (var i = 0; i < 200; i++) {
      if (done()) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(done(), isTrue, reason: 'the condition never held');
  }

  /// Asks for a sync and returns the request id the reply must echo, so the
  /// test controls WHEN the answer lands relative to live frames.
  String askForSync(_FakeChannel ch, SyncService sync) {
    ch.sent.clear();
    sync.requestSync();
    return ch.sent.whereType<SessionSync>().single.id;
  }

  test('a full replay answered mid-turn does not double the tail', () async {
    final s = await setup();
    s.ch.push(
      SessionHistory(
        inReplyTo: 'sync0',
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 10, id: 'sync_10', text: 'base'),
        ],
        eos: true,
        cursor: '100:aaaa',
      ),
    );
    await _settle();

    // Full replay asked for; the turn completes DURING the round trip, so the
    // reply (built after it persisted) re-delivers the very rows now on disk.
    final reqId = askForSync(s.ch, s.sync);
    await s.sync.sendMessage('q2');
    final localId = s.ch.sent.whereType<UserMessage>().last.id;
    s.ch.push(UserInput(id: localId, text: 'q2'));
    s.ch.push(AgentChunk(inReplyTo: localId, delta: 'a2'));
    s.ch.push(AgentDone(inReplyTo: localId));
    await _settle();
    expect(messages(s.epk).length, 3);

    s.ch.push(
      SessionHistory(
        inReplyTo: reqId,
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 10, id: 'sync_10', text: 'base'),
          UserInputEvt(ts: 20, id: 'sync_20', text: 'q2'),
          AgentMessageEvt(ts: 21, inReplyTo: 'sync_20', text: 'a2'),
        ],
        eos: true,
        cursor: '100:cccc',
      ),
    );
    await _settle();
    final after = messages(s.epk);
    expect(
      after.map((r) => r.text),
      ['base', 'q2', 'a2'],
      reason: 'rows written during the round trip must not double',
    );
    s.conn.dispose();
    s.sync.dispose();
  });

  test('a full replay mid-turn keeps the answer the reply could not see', () async {
    final s = await setup();
    s.ch.push(
      SessionHistory(
        inReplyTo: 'sync0',
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 10, id: 'sync_10', text: 'base'),
        ],
        eos: true,
        cursor: '100:aaaa',
      ),
    );
    await _settle();

    // The reply is built after the question persisted but BEFORE the answer:
    // it carries the question only, while the answer is still streaming.
    final reqId = askForSync(s.ch, s.sync);
    await s.sync.sendMessage('q3');
    final localId = s.ch.sent.whereType<UserMessage>().last.id;
    s.ch.push(UserInput(id: localId, text: 'q3'));
    s.ch.push(AgentChunk(inReplyTo: localId, delta: 'a3'));
    await _settle();

    s.ch.push(
      SessionHistory(
        inReplyTo: reqId,
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 10, id: 'sync_10', text: 'base'),
          UserInputEvt(ts: 20, id: 'sync_20', text: 'q3'),
        ],
        eos: true,
        cursor: '100:bbbb',
      ),
    );
    await _settle();

    // The answer lands after the reply was built: it stays, once, at the end.
    s.ch.push(AgentDone(inReplyTo: localId));
    await _settle();
    final after = messages(s.epk);
    expect(after.map((r) => r.text), ['base', 'q3', 'a3']);
    expect(after.map((r) => r.role), [
      MsgRole.user,
      MsgRole.user,
      MsgRole.assistant,
    ]);
    s.conn.dispose();
    s.sync.dispose();
  });

  test('a turn a delta reply missed comes back exactly once',
      () async {
    final s = await setup();
    s.ch.push(
      SessionHistory(
        inReplyTo: 'sync0',
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 10, id: 'sync_10', text: 'base'),
          AgentMessageEvt(ts: 11, inReplyTo: 'sync_10', text: 'base reply'),
        ],
        eos: true,
        cursor: '100:aaaa',
      ),
    );
    await _settle();
    expect(messages(s.epk).length, 2);

    // First reply: asked for, answered with nothing — the turn below had not
    // persisted when the Pi built it. Its rows are live-written now, and the
    // frontier must NOT claim them: it covers the reply's own rows only.
    final req1 = askForSync(s.ch, s.sync);
    await s.sync.sendMessage('q');
    final localId = s.ch.sent.whereType<UserMessage>().last.id;
    s.ch.push(UserInput(id: localId, text: 'q'));
    await _settle();
    s.ch.push(
      SessionHistory(
        inReplyTo: req1,
        sessionStartedAt: 100,
        events: const [],
        eos: true,
        isDelta: true,
        cursor: '100:aaaa',
      ),
    );
    await waitUntil(() => index(s.epk)?.syncedRows == 2);

    // The turn completes, then a second reply re-delivers it from the same
    // cursor — the rows the first reply could not cover. They sit past the
    // frontier, so the tail pairing folds this reply's copies into them.
    s.ch.push(AgentChunk(inReplyTo: localId, delta: 'the answer'));
    s.ch.push(AgentDone(inReplyTo: localId));
    await _settle();
    expect(messages(s.epk).length, 4);

    final req2 = askForSync(s.ch, s.sync);
    s.ch.push(
      SessionHistory(
        inReplyTo: req2,
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 20, id: 'sync_20', text: 'q'),
          AgentMessageEvt(ts: 21, inReplyTo: 'sync_20', text: 'the answer'),
        ],
        eos: true,
        isDelta: true,
        cursor: '100:bbbb',
      ),
    );
    await _settle();
    final after = messages(s.epk);
    expect(
      after.map((r) => r.text),
      ['base', 'base reply', 'q', 'the answer'],
      reason: 'the re-delivered turn folds into the rows it re-delivers',
    );
    s.conn.dispose();
    s.sync.dispose();
  });

  test('a delta re-delivering a live row keeps the picture the reply omits',
      () async {
    final s = await setup();
    s.ch.push(
      SessionHistory(
        inReplyTo: 'sync0',
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 10, id: 'sync_10', text: 'base'),
        ],
        eos: true,
        cursor: '100:aaaa',
      ),
    );
    await _settle();

    // A picture goes out; an empty reply lands first (its event had not
    // persisted), so the live row with the picture stays past the frontier.
    final req1 = askForSync(s.ch, s.sync);
    await s.sync.sendMessage(
      'look',
      images: const [MessageImage(data: _squarePng, mime: 'image/png')],
    );
    final localId = s.ch.sent.whereType<UserMessage>().last.id;
    s.ch.push(UserInput(id: localId, text: 'look'));
    await waitUntil(
      () => messages(s.epk).any((r) => r.images.isNotEmpty),
    );
    s.ch.push(
      SessionHistory(
        inReplyTo: req1,
        sessionStartedAt: 100,
        events: const [],
        eos: true,
        isDelta: true,
        cursor: '100:aaaa',
      ),
    );
    await waitUntil(() => index(s.epk)?.syncedRows == 1);

    // The second reply re-delivers the message WITHOUT the payload (the byte
    // budget dropped it) and under the Pi's own id: it must fold into the live
    // row and keep the archived picture, not append a byte-less twin.
    final req2 = askForSync(s.ch, s.sync);
    s.ch.push(
      SessionHistory(
        inReplyTo: req2,
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 20, id: 'sync_20', text: 'look'),
        ],
        eos: true,
        isDelta: true,
        cursor: '100:bbbb',
      ),
    );
    await _settle();
    final looks = messages(s.epk).where((r) => r.text == 'look').toList();
    expect(looks, hasLength(1));
    expect(looks.single.images, hasLength(1));
    expect(looks.single.images.single.blob, isNotNull);
    s.conn.dispose();
    s.sync.dispose();
  });

  test('a full replay keeps a pending bubble the reply cannot describe', () async {
    final s = await setup();
    s.ch.push(
      SessionHistory(
        inReplyTo: 'sync0',
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 10, id: 'sync_10', text: 'base'),
        ],
        eos: true,
        cursor: '100:aaaa',
      ),
    );
    await _settle();

    // The sync is asked for, THEN a message goes out: the reply (built before
    // the message persisted) cannot describe it, and the bubble must survive —
    // its own cursor already points past it, nothing else would re-deliver it.
    final reqId = askForSync(s.ch, s.sync);
    await s.sync.sendMessage('fresh');
    final localId = s.ch.sent.whereType<UserMessage>().last.id;

    s.ch.push(
      SessionHistory(
        inReplyTo: reqId,
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 10, id: 'sync_10', text: 'base'),
        ],
        eos: true,
        cursor: '100:aaaa',
      ),
    );
    await _settle();
    final rows = messages(s.epk);
    expect(rows.map((r) => r.text), ['base', 'fresh']);
    expect(rows.last.pending, isTrue);

    // The echo confirms it; the bubble stays the same row.
    s.ch.push(UserInput(id: localId, text: 'fresh'));
    await _settle();
    final after = messages(s.epk);
    expect(after.map((r) => r.text), ['base', 'fresh']);
    expect(after.last.pending, isFalse);
    s.conn.dispose();
    s.sync.dispose();
  });

  test('a full replay landing before agent_done does not double the answer',
      () async {
    final s = await setup();
    s.ch.push(
      SessionHistory(
        inReplyTo: 'sync0',
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 10, id: 'sync_10', text: 'base'),
        ],
        eos: true,
        cursor: '100:aaaa',
      ),
    );
    await _settle();

    // The Pi persists the message BEFORE the app closes its streaming copy:
    // a reply answered inside that window re-delivers the very text the live
    // bubble is holding. The reply's copy lands first; the agent_done that
    // follows must finalize nothing, not pile a second copy on top.
    final reqId = askForSync(s.ch, s.sync);
    await s.sync.sendMessage('q2');
    final localId = s.ch.sent.whereType<UserMessage>().last.id;
    s.ch.push(UserInput(id: localId, text: 'q2'));
    s.ch.push(AgentChunk(inReplyTo: localId, delta: 'the answer'));
    await _settle();

    s.ch.push(
      SessionHistory(
        inReplyTo: reqId,
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 10, id: 'sync_10', text: 'base'),
          UserInputEvt(ts: 20, id: 'sync_20', text: 'q2'),
          AgentMessageEvt(ts: 21, inReplyTo: 'sync_20', text: 'the answer'),
        ],
        eos: true,
        cursor: '100:cccc',
      ),
    );
    await _settle();
    expect(
      messages(s.epk).map((r) => r.text),
      ['base', 'q2', 'the answer'],
    );
    expect(s.sync.streaming, isNull,
        reason: 'the open segment IS the reply row — it must close with it');

    s.ch.push(AgentDone(inReplyTo: localId));
    await _settle();
    expect(
      messages(s.epk).map((r) => r.text),
      ['base', 'q2', 'the answer'],
      reason: 'agent_done after the replay must not append a second copy',
    );
    s.conn.dispose();
    s.sync.dispose();
  });

  test('reasoning still open when its block is replayed does not double',
      () async {
    final s = await setup();
    s.ch.push(
      SessionHistory(
        inReplyTo: 'sync0',
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 10, id: 'sync_10', text: 'base'),
        ],
        eos: true,
        cursor: '100:aaaa',
      ),
    );
    await _settle();

    final reqId = askForSync(s.ch, s.sync);
    await s.sync.sendMessage('q4');
    final localId = s.ch.sent.whereType<UserMessage>().last.id;
    s.ch.push(UserInput(id: localId, text: 'q4'));
    // The live block is full; the replay comes back capped (the Pi's 16 KiB
    // budget) — the same pairing the history path uses, on the live side.
    const full = 'think hard about the answer';
    const capped = 'think hard about…[thinking truncated]';
    s.ch.push(AgentThinking(inReplyTo: localId, delta: full));
    await _settle();

    s.ch.push(
      SessionHistory(
        inReplyTo: reqId,
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 10, id: 'sync_10', text: 'base'),
          UserInputEvt(ts: 20, id: 'sync_20', text: 'q4'),
          AgentThinkingEvt(ts: 21, inReplyTo: 'sync_20', text: capped),
        ],
        eos: true,
        cursor: '100:dddd',
      ),
    );
    await _settle();
    s.ch.push(AgentDone(inReplyTo: localId));
    await _settle();

    final rows = messages(s.epk);
    final reasoning = rows.where((r) => r.role == MsgRole.thinking).toList();
    expect(reasoning.length, 1, reason: 'the block must not double');
    expect(
      reasoning.single.text,
      full,
      reason: 'the uncapped live copy wins over the capped replay',
    );
    s.conn.dispose();
    s.sync.dispose();
  });

  test('a lost agent_done leaves no fragment behind the re-synced answer',
      () async {
    final s = await setup();
    s.ch.push(
      SessionHistory(
        inReplyTo: 'sync0',
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 10, id: 'sync_10', text: 'base'),
        ],
        eos: true,
        cursor: '100:aaaa',
      ),
    );
    await _settle();

    // The connection drops mid-answer: only 'partial' made it to the device,
    // agent_done never arrives. The re-sync brings the whole message.
    final reqId = askForSync(s.ch, s.sync);
    await s.sync.sendMessage('q5');
    final localId = s.ch.sent.whereType<UserMessage>().last.id;
    s.ch.push(UserInput(id: localId, text: 'q5'));
    s.ch.push(AgentChunk(inReplyTo: localId, delta: 'partial'));
    await _settle();

    s.ch.push(
      SessionHistory(
        inReplyTo: reqId,
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 10, id: 'sync_10', text: 'base'),
          UserInputEvt(ts: 20, id: 'sync_20', text: 'q5'),
          AgentMessageEvt(ts: 21, inReplyTo: 'sync_20', text: 'partial and more'),
        ],
        eos: true,
        cursor: '100:eeee',
      ),
    );
    await _settle();
    expect(s.sync.streaming, isNull,
        reason: 'the fragment IS the replay row — it must close with it');

    // A late agent_done (the frame was only delayed, not lost) must not
    // resurrect the fragment below the full answer.
    s.ch.push(AgentDone(inReplyTo: localId));
    await _settle();
    expect(
      messages(s.epk).map((r) => r.text),
      ['base', 'q5', 'partial and more'],
    );
    s.conn.dispose();
    s.sync.dispose();
  });

  test('a new turn\'s cursor never drops the previous turn\'s open segment',
      () async {
    final s = await setup();

    // A turn the phone did not start (desktop/TUI): its text streams in with
    // no echo of its own. In the meta-lag window the phone sends a message of
    // its own, and that echo's cursor re-seed arrives while the OTHER turn's
    // segment is still open — it must close into a row, not be replaced.
    s.ch.push(AgentChunk(inReplyTo: 'desktop-turn', delta: 'the desktop answer'));
    await _settle();

    await s.sync.sendMessage('mine');
    final localId = s.ch.sent.whereType<UserMessage>().last.id;
    s.ch.push(UserInput(id: localId, text: 'mine'));
    await _settle();

    final rows = messages(s.epk);
    final answers =
        rows.where((r) => r.text == 'the desktop answer').length;
    expect(
      answers,
      1,
      reason: 'the open segment is persisted exactly once, never dropped',
    );
    expect(rows.any((r) => r.role == MsgRole.user && r.text == 'mine'), isTrue);
    s.conn.dispose();
    s.sync.dispose();
  });

  test('a truncated live answer is replaced by the reply\'s whole one',
      () async {
    final s = await setup();
    s.ch.push(
      SessionHistory(
        inReplyTo: 'sync0',
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 10, id: 'sync_10', text: 'base'),
        ],
        eos: true,
        cursor: '100:aaaa',
      ),
    );
    await _settle();

    // The connection drops mid-answer: only 'partial' made it to the device
    // and its turn ended there; the re-sync below carries the whole message.
    final reqId = askForSync(s.ch, s.sync);
    await s.sync.sendMessage('q6');
    final localId = s.ch.sent.whereType<UserMessage>().last.id;
    s.ch.push(UserInput(id: localId, text: 'q6'));
    s.ch.push(AgentChunk(inReplyTo: localId, delta: 'partial'));
    s.ch.push(AgentDone(inReplyTo: localId));
    await _settle();
    expect(messages(s.epk).map((r) => r.text), ['base', 'q6', 'partial']);

    s.ch.push(
      SessionHistory(
        inReplyTo: reqId,
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 10, id: 'sync_10', text: 'base'),
          UserInputEvt(ts: 20, id: 'sync_20', text: 'q6'),
          AgentMessageEvt(ts: 21, inReplyTo: 'sync_20', text: 'partial and more'),
        ],
        eos: true,
        cursor: '100:ffff',
      ),
    );
    await _settle();
    expect(
      messages(s.epk).map((r) => r.text),
      ['base', 'q6', 'partial and more'],
      reason: 'the truncated row is claimed by the whole one, not doubled',
    );
    s.conn.dispose();
    s.sync.dispose();
  });

  test('a full replay still substitutes rows the reply drops', () async {
    final s = await setup();
    s.ch.push(
      SessionHistory(
        inReplyTo: 'sync0',
        sessionStartedAt: 100,
        events: const [
          UserInputEvt(ts: 10, id: 'sync_10', text: 'old'),
        ],
        eos: true,
        cursor: '100:aaaa',
      ),
    );
    await _settle();

    // A session reset: the new session file holds a different conversation.
    // Rows from the old one must not linger.
    s.ch.push(
      SessionHistory(
        inReplyTo: 'sync1',
        sessionStartedAt: 200,
        events: const [
          UserInputEvt(ts: 30, id: 'sync_30', text: 'new session'),
        ],
        eos: true,
        cursor: '200:dddd',
      ),
    );
    await _settle();
    final rows = messages(s.epk);
    expect(rows.map((r) => r.text), ['new session']);
    s.conn.dispose();
    s.sync.dispose();
  });
}

// A real 200×200 PNG (1-bit), so `probeImageSize` can read its header.
const _squarePng =
    'iVBORw0KGgoAAAANSUhEUgAAAMgAAADIAQAAAACFI5MzAAAAKElEQVR42u3JoQEAAAgDoOn/'
    'P2u1+AFUavLoGGOMMcYYY4wxxhhjzLUvnQKPTWDWfAAAAABJRU5ErkJggg==';