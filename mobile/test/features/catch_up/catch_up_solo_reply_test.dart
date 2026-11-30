// Every Catch-up card has a reply box (Andrew, 2026-11-28: "I thought it
// shows for every single one"). Solo chats used to have none. Now a reply in
// the viewer's own Solo chat (labelled or legacy) @mentions its agent, in the
// conversation or the thread; a thread reply still lands when no agent can
// be picked; and a card whose channel the list hasn't loaded
// yet still replies from Catch-up's own evidence.
import 'package:buzz/features/catch_up/catch_up_card.dart';
import 'package:buzz/features/catch_up/catch_up_page.dart';
import 'package:buzz/features/catch_up/catch_up_queue.dart';
import 'package:buzz/features/catch_up/catch_up_reader.dart';
import 'package:buzz/features/catch_up/catch_up_reply.dart';
import 'package:buzz/features/catch_up/catch_up_solo.dart';
import 'package:buzz/features/catch_up/catch_up_sources.dart';
import 'package:buzz/features/catch_up/catch_up_state.dart';
import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter/material.dart';
import 'package:hooks_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/widget_helpers.dart';
import 'catch_up_card_test.dart' show cardOverrides;
import 'catch_up_read_test.dart' show FakeReader;

typedef Sent = ({
  String channelId,
  String? rootId,
  String content,
  List<String>? mentions,
});

final viewer = 'a' * 64;
final agent = 'b' * 64;

Channel solo(String id, {String? createdBy}) => Channel(
  id: id,
  name: id,
  channelType: 'stream',
  visibility: 'private',
  description: '',
  createdBy: createdBy ?? viewer,
  createdAt: DateTime(2025),
  memberCount: 2,
  isMember: true,
  labels: const ['buzz.solo'],
);

List<Override> sendOverrides(List<Sent> sent, List<String> lookups) => [
  catchUpReplySenderProvider.overrideWithValue(({
    required channelId,
    required channel,
    rootId,
    required content,
    mentionPubkeys,
  }) async {
    sent.add((
      channelId: channelId,
      rootId: rootId,
      content: content,
      mentions: mentionPubkeys,
    ));
  }),
  catchUpSoloRecipientsProvider.overrideWithValue((_, channelId) async {
    lookups.add(channelId);
    return [agent];
  }),
];

Channel plain(String id) => Channel(
  id: id,
  name: id,
  channelType: 'stream',
  visibility: 'private',
  description: '',
  createdBy: viewer,
  createdAt: DateTime(2025),
  memberCount: 2,
  isMember: true,
);

final field = find.byKey(const ValueKey('catch-up-reply-field'));
final sendButton = find.byKey(const ValueKey('catch-up-reply-send'));

void main() {
  testWidgets('Solo chat cards have the reply box and reach the agent', (
    tester,
  ) async {
    final sent = <Sent>[];
    final lookups = <String>[];
    await tester.pumpWidget(
      WidgetHelpers.testable(
        overrides: [
          ...cardOverrides(),
          catchUpEntriesProvider.overrideWithValue([
            const CatchUpEntry(
              key: 'ios',
              channelId: 'ios',
              dm: false,
              attention: true,
              count: 1,
              manual: false,
              latest: 300,
            ),
            const CatchUpEntry(
              key: 'ios:root1',
              channelId: 'ios',
              rootId: 'root1',
              latestMessageId: 'r2',
              dm: false,
              attention: true,
              count: 1,
              manual: false,
              latest: 250,
            ),
          ]),
          catchUpLoadingProvider.overrideWithValue(false),
          catchUpChannelsProvider.overrideWithValue([solo('ios')]),
          catchUpStateProvider.overrideWith((ref) => CatchUpState()),
          catchUpReaderProvider.overrideWithValue(FakeReader()),
          myPubkeyProvider.overrideWithValue(viewer),
          ...sendOverrides(sent, lookups),
        ],
        child: const CatchUpPage(),
      ),
    );
    await tester.pump();
    expect(find.text('2 Left'), findsOneWidget);

    // Top level: the box is there and the reply @mentions the chat's agent.
    expect(field, findsOneWidget);
    expect(find.text('Message #ios'), findsOneWidget);
    await tester.enterText(field, 'go');
    await tester.pump();
    await tester.tap(sendButton);
    await tester.pump();
    expect(lookups, ['ios']);
    expect(sent, hasLength(1));
    expect(sent.single.channelId, 'ios');
    expect(sent.single.rootId, isNull);
    expect(sent.single.content, 'go');
    expect(sent.single.mentions, [agent]);

    // The card stays after a reply; Mark as read brings up the thread card.
    expect(find.text('2 Left'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Mark as read'));
    await tester.pump();

    // Thread card: the box is there and the reply goes in the thread.
    expect(find.text('1 Left'), findsOneWidget);
    expect(find.text('Reply in thread…'), findsOneWidget);
    await tester.enterText(field, 'wait');
    await tester.pump();
    await tester.tap(sendButton);
    await tester.pump();
    expect(lookups, ['ios', 'ios']);
    expect(sent.last.rootId, 'root1');
    expect(sent.last.content, 'wait');
    expect(sent.last.mentions, [agent]);
    expect(find.text('1 Left'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Mark as read'));
    await tester.pump();
    expect(find.text("You're all caught up"), findsOneWidget);
  });

  testWidgets("someone else's Solo chat replies like a channel", (
    tester,
  ) async {
    final sent = <Sent>[];
    final lookups = <String>[];
    await tester.pumpWidget(
      WidgetHelpers.testable(
        overrides: [
          ...cardOverrides(),
          myPubkeyProvider.overrideWithValue(viewer),
          ...sendOverrides(sent, lookups),
        ],
        child: CatchUpCard(
          channel: solo('shared', createdBy: 'c' * 64),
          channelId: 'shared',
          entry: null,
          newLineId: null,
          viewer: viewer,
          onOpen: (_, _, _) {},
          onDecide: (_) {},
          onReplied: () {},
        ),
      ),
    );
    await tester.pump();
    await tester.enterText(field, 'hi');
    await tester.pump();
    await tester.tap(sendButton);
    await tester.pump();
    expect(lookups, isEmpty);
    expect(sent, [
      (channelId: 'shared', rootId: null, content: 'hi', mentions: null),
    ]);
  });

  testWidgets('a channel only Catch-up knows about still has the box', (
    tester,
  ) async {
    final sent = <Sent>[];
    await tester.pumpWidget(
      WidgetHelpers.testable(
        overrides: [
          // Everything but cardOverrides' empty evidence, which comes first.
          ...cardOverrides().skip(1),
          catchUpEvidenceProvider.overrideWithValue({
            'launch': CatchUpEvidence(
              channel: Channel(
                id: 'launch',
                name: 'launch',
                channelType: 'stream',
                visibility: 'open',
                description: '',
                createdBy: 'x',
                createdAt: DateTime(2025),
                memberCount: 2,
                isMember: true,
              ),
              unread: const CatchUpUnread(),
              activity: const CatchUpActivity(),
              unreadEvents: const [],
            ),
          }),
          myPubkeyProvider.overrideWithValue(viewer),
          ...sendOverrides(sent, []),
        ],
        child: CatchUpCard(
          channel: null,
          channelId: 'launch',
          entry: null,
          newLineId: null,
          viewer: viewer,
          onOpen: (_, _, _) {},
          onDecide: (_) {},
          onReplied: () {},
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Message #launch'), findsOneWidget);
    await tester.enterText(field, 'shipped');
    await tester.pump();
    await tester.tap(sendButton);
    await tester.pump();
    expect(sent, [
      (channelId: 'launch', rootId: null, content: 'shipped', mentions: null),
    ]);
  });

  testWidgets('a legacy Solo chat reaches its agent too', (tester) async {
    final sent = <Sent>[];
    final lookups = <String>[];
    await tester.pumpWidget(
      WidgetHelpers.testable(
        overrides: [
          ...cardOverrides(legacySolo: const ['old']),
          myPubkeyProvider.overrideWithValue(viewer),
          ...sendOverrides(sent, lookups),
        ],
        child: CatchUpCard(
          channel: plain('old'),
          channelId: 'old',
          entry: null,
          newLineId: null,
          viewer: viewer,
          onOpen: (_, _, _) {},
          onDecide: (_) {},
          onReplied: () {},
        ),
      ),
    );
    await tester.pump();
    await tester.enterText(field, 'hi');
    await tester.pump();
    await tester.tap(sendButton);
    await tester.pump();
    expect(lookups, ['old']);
    expect(sent.single.mentions, [agent]);
  });

  testWidgets('a Solo thread reply lands even when no agent can be picked', (
    tester,
  ) async {
    final sent = <Sent>[];
    await tester.pumpWidget(
      WidgetHelpers.testable(
        overrides: [
          ...cardOverrides(),
          myPubkeyProvider.overrideWithValue(viewer),
          // The sender only: this test brings its own agent lookup.
          sendOverrides(sent, []).first,
          catchUpSoloRecipientsProvider.overrideWithValue(
            (_, _) async => throw StateError('Choose an agent'),
          ),
        ],
        child: CatchUpCard(
          channel: solo('ios'),
          channelId: 'ios',
          rootId: 'root1',
          entry: null,
          newLineId: null,
          viewer: viewer,
          onOpen: (_, _, _) {},
          onDecide: (_) {},
          onReplied: () {},
        ),
      ),
    );
    await tester.pump();
    await tester.enterText(field, 'ok');
    await tester.pump();
    await tester.tap(sendButton);
    await tester.pump();
    expect(sent.single.rootId, 'root1');
    expect(sent.single.mentions, isNull);
  });
}
