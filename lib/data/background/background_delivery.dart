import 'dart:async';

import 'package:app/data/preferences/preferences.dart';
import 'package:app/data/transport/channel.dart';
import 'package:app/data/transport/connection_manager.dart';
import 'package:app/domain/contracts/background_notifications.dart';
import 'package:app/domain/contracts/message_notifier.dart';
import 'package:app/domain/contracts/service.dart';
import 'package:app/domain/value_objects/session_label.dart';
import 'package:app/pairing/storage.dart';
import 'package:app/protocol/protocol.dart';
import 'package:app/routing/visible_session.dart';

/// Turns "the agent finished a turn" into a system notification, for as long
/// as the process lives.
///
/// The app is an ordinary backgrounded process: no foreground service, no
/// keep-alive. Banners therefore arrive while the process is running and
/// unfrozen, and stop when Android freezes or stops it in the background —
/// best-effort by design. The turns missed in that window are not lost: the
/// re-sync on the next open puts them back in the chat (see `SyncService`);
/// they just never rang.
///
/// Why notifications come from here and not from the session writer: the
/// writer is bound to the open chat, so it never sees the other workspaces. The
/// transport now surfaces foreign-room frames instead of dropping them, and this
/// is their only consumer.
class BackgroundDelivery extends Service {
  BackgroundDelivery({
    required ConnectionManager connection,
    required MessageNotifier notifier,
    required BackgroundNotifications background,
    required PairingStorage storage,
    required Preferences preferences,
    required VisibleSession visibleSession,
  }) : _connection = connection,
       _notifier = notifier,
       _background = background,
       _storage = storage,
       _preferences = preferences,
       _visibleSession = visibleSession;

  final ConnectionManager _connection;
  final MessageNotifier _notifier;
  final BackgroundNotifications _background;
  final PairingStorage _storage;
  final Preferences _preferences;
  final VisibleSession _visibleSession;

  /// Longest preview kept per room while a turn streams. Only the tail is ever
  /// shown, so a turn that emits megabytes of chunks must not grow forever.
  static const int _previewLimit = 1024;

  /// How much of the preview the banner shows.
  static const int _bodyLimit = 160;

  final _taps = StreamController<NotificationTap>.broadcast();
  StreamSubscription<RoomMessage>? _activitySub;
  StreamSubscription<void>? _tapSub;

  /// Streaming text per `epk|room`, used as the notification body. Cleared on
  /// every finished turn.
  final Map<String, StringBuffer> _previews = <String, StringBuffer>{};

  /// The interactive request each room's banner was posted for, so a later
  /// resolution can clear that banner. One entry per room at most: a room has a
  /// single banner (the notification id is derived from `(epk, room)`).
  final Map<String, String> _pendingRequests = <String, String>{};

  bool _started = false;
  bool _disposed = false;

  /// Whether the feature is armed: switch on, and something paired to reach.
  /// Cached from the last [syncNotifications] so Settings can describe the
  /// feature accurately without re-reading storage itself.
  bool _armed = false;

  /// The notification prompt is asked at most once per app run. Android stops
  /// showing it after a couple of denials anyway; asking on every storage change
  /// would just be noise on the way to that.
  bool _askedForNotifications = false;

  /// Sessions the user tapped, for the router to open.
  Stream<NotificationTap> get taps => _taps.stream;

  /// See [_armed]. True means "there is something to notify about".
  bool get armed => _armed;

  /// Wires up the streams and applies the current switch state. Idempotent;
  /// call once from bootstrap so nothing is missed while the app boots.
  Future<void> start() async {
    if (_started || _disposed) return;
    _started = true;
    _activitySub = _connection.roomMessages.listen(_onRoomMessage);
    _tapSub = _notifier.taps.listen((_) => drainPendingTap());
    // Peers added/removed and the switch itself both change whether there is
    // anything to notify about.
    _storage.addListener(syncNotifications);
    _preferences.addListener(syncNotifications);
    // Opening a chat by hand should clear that room's banner, exactly like a
    // chat app clears it once read.
    _visibleSession.addListener(_onVisibleSessionChanged);
    await syncNotifications();
    // NOTE: a pending tap is deliberately NOT drained here. Bootstrap runs
    // before the router (and before anything listens to [taps]), so draining now
    // would consume a cold-start tap into a stream nobody is listening to yet.
    // The app shell drains it once it can act on it — see `main.dart`.
  }

  /// Pulls a tap the platform is holding (cold start) and forwards it to
  /// [taps]. Safe to call any time; a missing tap is a no-op.
  Future<void> drainPendingTap() async {
    if (_disposed) return;
    final tap = await _notifier.takePendingTap();
    if (tap == null || _disposed) return;
    if (!_taps.isClosed) _taps.add(tap);
  }

  @override
  void dispose() {
    _disposed = true;
    _activitySub?.cancel();
    _tapSub?.cancel();
    _visibleSession.removeListener(_onVisibleSessionChanged);
    _storage.removeListener(syncNotifications);
    _preferences.removeListener(syncNotifications);
    _taps.close();
    super.dispose();
  }

  void _onVisibleSessionChanged() {
    final chat = _visibleSession.chat;
    if (chat == null) return;
    // ignore: unawaited_futures
    _notifier.cancel(epk: chat.epk, roomId: chat.roomId);
  }

  // ---------------------------------------------------------------------------
  // Keeper lifecycle
  // ---------------------------------------------------------------------------

  /// Applies "may the agent notify in the background" to the platform.
  ///
  /// Public because the settings switch drives it directly: the switch writes
  /// the preference and asks for this to be applied in the same turn, rather
  /// than waiting for the listener round-trip. The listeners above call it too,
  /// which makes the double invocation the normal case — the work is idempotent
  /// precisely so that is safe.
  Future<void> syncNotifications() async {
    if (_disposed || !_background.isSupported) return;
    // Nothing paired → nothing to notify about. This is what keeps the prompt
    // from appearing on a fresh install or after a revoke.
    final peers = await _storage.listPeers();
    if (_disposed) return;

    _armed = _preferences.backgroundNotifications && peers.isNotEmpty;

    if (_armed && !_askedForNotifications) {
      // Ask for the notification permission when the feature is armed: this is
      // the one moment the request has obvious context, and it is always in
      // front — Android cannot show this dialog from the background. A prompt
      // with no context is the one users deny by reflex, and without the
      // permission nothing ever posts.
      _askedForNotifications = true;
      if (!await _background.notificationsEnabled()) {
        await _background.requestNotificationPermission();
      }
      if (_disposed) return;
    }

    if (!_armed) {
      // Banners belong to a feature that was switched off or unpaired.
      await _notifier.cancelAll();
    }
  }

  // ---------------------------------------------------------------------------
  // Triggers
  // ---------------------------------------------------------------------------

  void _onRoomMessage(RoomMessage m) {
    final key = '${m.epk}|${m.roomId}';
    switch (m.message) {
      case AgentChunk(:final delta):
        _appendPreview(key, delta);
      case AgentDone():
        // The turn is over — this is the moment worth a banner (the Pi's
        // `agent_end`; `willRetry` retries are not observable here and surface
        // as another chunk burst instead of a finished turn).
        final preview = _takePreview(key);
        // ignore: unawaited_futures
        _notify(m.epk, m.roomId, preview);
      case AgentMessage(:final text):
        // Only produced by a history re-sync (live assistant text arrives as
        // chunks): keep it as the body so a later `agent_done` has something to
        // show even if the chunks were missed while offline.
        _setPreview(key, text);
      case AgentThinking():
        // Reasoning is context, not the answer: it never becomes the banner
        // body (the turn's text — when there is one — does).
        break;
      case ErrorMessage(:final message):
        // A provider failure leaves the app hanging with no reply — the one
        // other thing the user actually wants to be told about.
        _appendPreview(key, message);
        final preview = _takePreview(key);
        // ignore: unawaited_futures
        _notify(m.epk, m.roomId, preview);
      case final ExtensionUiRequest request:
        _onInteractiveRequest(m, request);
      case _:
        // Tool traffic, echoes, sync payloads, presence: nothing to notify on.
        break;
    }
  }

  /// The Pi is *blocked* on an interactive request. Unlike a finished turn, no
  /// further frame is coming until a human answers, so a silent phone means the
  /// agent waits for nobody: this is the one in-flight state worth a banner.
  void _onInteractiveRequest(RoomMessage m, ExtensionUiRequest request) {
    final key = '${m.epk}|${m.roomId}';
    // `notify` frames are informational — except the one pi-ask reuses, carrying
    // the flow id, to say a flow was answered, cancelled or expired. For that
    // one the useful action is the opposite: drop the banner it replaced.
    if (request.method == ExtensionUiMethod.notify) {
      _resolvePendingRequest(m.epk, m.roomId, request);
      return;
    }
    final body = _interactiveRequestBody(request);
    if (body == null) return;
    _pendingRequests[key] = request.id;
    // ignore: unawaited_futures
    _notify(m.epk, m.roomId, body);
  }

  /// Clears the banner posted for [request]'s flow, if this room's banner is
  /// still that flow's. A `warning` notify means the Pi is *still* waiting (a
  /// rejected answer, a bridge that forgot the flow), so it keeps the banner
  /// and its retry hint.
  void _resolvePendingRequest(
    String epk,
    String roomId,
    ExtensionUiRequest request,
  ) {
    if (request.notifyType == 'warning') return;
    final key = '$epk|$roomId';
    if (_pendingRequests[key] != request.id) return;
    _pendingRequests.remove(key);
    // Same reasoning as opening the chat by hand: nothing is waiting on this
    // room anymore, so its banner has nothing left to say.
    // ignore: unawaited_futures
    _notifier.cancel(epk: epk, roomId: roomId);
  }

  /// What a banner should say about a request the Pi is waiting on, or null when
  /// there is nothing worth interrupting the user for.
  static String? _interactiveRequestBody(ExtensionUiRequest request) {
    final ask = request.ask;
    if (ask != null && ask.questions.isNotEmpty) {
      final first = ask.questions.first;
      // The question itself is what needs answering; the flow's own title is
      // decoration the room name already covers. The count matters because one
      // banner stands for the whole form.
      final prompt = ask.questions.length > 1
          ? '${ask.questions.length} questions · ${first.prompt}'
          : first.prompt;
      final line = _oneLine(prompt);
      if (line.isNotEmpty) return line;
    }
    final fallback = _oneLine(
      request.title ?? request.message ?? request.placeholder ?? '',
    );
    if (fallback.isNotEmpty) return fallback;
    return 'Input needed';
  }

  /// Collapses text to one banner line, keeping its **start**: a question or a
  /// dialog's title says what it is in its first words, unlike a streamed turn
  /// whose conclusion is at the end (see [_condense]).
  static String _oneLine(String raw) {
    final flat = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (flat.length <= _bodyLimit) return flat;
    return '${flat.substring(0, _bodyLimit - 1)}…';
  }

  Future<void> _notify(String epk, String roomId, String preview) async {
    if (_disposed) return;
    // Already on this chat, in the foreground: the message is on screen.
    if (_visibleSession.isViewing(epk, roomId)) return;
    // Notifications switched off (a stale switch flip must not leak a banner).
    if (!_preferences.backgroundNotifications) return;

    final peer = await _storage.loadPeer(epk);
    if (_disposed || peer == null) return;
    final room = _roomFor(epk, roomId);
    final title = roomLabel(room) ?? deviceLabel(peer);
    final body = preview.isEmpty ? 'Turn finished' : preview;
    await _notifier.show(
      epk: epk,
      roomId: roomId,
      title: title,
      body: body,
      device: deviceLabel(peer),
    );
  }

  RoomInfo? _roomFor(String epk, String roomId) {
    for (final room in _connection.roomsFor(epk)) {
      if (room.roomId == roomId) return room;
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // Preview buffer
  // ---------------------------------------------------------------------------

  void _appendPreview(String key, String delta) {
    final buffer = _previews.putIfAbsent(key, StringBuffer.new);
    buffer.write(delta);
    // Keep only the tail: the banner shows the end of the turn anyway, and an
    // unbounded buffer would grow with every streamed token.
    if (buffer.length > _previewLimit) {
      final tail = buffer.toString().substring(buffer.length - _previewLimit);
      buffer
        ..clear()
        ..write(tail);
    }
  }

  void _setPreview(String key, String text) {
    _previews[key] = StringBuffer(text);
  }

  String _takePreview(String key) {
    final buffer = _previews.remove(key);
    if (buffer == null) return '';
    return _condense(buffer.toString());
  }

  /// Collapses a streamed turn into one banner line: markdown headers, list
  /// bullets and blank lines are noise in a notification, and the last
  /// non-empty line is almost always the conclusion.
  static String _condense(String raw) {
    final lines = raw
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();
    if (lines.isEmpty) return '';
    final last = lines.last
        .replaceAll(RegExp(r'^[#>\-*+\d.\s]+'), '')
        .replaceAll(RegExp(r'[*_`]+'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (last.isEmpty) return '';
    return last.length <= _bodyLimit
        ? last
        : '…${last.substring(last.length - _bodyLimit + 1)}';
  }
}
