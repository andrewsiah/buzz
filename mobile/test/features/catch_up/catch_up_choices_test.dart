// Choice cards on Catch-up cards are real buttons: a tap answers the asker in
// the card's conversation or thread, like the reply box. The card stays up
// with the pick checked and the box asking for more context (Andrew,
// 2026-11-30: "you should not move me on ... because you'll be able to add
// more context even after answering"); only Mark as read or Keep unread moves
// on. The viewer's own cards only list their options. A failed answer
// keeps the card and gives the buttons back.
import 'package:buzz/features/catch_up/catch_up_messages.dart';
import 'package:buzz/features/catch_up/catch_up_page.dart';
import 'package:buzz/features/catch_up/catch_up_queue.dart';
import 'package:buzz/features/catch_up/catch_up_reader.dart';
import 'package:buzz/features/catch_up/catch_up_reply.dart';
import 'package:buzz/features/catch_up/catch_up_sources.dart';
import 'package:buzz/features/catch_up/catch_up_state.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/widget_helpers.dart';
import 'catch_up_card_test.dart' show author, cardOverrides;
import 'catch_up_page_test.dart' show channel, entry;
import 'catch_up_read_test.dart' show FakeReader;

typedef Answer = ({
  String channelId,
  String? rootId,
  String content,
  String? mentions,
});

String _choices(String question, List<String> options) =>
    '```snack-choices\n'
    '{"question":"$question","options":[${options.map((o) => '"$o"').join(',')}]}\n'
    '```';

void main() {
  testWidgets('answers a choice card and stays for more context', (
    tester,
  ) async {
    final me = 'a' * 64;
    final reader = FakeReader();
    final sent = <Answer>[];
    Object? sendError;
    await tester.pumpWidget(
      WidgetHelpers.testable(
        overrides: [
          ...cardOverrides(
            timeline: [
              CatchUpMessage(
                id: 'mine',
                pubkey: me,
                content: _choices('Lunch?', ['Tacos', 'Pho']),
                createdAt: 100,
              ),
              CatchUpMessage(
                id: 'ask',
                pubkey: author,
                content:
                    'Draft ready.\n\n${_choices('Post this on X?', ['Approve', 'Edit', 'Skip'])}',
                createdAt: 101,
              ),
            ],
            reply: _choices('Ship it?', ['Ship', 'Wait']),
          ),
          catchUpEntriesProvider.overrideWithValue([
            entry('alice', 300, dm: true),
            const CatchUpEntry(
              key: 'launch:root1',
              channelId: 'launch',
              rootId: 'root1',
              latestMessageId: 'reply',
              dm: false,
              attention: true,
              count: 1,
              manual: false,
              latest: 250,
            ),
          ]),
          catchUpLoadingProvider.overrideWithValue(false),
          catchUpChannelsProvider.overrideWithValue([
            channel('alice', type: 'dm'),
            channel('launch'),
          ]),
          catchUpStateProvider.overrideWith((ref) => CatchUpState()),
          catchUpReaderProvider.overrideWithValue(reader),
          myPubkeyProvider.overrideWithValue(me),
          catchUpReplySenderProvider.overrideWithValue(({
            required channelId,
            required channel,
            rootId,
            required content,
            mentionPubkeys,
          }) async {
            if (sendError != null) throw sendError;
            sent.add((
              channelId: channelId,
              rootId: rootId,
              content: content,
              mentions: mentionPubkeys?.join(','),
            ));
          }),
        ],
        child: const CatchUpPage(),
      ),
    );
    await tester.pump();
    expect(find.text('2 Left'), findsOneWidget);

    // The asker's card has real buttons; the viewer's own only lists.
    expect(find.text('Post this on X?'), findsOneWidget);
    expect(find.widgetWithText(OutlinedButton, 'Approve'), findsOneWidget);
    expect(find.widgetWithText(OutlinedButton, 'Skip'), findsOneWidget);
    expect(find.text('Tacos'), findsOneWidget);
    expect(find.widgetWithText(OutlinedButton, 'Tacos'), findsNothing);
    expect(find.textContaining('"options"', findRichText: true), findsNothing);

    // A failed answer keeps the card and gives the buttons back.
    sendError = StateError('offline');
    await tester.tap(find.widgetWithText(OutlinedButton, 'Approve'));
    await tester.pump();
    await tester.pump();
    expect(sent, isEmpty);
    expect(find.text('2 Left'), findsOneWidget);
    expect(reader.calls, isEmpty);
    expect(
      tester
          .widget<OutlinedButton>(
            find.widgetWithText(OutlinedButton, 'Approve'),
          )
          .onPressed,
      isNotNull,
    );

    // A tap answers in the DM, @mentioning the asker. The card stays: the
    // pick keeps its check, the other buttons are spent, nothing is marked
    // read and the box asks for more.
    sendError = null;
    await tester.tap(find.widgetWithText(OutlinedButton, 'Approve'));
    await tester.pump();
    await tester.pump();
    expect(sent, [
      (channelId: 'alice', rootId: null, content: 'Approve', mentions: author),
    ]);
    expect(reader.calls, isEmpty);
    expect(find.text('2 Left'), findsOneWidget);
    expect(find.text('Post this on X?'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Approve'), findsOneWidget);
    expect(find.widgetWithText(OutlinedButton, 'Approve'), findsNothing);
    expect(
      tester
          .widget<OutlinedButton>(find.widgetWithText(OutlinedButton, 'Skip'))
          .onPressed,
      isNull,
    );
    final field = find.byKey(const ValueKey('catch-up-reply-field'));
    expect(field, findsOneWidget);
    expect(find.text('Add more context…'), findsOneWidget);

    // More context from the box goes to the same DM; still the same card.
    await tester.enterText(field, 'but cut the last line');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('catch-up-reply-send')));
    await tester.pump();
    await tester.pump();
    expect(sent.last, (
      channelId: 'alice',
      rootId: null,
      content: 'but cut the last line',
      mentions: null,
    ));
    expect(reader.calls, isEmpty);
    expect(find.text('2 Left'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Approve'), findsOneWidget);

    // Mark as read moves on.
    await tester.tap(find.widgetWithText(FilledButton, 'Mark as read'));
    await tester.pump();
    await tester.pump();
    expect(reader.calls['markChannelRead'], ['alice']);
    expect(find.text('1 Left'), findsOneWidget);
    expect(find.text('New replies in a thread'), findsOneWidget);
    expect(find.text('Add more context…'), findsNothing);

    // On a thread card the answer goes into that thread; the card stays.
    await tester.tap(find.widgetWithText(OutlinedButton, 'Wait'));
    await tester.pump();
    await tester.pump();
    expect(sent.last, (
      channelId: 'launch',
      rootId: 'root1',
      content: 'Wait',
      mentions: author,
    ));
    expect(reader.calls['readThread'], isNull);
    expect(find.text('1 Left'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Wait'), findsOneWidget);
    expect(find.text('Add more context…'), findsOneWidget);

    // Keep unread moves on too, and still reads nothing.
    await tester.tap(find.widgetWithText(OutlinedButton, 'Keep unread'));
    await tester.pump();
    await tester.pump();
    expect(reader.calls.keys, ['markChannelRead']);
    expect(find.text("You're all caught up"), findsOneWidget);
  });
}
