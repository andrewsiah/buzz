// The choice card's pills: a long option wraps instead of overflowing once
// picked, and taps on a dimmed or picked pill stay in the card rather than
// falling through to the row behind it (Catch Up opens the conversation).
import 'package:buzz/shared/snack_blocks/snack_block.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

const _long =
    'Approve it, post it from my account today, and tell the team in '
    '#general once it is live with the link';

Widget _app(Widget child, {ThemeData? theme}) => ProviderScope(
  child: MaterialApp(
    theme: theme ?? AppTheme.light(),
    home: Scaffold(
      body: Center(child: SizedBox(width: 340, child: child)),
    ),
  ),
);

void main() {
  for (final (name, theme) in [
    ('light', AppTheme.light()),
    ('dark', AppTheme.dark()),
  ]) {
    testWidgets('a long picked option wraps, no overflow ($name)', (
      tester,
    ) async {
      final answers = <String>[];
      await tester.pumpWidget(
        _app(
          SnackBlock(
            language: 'snack-choices',
            code: '{"question":"Post it?","options":["$_long","Skip"]}',
            choiceKey: 'm1',
            onChoice: (option) async => answers.add(option),
          ),
          theme: theme,
        ),
      );
      await tester.tap(find.text(_long));
      await tester.pump();
      expect(answers, [_long]);
      expect(tester.takeException(), isNull);
      expect(find.widgetWithText(FilledButton, _long), findsOne);
    });
  }

  testWidgets('dimmed and picked pills keep their taps', (tester) async {
    var opened = 0;
    final answers = <String>[];
    await tester.pumpWidget(
      _app(
        InkWell(
          onTap: () => opened++,
          child: SnackBlock(
            language: 'snack-choices',
            code: '{"question":"Go?","options":["Yes","No"]}',
            choiceKey: 'm2',
            onChoice: (option) async => answers.add(option),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Yes'));
    await tester.pump();
    expect(answers, ['Yes']);
    await tester.tap(find.text('No'), warnIfMissed: false);
    await tester.tap(find.text('Yes'), warnIfMissed: false);
    await tester.pump();
    expect(answers, ['Yes']);
    expect(opened, 0);
  });

  testWidgets('a card the viewer cannot answer still opens its row', (
    tester,
  ) async {
    var opened = 0;
    await tester.pumpWidget(
      _app(
        InkWell(
          onTap: () => opened++,
          child: const SnackBlock(
            language: 'snack-choices',
            code: '{"question":"Go?","options":["Yes","No"]}',
          ),
        ),
      ),
    );
    await tester.tap(find.text('Yes'));
    await tester.pump();
    expect(opened, 1);
  });
}
