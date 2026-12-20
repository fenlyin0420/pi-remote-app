import 'dart:async';

import 'package:app/data/actions/actions_repository.dart';
import 'package:app/data/preferences/preferences.dart';
import 'package:app/protocol/protocol.dart';
import 'package:app/ui/chat/quick_actions/states/quick_actions_state.dart';
import 'package:app/ui/core/viewmodel/viewmodel.dart';

/// Plan/28 Wave C — drives the Quick Actions bottom sheet and its
/// Model sub-picker. Holds the last-resolved "current" pair (model /
/// thinking level) so the picker can highlight without waiting for
/// another round-trip.
///
/// Plan/28 Wave D — also hydrates the current thinking / model name
/// from [IActionsRepository.activeRoomMetaStream] so the bottom sheet
/// reflects the Pi's real state on first open (instead of starting
/// `null`). External model changes (other paired apps or the TUI's
/// `/model`) come in through the same stream.
///
/// Errors raised by [IActionsRepository] are forwarded to [errors] so
/// the page can surface them as SnackBars. State stays usable after a
/// failure — the next tap retries.
class QuickActionsViewModel extends ViewModel<QuickActionsState> {
  final IActionsRepository _repo;
  /// Optional so test harnesses can construct the VM without the app's
  /// Preferences instance. `null` → the sheet omits the per-room
  /// "Hide tool calls" row instead of crashing on a missing provider.
  final Preferences? _prefs;
  final _errorController = StreamController<String>.broadcast();
  StreamSubscription<ActiveRoomMeta>? _metaSub;
  bool _disposed = false;
  /// Monotonic guards so an older round-trip can never overwrite a newer one:
  /// only the latest `model_set` / `thinking_set` / `list_models` may write
  /// its result (or its rollback) into the state.
  int _modelSeq = 0;
  int _thinkingSeq = 0;
  int _catalogueSeq = 0;
  int _modelRevision = 0;
  ActiveRoomMeta? _meta;

  QuickActionsViewModel(this._repo, [this._prefs])
    : super(const QuickActionsIdle()) {
    // Plan/28 Wave D — seed from the repo's current snapshot before
    // anything is shown so the first build already has the right
    // highlight (instead of a flash of "null" while the stream
    // delivers its first event).
    _adoptMeta(_repo.activeRoomMeta);
    _metaSub = _repo.activeRoomMetaStream.listen((_) {
      _adoptMeta(_repo.activeRoomMeta);
    });
  }

  /// Snackbar feed: one string per failure. The page listens with a
  /// `StreamSubscription` so a failed action can show a toast without
  /// blocking the sheet itself.
  Stream<String> get errors => _errorController.stream;

  ThinkingLevel? get currentThinking => state.currentThinking;
  WireModel? get currentModel => state.selection.details;
  String? get currentModelName => state.selection.name;
  String? get currentModelProvider => state.selection.provider;
  String? get currentModelId => state.selection.id;

  // ---------------------------------------------------------------------------
  // Per-room tool-calls toggle
  // ---------------------------------------------------------------------------

  /// The [Preferences] this VM was built with (may be `null` in tests).
  /// The sheet listens to it directly for reactive rebuilds.
  Preferences? get preferences => _prefs;

  /// Whether the ACTIVE room's (peer, room) pair hides tool rows.
  /// No record → `false` (default). `false` when the VM has no
  /// [Preferences] or the active room is unknown.
  bool get hideToolCalls {
    final meta = _repo.activeRoomMeta;
    final epk = meta.peerEpk;
    if (_prefs == null || epk == null) return false;
    return _prefs.hideToolCallsFor(epk, meta.roomId);
  }

  /// Persist the toggle for the ACTIVE room. No-op without a
  /// [Preferences] or a resolvable (peer, room) pair.
  Future<void> setHideToolCalls(bool value) async {
    final meta = _repo.activeRoomMeta;
    final epk = meta.peerEpk;
    if (_prefs == null || epk == null) return;
    await _prefs.setHideToolCallsFor(epk, meta.roomId, value);
  }

  // ---------------------------------------------------------------------------
  // Per-room reasoning + message-meta toggles (LOCAL, fenlyin)
  // ---------------------------------------------------------------------------

  /// Whether the ACTIVE room's (peer, room) pair hides reasoning rows.
  /// No record → `false` (thinking is shown). `false` when the VM has no
  /// [Preferences] or the active room is unknown.
  bool get hideThinking {
    final meta = _repo.activeRoomMeta;
    final epk = meta.peerEpk;
    if (_prefs == null || epk == null) return false;
    return _prefs.hideThinkingFor(epk, meta.roomId);
  }

  /// Persist the reasoning toggle for the ACTIVE room. No-op without a
  /// [Preferences] or a resolvable (peer, room) pair.
  Future<void> setHideThinking(bool value) async {
    final meta = _repo.activeRoomMeta;
    final epk = meta.peerEpk;
    if (_prefs == null || epk == null) return;
    await _prefs.setHideThinkingFor(epk, meta.roomId, value);
  }

  /// Whether the per-message caption (time · model) is shown for the
  /// ACTIVE room. No record → `true` (captions shown by default). `true`
  /// when the VM has no [Preferences] or the active room is unknown.
  bool get showMessageMeta {
    final meta = _repo.activeRoomMeta;
    final epk = meta.peerEpk;
    if (_prefs == null || epk == null) return true;
    return _prefs.showMessageMetaFor(epk, meta.roomId);
  }

  /// Persist the caption toggle for the ACTIVE room. No-op without a
  /// [Preferences] or a resolvable (peer, room) pair.
  Future<void> setShowMessageMeta(bool value) async {
    final meta = _repo.activeRoomMeta;
    final epk = meta.peerEpk;
    if (_prefs == null || epk == null) return;
    await _prefs.setShowMessageMetaFor(epk, meta.roomId, value);
  }

  // ---------------------------------------------------------------------------
  // Actions
  // ---------------------------------------------------------------------------

  Future<void> compact() async {
    await _runVoid(ActionName.sessionCompact, _repo.compact);
  }

  Future<void> newSession() async {
    await _runVoid(ActionName.sessionNew, _repo.newSession);
  }

  Future<void> setModel(WireModel model) async {
    // Optimistic highlight — flip the current model immediately so the
    // picker row reflects the tap before the round-trip resolves.
    _adoptMeta(_repo.activeRoomMeta);
    final seq = ++_modelSeq;
    final revision = _modelRevision;
    _catalogueSeq++;
    final previous = state.selection;
    _emitIfAlive(
      QuickActionsBusy(
        action: ActionName.modelSet,
        selection: _selectionFor(model),
        currentThinking: state.currentThinking,
      ),
    );
    try {
      await _repo.setModel(model.provider, model.id);
      _adoptMeta(_repo.activeRoomMeta);
      if (seq != _modelSeq) return;
      _emitIfAlive(
        QuickActionsIdle(
          // Prefer a room update that arrived since this request was sent.
          selection: state.selection,
          currentThinking: state.currentThinking,
        ),
      );
    } on ActionFailure catch (e) {
      if (!_disposed) _errorController.add(e.message);
      _adoptMeta(_repo.activeRoomMeta);
      if (seq == _modelSeq) {
        _emitIfAlive(
          QuickActionsIdle(
            selection: revision == _modelRevision ? previous : state.selection,
            currentThinking: state.currentThinking,
          ),
        );
      }
      rethrow;
    }
  }

  Future<void> setThinking(ThinkingLevel level) async {
    final seq = ++_thinkingSeq;
    final previous = state.currentThinking;
    _emitIfAlive(
      QuickActionsBusy(
        action: ActionName.thinkingSet,
        currentThinking: level,
        selection: state.selection,
      ),
    );
    try {
      await _repo.setThinking(level);
      if (seq != _thinkingSeq) return;
      // The SDK silently clamps to the nearest supported level and only
      // announces the change when the result differs from the previous level.
      // Adopt the room's authoritative value when it already reflects the
      // answer; otherwise keep the optimistic pick until the broadcast lands.
      // The Pi publishes the read-back BEFORE it replies `action_ok`, so by
      // now the room carries the level the SDK actually applied. Prefer it: on
      // the clamp-with-no-change path no second broadcast will ever correct a
      // request-valued display.
      _emitIfAlive(
        QuickActionsIdle(
          currentThinking: _repo.activeRoomMeta.thinking ?? level,
          selection: state.selection,
        ),
      );
    } on ActionFailure catch (e) {
      if (!_disposed) _errorController.add(e.message);
      if (seq == _thinkingSeq) {
        _emitIfAlive(
          QuickActionsIdle(
            currentThinking: previous,
            selection: state.selection,
          ),
        );
      }
      rethrow;
    }
  }

  /// Hits the Pi (or returns the cached catalogue) for the model
  /// picker. Throws [ActionFailure] on disconnect / timeout — the
  /// picker widget catches and renders an error placeholder.
  Future<ModelsCatalogue> loadModels({bool forceRefresh = false}) async {
    _adoptMeta(_repo.activeRoomMeta);
    final seq = ++_catalogueSeq;
    try {
      final catalogue = await _repo.listModels(forceRefresh: forceRefresh);
      final meta = _repo.activeRoomMeta;
      _adoptMeta(meta);
      if (seq == _catalogueSeq && _busyAction != ActionName.modelSet) {
        _emitSelection(_selectionFromMeta(meta, catalogue.currentFor(meta)));
      }
      return catalogue;
    } on ActionFailure catch (e) {
      if (!_disposed) _errorController.add(e.message);
      rethrow;
    }
  }

  ActionName? get _busyAction => switch (state) {
    QuickActionsBusy(:final action) => action,
    _ => null,
  };

  static ModelSelection _selectionFor(WireModel model) => (
    name: model.name,
    provider: model.provider,
    id: model.id,
    details: model,
  );

  static ModelSelection _selectionFromMeta(
    ActiveRoomMeta meta,
    WireModel? details,
  ) => (
    name: meta.model ?? details?.name,
    provider: meta.modelProvider ?? details?.provider,
    id: meta.modelId ?? details?.id,
    details: details,
  );

  void _emitSelection(ModelSelection selection) {
    final action = _busyAction;
    final thinking = state.currentThinking;
    _emitIfAlive(
      action == null
          ? QuickActionsIdle(selection: selection, currentThinking: thinking)
          : QuickActionsBusy(
              action: action,
              selection: selection,
              currentThinking: thinking,
            ),
    );
  }

  void _adoptMeta(ActiveRoomMeta meta) {
    if (_disposed) return;
    final previous = _meta;
    if (previous == meta) return;
    _meta = meta;
    final changedRoom =
        previous?.peerEpk != meta.peerEpk || previous?.roomId != meta.roomId;
    final changedModel = previous?.modelScope != meta.modelScope;
    if (changedModel) {
      _modelRevision++;
      _catalogueSeq++;
    }
    if (changedRoom) {
      _modelSeq++;
      _thinkingSeq++;
    }
    final cur = state.selection;
    final sameIdentity =
        meta.modelProvider != null &&
        meta.modelId != null &&
        meta.modelProvider == cur.provider &&
        meta.modelId == cur.id;
    final selection = changedModel
        ? _selectionFromMeta(
            meta,
            !changedRoom && sameIdentity ? cur.details : null,
          )
        : cur;
    final nextThinking =
        meta.thinking ??
        (changedRoom ? null : state.currentThinking) ??
        ThinkingLevel.medium;
    final action = changedRoom ? null : _busyAction;
    _emitIfAlive(
      action == null
          ? QuickActionsIdle(
              selection: selection,
              currentThinking: nextThinking,
            )
          : QuickActionsBusy(
              action: action,
              selection: selection,
              currentThinking: nextThinking,
            ),
    );
  }

  Future<void> _runVoid(ActionName action, Future<void> Function() body) async {
    _emitIfAlive(
      QuickActionsBusy(
        action: action,
        currentThinking: state.currentThinking,
        selection: state.selection,
      ),
    );
    try {
      await body();
      _emitIfAlive(
        QuickActionsIdle(
          currentThinking: state.currentThinking,
          selection: state.selection,
        ),
      );
    } on ActionFailure catch (e) {
      _emitIfAlive(
        QuickActionsIdle(
          currentThinking: state.currentThinking,
          selection: state.selection,
        ),
      );
      if (!_disposed) _errorController.add(e.message);
      rethrow;
    }
  }

  void _emitIfAlive(QuickActionsState next) {
    if (_disposed) return;
    emit(next);
  }

  @override
  void dispose() {
    _disposed = true;
    _metaSub?.cancel();
    _errorController.close();
    super.dispose();
  }
}
