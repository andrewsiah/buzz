// Choice cards on Catch-up cards are real buttons: a tap answers the asker in
// the card's conversation or thread, like the reply box, and the next card
// comes up. The viewer's own cards only list their options. A failed answer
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
  testWidgets('answers a choice card from the stack, then moves on', (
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

    // A tap answers in the DM, @mentioning the asker; the next card shows.
    sendError = null;
    await tester.tap(find.widgetWithText(OutlinedButton, 'Approve'));
    await tester.pump();
    await tester.pump();
    expect(sent, [
      (channelId: 'alice', rootId: null, content: 'Approve', mentions: author),
    ]);
    expect(reader.calls['markChannelRead'], ['alice']);
    expect(find.text('1 Left'), findsOneWidget);
    expect(find.text('New replies in a thread'), findsOneWidget);

    // On a thread card the answer goes into that thread.
    await tester.tap(find.widgetWithText(OutlinedButton, 'Wait'));
    await tester.pump();
    await tester.pump();
    expect(sent.last, (
      channelId: 'launch',
      rootId: 'root1',
      content: 'Wait',
      mentions: author,
    ));
    expect(reader.calls['readThread'], ['launch', 'root1']);
    expect(find.text("You're all caught up"), findsOneWidget);
  });
}
