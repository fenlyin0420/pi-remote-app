// routeNotificationTap — a tapped notification must end up in the room it
// names, with the chat page appearing exactly once on the stack. The bug this
// pins: the tap stacking a second /chat on top of one already there (the app
// resumed into the room the banner belongs to), so back landed in the buried
// copy — the same room again — and leaving took two presses.

import 'dart:async';

import 'package:app/routing/notification_arrival.dart';
import 'package:app/routing/visible_session.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

// Same bytes, two base64 alphabets — the wire (tap) and the store (mounted
// chat) may spell the epk differently.
const _epkUrl = 'AAA-';
const _epkStd = 'AAA+';

GoRouter _buildRouter() => GoRouter(
  initialLocation: '/home',
  routes: [
    GoRoute(path: '/home', builder: (_, _) => const _Page('home')),
    GoRoute(path: '/chat', builder: (_, _) => const _Page('chat')),
    GoRoute(path: '/settings', builder: (_, _) => const _Page('settings')),
  ],
);

class _Page extends StatelessWidget {
  const _Page(this.name);

  final String name;

  @override
  Widget build(BuildContext context) =>
      Scaffold(body: Center(child: Text(name)));
}

Future<GoRouter> _pumpHome(WidgetTester tester) async {
  final router = _buildRouter();
  await tester.pumpWidget(MaterialApp.router(routerConfig: router));
  await tester.pumpAndSettle();
  return router;
}

List<String> _locations(GoRouter router) => router.routerDelegate
    .currentConfiguration
    .matches
    .map((m) => m.matchedLocation)
    .toList();

void main() {
  testWidgets('no chat on the stack — the tap pushes one', (tester) async {
    final router = await _pumpHome(tester);
    final visible = VisibleSession();
    var pushed = 0;

    final arrival = routeNotificationTap(
      router: router,
      visible: visible,
      epk: _epkUrl,
      roomId: 'room-1',
      pushChat: () {
        pushed++;
        unawaited(router.push('/chat'));
      },
    );
    await tester.pumpAndSettle();

    expect(arrival, NotificationArrival.opened);
    expect(pushed, 1);
    expect(_locations(router), ['/home', '/chat']);
  });

  testWidgets('the tapped session is already the top page — nothing stacks',
      (tester) async {
    final router = await _pumpHome(tester);
    final visible = VisibleSession();
    visible.enterChat(_epkUrl, 'room-1'); // as a mounted ChatViewModel does
    unawaited(router.push('/chat'));
    await tester.pumpAndSettle();
    var pushed = 0;

    // The tap's epk arrives in the other spelling — still the same session.
    final arrival = routeNotificationTap(
      router: router,
      visible: visible,
      epk: _epkStd,
      roomId: 'room-1',
      pushChat: () {
        pushed++;
        unawaited(router.push('/chat'));
      },
    );
    await tester.pumpAndSettle();

    expect(arrival, NotificationArrival.alreadyOnTop);
    expect(pushed, 0);
    expect(_locations(router), ['/home', '/chat']);
  });

  testWidgets("another session's chat is retired, not stacked under",
      (tester) async {
    final router = await _pumpHome(tester);
    final visible = VisibleSession();
    visible.enterChat(_epkUrl, 'room-1');
    unawaited(router.push('/chat'));
    await tester.pumpAndSettle();
    var pushed = 0;

    final arrival = routeNotificationTap(
      router: router,
      visible: visible,
      epk: _epkUrl,
      roomId: 'room-2',
      pushChat: () {
        pushed++;
        unawaited(router.push('/chat'));
      },
    );
    await tester.pumpAndSettle();

    expect(arrival, NotificationArrival.opened);
    expect(pushed, 1);
    // The old chat page is gone; exactly the new one remains, on top.
    expect(_locations(router), ['/home', '/chat']);
  });

  testWidgets('pages above the chat are popped before the tap reuses it',
      (tester) async {
    final router = await _pumpHome(tester);
    final visible = VisibleSession();
    visible.enterChat(_epkUrl, 'room-1');
    unawaited(router.push('/chat'));
    await tester.pumpAndSettle();
    unawaited(router.push('/settings'));
    await tester.pumpAndSettle();
    var pushed = 0;

    final arrival = routeNotificationTap(
      router: router,
      visible: visible,
      epk: _epkUrl,
      roomId: 'room-1',
      pushChat: () {
        pushed++;
        unawaited(router.push('/chat'));
      },
    );
    await tester.pumpAndSettle();

    expect(arrival, NotificationArrival.alreadyOnTop);
    expect(pushed, 0);
    expect(_locations(router), ['/home', '/chat']);
  });

  testWidgets('pages above a foreign chat are popped, then it is retired',
      (tester) async {
    final router = await _pumpHome(tester);
    final visible = VisibleSession();
    visible.enterChat(_epkUrl, 'room-1');
    unawaited(router.push('/chat'));
    await tester.pumpAndSettle();
    unawaited(router.push('/settings'));
    await tester.pumpAndSettle();
    var pushed = 0;

    final arrival = routeNotificationTap(
      router: router,
      visible: visible,
      epk: _epkUrl,
      roomId: 'room-2',
      pushChat: () {
        pushed++;
        unawaited(router.push('/chat'));
      },
    );
    await tester.pumpAndSettle();

    expect(arrival, NotificationArrival.opened);
    expect(pushed, 1);
    expect(_locations(router), ['/home', '/chat']);
  });

  testWidgets('no chat mounted — stacked pages are cleared for the tap',
      (tester) async {
    final router = await _pumpHome(tester);
    final visible = VisibleSession();
    unawaited(router.push('/settings'));
    await tester.pumpAndSettle();
    var pushed = 0;

    final arrival = routeNotificationTap(
      router: router,
      visible: visible,
      epk: _epkUrl,
      roomId: 'room-1',
      pushChat: () {
        pushed++;
        unawaited(router.push('/chat'));
      },
    );
    await tester.pumpAndSettle();

    expect(arrival, NotificationArrival.opened);
    expect(pushed, 1);
    expect(_locations(router), ['/home', '/chat']);
  });

  testWidgets('a stale marker after the chat was popped still opens one',
      (tester) async {
    final router = await _pumpHome(tester);
    final visible = VisibleSession();
    visible.enterChat(_epkUrl, 'room-1');
    unawaited(router.push('/chat'));
    await tester.pumpAndSettle();
    // The user backs out; the fake page has no viewmodel to clear the marker,
    // so VisibleSession keeps the stale entry — exactly the teardown race the
    // real ChatViewModel disposes through.
    router.pop();
    await tester.pumpAndSettle();
    expect(visible.chat, isNotNull);
    var pushed = 0;

    final arrival = routeNotificationTap(
      router: router,
      visible: visible,
      epk: _epkUrl,
      roomId: 'room-1',
      pushChat: () {
        pushed++;
        unawaited(router.push('/chat'));
      },
    );
    await tester.pumpAndSettle();

    expect(arrival, NotificationArrival.opened);
    expect(pushed, 1);
    expect(_locations(router), ['/home', '/chat']);
  });
}
