import 'package:app/data/transport/epk_encoding.dart';
import 'package:app/routing/visible_session.dart';
import 'package:go_router/go_router.dart';

/// Outcome of routing a tapped notification to its chat.
enum NotificationArrival {
  /// The tapped session's chat is already the top page — nothing was done.
  alreadyOnTop,

  /// The chat was opened: pushed fresh, or after the previous chat page was
  /// retired to make room for it.
  opened,
}

/// Brings the tapped session's chat to the top of the stack.
///
/// A notification tap means "show this room", and the trap it has to dodge is
/// a second `/chat` page stacked on top of one that is already there: back
/// would then land in the buried chat — the same room again, or the previous
/// one — so leaving the room takes two presses. [VisibleSession] knows which
/// chat is mounted, which is exactly the state the decision needs:
///
///  - the same session's chat is the top page → do nothing (the tap landed
///    while the app was already sitting in that room);
///  - another session's chat holds the top page → pop it, then push the new
///    one, so back from it reaches Home instead of the old room;
///  - a chat is mounted under other pages (settings, …) → pop those first;
///    the rules above then apply to whatever is revealed;
///  - no chat is mounted → push.
///
/// [pushChat] performs the actual `/chat` push — it needs the tap's title /
/// device extras, which live in the caller.
NotificationArrival routeNotificationTap({
  required GoRouter router,
  required VisibleSession visible,
  required String epk,
  required String roomId,
  required void Function() pushChat,
}) {
  // Surface a chat buried under other GoRouter pages before deciding about
  // it. Popping updates the match list synchronously, so the loop sees each
  // step; `canPop` keeps the shell branch (the stack floor) from being popped.
  while (_topLocation(router) != '/chat' && router.canPop()) {
    router.pop();
  }

  final topIsChat = _topLocation(router) == '/chat';
  final chat = visible.chat;
  // The mounted chat's epk is the stored spelling; the tap's comes off the
  // wire and may be the other base64 alphabet — compare canonically.
  final sameSession =
      chat != null &&
      chat.roomId == roomId &&
      toStandardB64(chat.epk) == toStandardB64(epk);

  if (sameSession && topIsChat) return NotificationArrival.alreadyOnTop;

  if (topIsChat) {
    // Another session's chat holds the top page — retire it so the fresh one
    // replaces it instead of stacking on it.
    router.pop();
  }
  pushChat();
  return NotificationArrival.opened;
}

String _topLocation(GoRouter router) {
  // `currentConfiguration.uri` tracks the navigation target (the shell's
  // location stays there while pages stack on top) — the last match is the
  // page actually on screen.
  final matches = router.routerDelegate.currentConfiguration.matches;
  return matches.isEmpty ? '' : matches.last.matchedLocation;
}
