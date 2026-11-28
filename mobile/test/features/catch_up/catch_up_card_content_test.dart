// A Catch Up card shows a message the way the channel page does: Markdown
// formatted, and attachments as image previews, not raw text and links.
import 'dart:convert';

import 'package:buzz/features/catch_up/catch_up_card.dart';
import 'package:buzz/features/catch_up/catch_up_messages.dart';
import 'package:buzz/features/channels/message_content.dart';
import 'package:buzz/features/channels/message_mention_pill.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../../helpers/widget_helpers.dart';
import 'catch_up_card_test.dart' show author, cardOverrides, launch;

const _media = 'https://snackvalley.wesnack.app/media';
const _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aL1sAAAAASUVORK5CYII=';

Future<List<Uri>> _pump(
  WidgetTester tester,
  String content, {
  List<List<String>> tags = const [],
  Map<String, UserProfile> profiles = const {},
}) async {
  final fetched = <Uri>[];
  await tester.pumpWidget(
    WidgetHelpers.testable(
      overrides: [
        ...cardOverrides(
          timeline: [
            CatchUpMessage(
              id: 'm1',
              pubkey: author,
              content: content,
              createdAt: 100,
              tags: tags,
            ),
          ],
          profiles: profiles,
        ),
        mediaGetAuthServiceProvider.overrideWithValue(
          MediaGetAuthService(
            baseUrl: 'https://snackvalley.wesnack.app',
            nsec: null,
          ),
        ),
        mediaHttpClientProvider.overrideWithValue(
          MockClient((request) async {
            fetched.add(request.url);
            return http.Response.bytes(base64Decode(_png), 200);
          }),
        ),
      ],
      child: CatchUpCard(
        channel: launch,
        channelId: 'launch',
        entry: null,
        newLineId: null,
        viewer: 'a' * 64,
        onOpen: (_, _, _) {},
        onDecide: (_) {},
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
  return fetched;
}

Finder _rich(String text) => find.byWidgetPredicate(
  (widget) => widget is RichText && widget.text.toPlainText().contains(text),
);

bool _bold(WidgetTester tester, String text) {
  var found = false;
  for (final rich in tester.widgetList<RichText>(find.byType(RichText))) {
    rich.text.visitChildren((span) {
      if (span is TextSpan &&
          (span.text ?? '').contains(text) &&
          (span.style?.fontWeight?.value ?? 400) >= 600) {
        found = true;
      }
      return !found;
    });
  }
  return found;
}

Finder _preview(String url) =>
    find.byKey(ValueKey('message-media-image-preview:$url'));

void main() {
  testWidgets('formats bold, lists, links, code and headings', (tester) async {
    await _pump(
      tester,
      '## Status\n\n'
      '**Evidence:** it shipped\n\n'
      '- first point\n'
      '- second point\n\n'
      'See [the PR](https://github.com/andrewsiah/buzz/pull/9) and `flutter test`.\n\n'
      '```\nvoid main() {}\n```',
    );
    expect(find.byType(MessageContent), findsOneWidget);
    expect(_bold(tester, 'Evidence:'), isTrue);
    expect(_rich('**'), findsNothing);
    expect(_rich('## Status'), findsNothing);
    expect(_rich('Status'), findsWidgets);
    expect(_rich('first point'), findsWidgets);
    expect(_rich('- first point'), findsNothing);
    expect(_rich('the PR'), findsWidgets);
    expect(_rich('](https://'), findsNothing);
    expect(_rich('`flutter test`'), findsNothing);
    expect(_rich('void main() {}'), findsWidgets);
    expect(_rich('```'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'shows a snackvalley image link as a preview, fetched with auth',
    (tester) async {
      final url = '$_media/${'38da' * 16}.png';
      final fetched = await _pump(
        tester,
        'Desktop, dark:\n![desktop dark]($url)',
      );
      expect(_preview(url), findsOneWidget);
      expect(_rich('snackvalley.wesnack.app'), findsNothing);
      expect(_rich('![desktop dark]'), findsNothing);
      expect(_rich('Desktop, dark:'), findsWidgets);
      expect(fetched.map((u) => u.toString()), contains(url));
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('shows a mention as a chip, as the channel does', (tester) async {
    // Bound by the profile name the text was typed with, not the card's
    // contextual author label ('Ada' here).
    final kiss = 'c' * 64;
    await _pump(
      tester,
      '@Kiss please check this',
      tags: [
        ['p', kiss],
      ],
      profiles: {kiss: UserProfile(pubkey: kiss, displayName: 'Kiss')},
    );
    expect(find.byType(MessageMentionPill), findsOneWidget);
    expect(_rich('@Kiss'), findsNothing);
    expect(_rich('please check this'), findsWidgets);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('shows several images as previews, not links', (tester) async {
    final urls = [
      for (final c in ['12dc', 'b0dd', '5d00']) '$_media/${c * 16}.png',
    ];
    await _pump(
      tester,
      [
        'Phone, light:\n![phone light](${urls[0]})',
        'Phone, dark:\n![phone dark](${urls[1]})',
        'A normal month:\n![healthy month](${urls[2]})',
      ].join('\n\n'),
    );
    for (final url in urls) {
      expect(_preview(url), findsOneWidget, reason: url);
    }
    expect(_rich('snackvalley.wesnack.app'), findsNothing);
    expect(_rich('A normal month:'), findsWidgets);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('shows uploaded photos (imeta) with their text', (tester) async {
    final one = '$_media/${'aa11' * 16}.jpg';
    final two = '$_media/${'bb22' * 16}.jpg';
    await _pump(
      tester,
      'two photos from today\n![image]($one)\n![image]($two)',
      tags: [
        ['imeta', 'url $one', 'm image/jpeg', 'dim 800x600'],
        ['imeta', 'url $two', 'm image/jpeg', 'dim 600x800'],
      ],
    );
    expect(_rich('two photos from today'), findsWidgets);
    expect(_rich('snackvalley.wesnack.app'), findsNothing);
    // Trailing photos page through one carousel, as in the channel.
    expect(
      find.byKey(const ValueKey('message-media-carousel')),
      findsOneWidget,
    );
    for (final url in [one, two]) {
      expect(
        find.byKey(ValueKey('message-media-carousel-item:$url')),
        findsOneWidget,
      );
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('lays out a long formatted message without overflow', (
    tester,
  ) async {
    final long = [
      for (var i = 0; i < 80; i++) '- **item $i:** ${'words ' * 20}',
    ].join('\n');
    await _pump(tester, long);
    expect(tester.takeException(), isNull);
    expect(_bold(tester, 'item 0:'), isTrue);
    // The card scrolls; it never paints Markdown syntax.
    expect(_rich('**item'), findsNothing);
    await tester.drag(find.byType(ListView).first, const Offset(0, -3000));
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
