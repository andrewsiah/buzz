import 'dart:async';
import 'dart:io';

import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_detail_page.dart';
import 'package:buzz/features/channels/outbox/outbox_provider.dart';
import 'package:buzz/features/channels/send_message_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/buzz_icons.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/upload_progress_ring.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/fake_relay.dart';

const _channelId = '11111111-2222-4333-8444-555555555555';

final _channel = Channel(
  id: _channelId,
  name: 'general',
  channelType: 'stream',
  visibility: 'open',
  description: 'General discussion',
  createdBy: 'abc123',
  createdAt: DateTime(2025),
  memberCount: 5,
  isMember: true,
);

/// Uploads that finish only when the test says so.
class _Uploads {
  final calls = <OutboxAttachment>[];
  final pending = <Completer<void>>[];

  Future<({String url, List<String> imeta, String markdown})> call(
    OutboxAttachment attachment,
  ) async {
    calls.add(attachment);
    final gate = Completer<void>();
    pending.add(gate);
    await gate.future;
    final n = calls.length;
    final url = 'https://relay.example.org/media/${'$n'.padLeft(64, 'a')}.jpg';
    return (
      url: url,
      imeta: ['imeta', 'url $url', 'm image/jpeg'],
      markdown: '![image]($url)',
    );
  }

  void finishNext() => pending.removeAt(0).complete();
}

void main() {
  testWidgets('Send means sent: shown at once, delivered after leaving the '
      'chat, across a relaunch, through refusals, never twice', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(UploadProgress.instance.clearForTest);
    final relay = FakeRelay();
    final uploads = _Uploads();
    final photos = await tester.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('outbox-journey');
      return [
        for (var i = 0; i < 3; i++)
          (await File('${dir.path}/p$i.jpg').writeAsBytes([i, 1, 2])).path,
      ];
    });

    late GlobalKey<NavigatorState> navigator;
    var launches = 0;
    Future<void> launch({bool chatOpen = true}) async {
      // Every launch after the first is a fresh app process.
      if (launches++ > 0) relay.relaunch();
      await tester.pumpWidget(
        ProviderScope(
          key: UniqueKey(),
          overrides: [
            ...relay.overrides,
            savedPrefsProvider.overrideWithValue(prefs),
            appLifecycleProvider.overrideWith(_Resumed.new),
            outboxUploaderProvider.overrideWithValue(uploads.call),
          ],
          child: _AppRoot(
            child: MaterialApp(
              navigatorKey: navigator = GlobalKey<NavigatorState>(),
              theme: AppTheme.light(),
              home: const _Elsewhere(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      if (chatOpen) {
        unawaited(
          navigator.currentState!.push(
            MaterialPageRoute<void>(
              builder: (_) => ChannelDetailPage(channel: _channel),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }
    }

    ProviderContainer container() =>
        ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));

    Iterable<NostrEvent> sent(String text) => relay.published.where(
      (e) => e.kind == EventKind.streamMessage && e.content.startsWith(text),
    );
    Iterable<NostrEvent> stored(String text) => relay.stored.where(
      (e) => e.kind == EventKind.streamMessage && e.content.startsWith(text),
    );
    final retry = find.text('Not sent · Tap to retry');

    await launch();

    // 1. Text: shown and the composer cleared at once, before the relay
    // answers; delivered once.
    final ok = relay.holdOk();
    if (find.byType(TextField).evaluate().isEmpty) {
      await tester.tap(find.text('Message #general'));
      await tester.pumpAndSettle();
    }
    await tester.enterText(find.byType(TextField), 'hello team');
    await tester.pump();
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await tester.pump();
    await tester.pump();
    expect(find.text('hello team'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      isEmpty,
    );
    expect(relay.outbox.items, hasLength(1), reason: 'on disk before sent');
    ok.complete();
    await tester.pumpAndSettle();
    expect(stored('hello team'), hasLength(1));
    expect(relay.outbox.items, isEmpty);

    // 2. Three photos, then leave the chat before they upload. The message is
    // on screen at once, and still goes out after the chat is gone.
    await container()
        .read(sendMessageProvider)
        .call(
          channelId: _channelId,
          content: 'three photos',
          attachments: [
            for (final path in photos!)
              OutboxAttachment(path: path, kind: OutboxAttachmentKind.image),
          ],
        );
    await tester.pump();
    expect(find.text('three photos'), findsOneWidget);
    expect(find.byType(MediaImage), findsWidgets);
    expect(retry, findsNothing, reason: 'no failure state while in flight');
    // All three upload at once, each photo with a light ring of its bytes.
    expect(uploads.calls, hasLength(3));
    final rings = find.byType(UploadProgressRing);
    expect(rings, findsWidgets);
    UploadProgress.instance.report(uploads.calls.first.path, 0.6);
    await tester.pump();
    expect(
      find.byWidgetPredicate(
        (widget) => widget is UploadProgressRing && widget.progress == 0.6,
      ),
      findsOneWidget,
    );
    navigator.currentState!.pop();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('another app'), findsOneWidget);
    for (var i = 0; i < 3; i++) {
      await tester.pump();
      uploads.finishNext();
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(uploads.calls, hasLength(3));
    for (final call in uploads.calls) {
      expect(UploadProgress.instance.of(call.path), isNull, reason: 'no ring');
    }
    final photoEvent = stored('three photos').single;
    expect(photoEvent.tags.where((t) => t.first == 'imeta'), hasLength(3));
    expect(photoEvent.content, contains('relay.example.org/media/'));
    expect(photoEvent.content, isNot(contains('outbox.invalid')));

    // Local files never finish decoding under fake async; drop the local
    // previews so later chat screens can settle.
    LocalMediaAliases.clearForTest();

    // 3. Kill mid-upload, relaunch: it resumes where it stopped (one upload
    // done stays done) and is sent once.
    await launch();
    await container()
        .read(sendMessageProvider)
        .call(
          channelId: _channelId,
          content: 'survives a kill',
          attachments: [
            for (final path in photos.take(2))
              OutboxAttachment(path: path, kind: OutboxAttachmentKind.image),
          ],
        );
    await tester.pump();
    uploads.finishNext();
    await tester.pump();
    await tester.pump();
    final callsBeforeKill = uploads.calls.length;
    await tester.pumpWidget(const SizedBox()); // app killed
    uploads.pending.clear();
    await launch(chatOpen: false);
    await tester.pump();
    expect(uploads.calls.length, callsBeforeKill + 1, reason: 'only the rest');
    uploads.finishNext();
    await tester.pumpAndSettle();
    expect(stored('survives a kill'), hasLength(1));
    expect(relay.outbox.items, isEmpty);

    // 4. Bad network: passing refusals are retried on their own with the
    // same event; a lost acknowledgement resend is a duplicate, not a copy.
    relay.rejectNext('error: try later');
    relay.rejectNext('error: try later');
    await container()
        .read(sendMessageProvider)
        .call(channelId: _channelId, content: 'flaky network');
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(sent('flaky network').map((e) => e.id).toSet(), hasLength(1));
    expect(stored('flaky network'), hasLength(1));

    // 5. A refusal retrying cannot fix: "Not sent · Tap to retry" on the
    // bubble, never dropped; Tap sends the same event.
    LocalMediaAliases.clearForTest();
    await launch();
    relay.rejectNext('blocked: slow down');
    await container()
        .read(sendMessageProvider)
        .call(channelId: _channelId, content: 'needs a tap');
    await tester.pumpAndSettle();
    expect(find.text('needs a tap'), findsOneWidget);
    expect(retry, findsOneWidget);
    expect(relay.outbox.items.values.single.failed, isTrue);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(retry, findsNothing);
    expect(sent('needs a tap').map((e) => e.id).toSet(), hasLength(1));
    expect(stored('needs a tap'), hasLength(1));
    expect(relay.outbox.items, isEmpty);

    // 6. The user can also let a refused message go: Delete removes the
    // bubble and the record, and nothing is sent later.
    relay.rejectNext('blocked: slow down');
    await container()
        .read(sendMessageProvider)
        .call(channelId: _channelId, content: 'let it go');
    await tester.pumpAndSettle();
    expect(retry, findsOneWidget);
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.text('let it go'), findsNothing);
    expect(relay.outbox.items, isEmpty);
    container().read(outboxProvider.notifier).resumeAll();
    await tester.pumpAndSettle();
    expect(stored('let it go'), isEmpty);
  });
}

/// Like the app root, keeps the outbox alive for the whole app.
class _AppRoot extends ConsumerWidget {
  final Widget child;

  const _AppRoot({required this.child});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.listen(outboxProvider, (_, _) {});
    return child;
  }
}

class _Elsewhere extends StatelessWidget {
  const _Elsewhere();

  @override
  Widget build(BuildContext context) =>
      const Scaffold(body: Text('another app'));
}

class _Resumed extends AppLifecycleNotifier {
  @override
  AppLifecycleState build() => AppLifecycleState.resumed;
}
