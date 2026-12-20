import 'package:app/protocol/protocol.dart';

/// The room may publish identity before the picker fetches model details.
typedef ModelSelection = ({
  String? name,
  String? provider,
  String? id,
  WireModel? details,
});

/// Plan/28 Wave C — state for the Quick Actions bottom sheet ViewModel.
///
/// The sheet only needs to know "is anything in-flight?" plus the last
/// resolved current model / thinking level so the picker rows highlight
/// correctly. Errors are pushed via [QuickActionsViewModel.errors] for
/// snackbars and don't live on the state class — the sheet stays usable
/// after a failure.
sealed class QuickActionsState {
  final ThinkingLevel? currentThinking;
  final ModelSelection selection;
  const QuickActionsState({
    this.currentThinking,
    this.selection = (name: null, provider: null, id: null, details: null),
  });
}

class QuickActionsIdle extends QuickActionsState {
  const QuickActionsIdle({super.currentThinking, super.selection});

  @override
  bool operator ==(Object other) =>
      other is QuickActionsIdle &&
      other.currentThinking == currentThinking &&
      other.selection == selection;

  @override
  int get hashCode => Object.hash(currentThinking, selection);
}

class QuickActionsBusy extends QuickActionsState {
  /// Which action is currently in flight — drives the spinner placement.
  /// Use [ActionName.modelSet] for both model and thinking changes when
  /// the picker fires them; the sheet doesn't need finer granularity
  /// than that.
  final ActionName action;
  const QuickActionsBusy({
    required this.action,
    super.currentThinking,
    super.selection,
  });

  @override
  bool operator ==(Object other) =>
      other is QuickActionsBusy &&
      other.action == action &&
      other.currentThinking == currentThinking &&
      other.selection == selection;

  @override
  int get hashCode => Object.hash(action, currentThinking, selection);
}
