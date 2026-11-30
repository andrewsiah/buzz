// A reply sent from a Catch-up card keeps the card up (Andrew, 2026-11-30:
// "keep showing the same card but with all the messages ... I'll just
// swipe"), so the viewer's own new message must come into view in the
// card's list, even on a card that opened at its New line.
import 'package:buzz/features/catch_up/catch_up_card.dart';
import 'package:buzz/features/catch_up/catch_up_messages.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../helpers/widget_helpers.dart';
import 'catch_up_card_test.dart' show author, cardOverrides, launch;

final viewer = 'a' * 64;

CatchUpMessage _row(int i, {String? pubkey, String? content}) => CatchUpMessage(
  id: 'm$i',
  pubkey: pubkey ?? author,
  content: content ?? 'unread line $i\nwith a second line\nand a third',
  createdAt: 100 + i,
);

void main() {
  testWidgets('a reply sent on a long card scrolls into view', (tester) async {
    tester.view.physicalSize = const Size(400, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final rows = ValueNotifier([for (var i = 0; i < 20; i++) _row(i)]);
    await tester.pumpWidget(
      WidgetHelpers.testable(
        overrides: [
          // cardOverrides' own timeline (its 6th) gives way to a live one.
          ...cardOverrides()..removeAt(5),
          catchUpTimelineProvider.overrideWith((ref, _) {
            void changed() => ref.invalidateSelf();
            rows.addListener(changed);
            ref.onDispose(() => rows.removeListener(changed));
            return AsyncData(rows.value);
          }),
        ],
        child: CatchUpCard(
          channel: launch,
          channelId: 'launch',
          entry: null,
          newLineId: 'm0',
          viewer: viewer,
          onOpen: (_, _, _) {},
          onDecide: (_) {},
          onReplied: () {},
        ),
      ),
    );
    await tester.pump();
    // Opens at the New line: the oldest unread shows, the newest doesn't.
    expect(find.textContaining('unread line 0').hitTestable(), findsOneWidget);
    expect(find.textContaining('unread line 19').hitTestable(), findsNothing);

    // Someone else's new message doesn't yank the list.
    rows.value = [...rows.value, _row(20, content: 'from Ada')];
    await tester.pumpAndSettle();
    expect(find.textContaining('unread line 0').hitTestable(), findsOneWidget);

    // The viewer's reply lands at the bottom and comes into view.
    rows.value = [
      ...rows.value,
      _row(21, pubkey: viewer, content: 'my first reply'),
    ];
    await tester.pumpAndSettle();
    expect(find.text('my first reply').hitTestable(), findsOneWidget);

    // A second reply on the same card shows too.
    rows.value = [
      ...rows.value,
      _row(22, pubkey: viewer, content: 'my second reply'),
    ];
    await tester.pumpAndSettle();
    expect(find.text('my second reply').hitTestable(), findsOneWidget);
  });
}
