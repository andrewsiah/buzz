part of '../compose_bar_test.dart';

class _FakeVoiceDictation implements VoiceDictation {
  _FakeVoiceDictation({this.denied = false});

  final bool denied;
  final log = <String>[];
  final _levels = StreamController<double>.broadcast();

  final _audio = StreamController<Uint8List>();

  @override
  Stream<double> get levels => _levels.stream;

  @override
  Stream<Uint8List> get audio => _audio.stream;

  @override
  Future<void> start() async {
    log.add('start');
    if (denied) throw const VoiceDictationMicDenied();
    _levels.add(0.6);
  }

  @override
  Future<void> stop() async {
    log.add('stop');
    _audio.add(tonePcm(const Duration(milliseconds: 100)));
    await _audio.close();
  }

  @override
  Future<void> cancel() async => log.add('cancel');

  @override
  Future<void> dispose() async {
    log.add('dispose');
    await _levels.close();
    if (!_audio.isClosed) await _audio.close();
  }
}

void dictationTests() {
  testWidgets('the mic types or sends what was said, like Snack web', (
    tester,
  ) async {
    final sent = <String>[];
    final dictations = <_FakeVoiceDictation>[];
    final heard = <String>[
      'hello there',
      'ship it',
      '',
      'never',
      'kept',
      'kept through a drop',
    ];
    final transcribed = <String>[];
    var denyNext = false;
    var offline = false;
    Completer<void>? hold;

    Widget composer({String? threadHeadId}) => _buildComposeBar(
      threadHeadId: threadHeadId,
      uploadService: _testUploadService(nostr.Keys.generate().nsec),
      onSend: (content, mentionPubkeys, {mediaTags = const []}) async =>
          sent.add(content),
      overrides: [
        voiceDictationFactoryProvider.overrideWithValue(() {
          final dictation = _FakeVoiceDictation(denied: denyNext);
          dictations.add(dictation);
          return dictation;
        }),
        voiceTranscriberProvider.overrideWithValue((channelId, wav) async {
          if (hold != null) await hold.future;
          transcribed.add(channelId);
          if (offline) throw Exception('offline');
          return heard.removeAt(0);
        }),
      ],
    );
    await tester.pumpWidget(composer());
    final mic = find.byKey(const ValueKey('composer-mic')).hitTestable();
    final send = find.ancestor(
      of: find.byIcon(BuzzIcons.arrowUp),
      matching: find.byType(IconButton),
    );

    // Empty composer: the mic sits where Send goes, with a spoken label.
    expect(mic, findsOneWidget);
    expect(find.byTooltip('Voice typing').hitTestable(), findsOneWidget);
    expect(send, findsNothing);

    // X throws the recording away and brings the mic back.
    await tester.tap(mic);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('composer-dictation')), findsOneWidget);
    expect(find.bySemanticsLabel('Listening'), findsOneWidget);
    await tester.tap(find.byTooltip('Cancel voice typing'));
    await tester.pumpAndSettle();
    expect(dictations.single.log, ['start', 'dispose']);
    expect(mic, findsOneWidget);
    expect(transcribed, isEmpty);

    // Stop types the words into the box for editing; then Send sends them.
    await tester.tap(mic);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Stop and turn into text'));
    await tester.pumpAndSettle();
    expect(transcribed, ['channel-1']);
    expect(dictations[1].log, ['start', 'stop', 'dispose']);
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller!.text, 'hello there');
    // With text, Send takes the mic's place and the mic sits just left of it.
    expect(mic, findsOneWidget);
    expect(send.hitTestable(), findsOneWidget);
    expect(
      tester.getCenter(mic).dx,
      lessThan(tester.getCenter(send.hitTestable()).dx),
    );
    expect(sent, isEmpty);
    await tester.tap(send.hitTestable().first);
    await tester.pumpAndSettle();
    expect(sent, ['hello there']);

    // The strip's Send stops and sends in one tap.
    expect(mic, findsOneWidget);
    await tester.tap(mic);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Stop and send'));
    await tester.pumpAndSettle();
    expect(sent, ['hello there', 'ship it']);

    // Hearing nothing sends nothing and says so.
    await tester.tap(mic);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Stop and send'));
    await tester.pumpAndSettle();
    expect(find.text("Didn't catch that. Try again."), findsOneWidget);
    expect(sent, hasLength(2));

    // Cancelling while transcribing drops the words when they arrive.
    hold = Completer<void>();
    await tester.tap(mic);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Stop and send'));
    await tester.pump();
    expect(find.bySemanticsLabel('Turning speech into text'), findsOneWidget);
    await tester.tap(find.byTooltip('Cancel voice typing'));
    await tester.pump();
    hold.complete();
    await tester.pumpAndSettle();
    expect(sent, hasLength(2));
    expect(find.textContaining('never'), findsNothing);

    // Words already on their way to text still land if the app goes to the
    // background; an open mic is thrown away.
    hold = Completer<void>();
    await tester.tap(mic);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Stop and send'));
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    hold.complete();
    hold = null;
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(sent, ['hello there', 'ship it', 'kept']);

    await tester.tap(mic);
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(dictations.last.log, ['start', 'dispose']);
    expect(mic, findsOneWidget);

    // Switching conversations throws an open recording away too.
    await tester.tap(mic);
    await tester.pumpAndSettle();
    await tester.pumpWidget(composer(threadHeadId: 'thread-1'));
    await tester.pumpAndSettle();
    expect(dictations.last.log, ['start', 'dispose']);
    expect(find.byKey(const ValueKey('composer-dictation')), findsNothing);
    expect(sent, hasLength(3));

    // No microphone access: a clear message, and the mic is back.
    denyNext = true;
    await tester.tap(mic);
    await tester.pumpAndSettle();
    expect(
      find.text('Allow microphone access in Settings to talk a message.'),
      findsOneWidget,
    );
    expect(mic, findsOneWidget);
    denyNext = false;

    // Snack can't be reached, even after retries: the recording is kept
    // (not thrown away), and Retry turns it into text once Snack answers.
    // Cancel from there throws it away and clears the message.
    const keptMessage =
        "Couldn't reach Snack. Your recording is kept — tap Retry.";
    offline = true;
    await tester.tap(mic);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Stop and send'));
    await tester.pump(const Duration(seconds: 16));
    await tester.pumpAndSettle();
    expect(find.text(keptMessage), findsOneWidget);
    await tester.tap(find.byTooltip('Cancel voice typing'));
    await tester.pumpAndSettle();
    expect(find.text(keptMessage), findsNothing);
    expect(dictations.last.log, ['start', 'stop', 'dispose']);
    expect(mic, findsOneWidget);

    await tester.tap(mic);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Stop and send'));
    await tester.pump(const Duration(seconds: 16));
    await tester.pumpAndSettle();
    expect(find.text(keptMessage), findsOneWidget);
    expect(dictations.last.log, ['start', 'stop']);
    expect(sent, hasLength(3));
    final retry = find.byKey(const ValueKey('composer-dictation-retry'));
    expect(
      tester.widget<TextButton>(retry).focusNode!.hasFocus,
      isTrue,
      reason: 'Retry takes focus',
    );
    offline = false;
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(sent.last, 'kept through a drop');
    expect(dictations.last.log, ['start', 'stop', 'dispose']);
    expect(mic, findsOneWidget);
  });

  testWidgets('like ChatGPT: Send plus a mic once there is text or a photo, '
      'and talking adds to what is there', (tester) async {
    final sent = <({String content, List<List<String>> media})>[];
    final heard = <String>['with context', 'and more', 'photo note'];
    final uploadService = MediaUploadService(
      baseUrl: 'https://relay.example',
      nsec: nostr.Keys.generate().nsec,
      httpClient: http_testing.MockClient(
        (request) async => http.Response(
          jsonEncode({
            'url': 'https://relay.example/media/test.png',
            'sha256':
                '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
            'size': 16,
            'type': 'image/png',
            'uploaded': 1,
          }),
          200,
        ),
      ),
      pickGalleryVideo: () async => null,
      pickGalleryImage: () async => XFile.fromData(_pngBytes, name: 'tiny.png'),
    );
    await tester.pumpWidget(
      _buildComposeBar(
        uploadService: uploadService,
        onSend: (content, mentionPubkeys, {mediaTags = const []}) async =>
            sent.add((content: content, media: mediaTags)),
        overrides: [
          voiceDictationFactoryProvider.overrideWithValue(
            _FakeVoiceDictation.new,
          ),
          voiceTranscriberProvider.overrideWithValue(
            (channelId, wav) async => heard.removeAt(0),
          ),
        ],
      ),
    );
    final mic = find.byKey(const ValueKey('composer-mic')).hitTestable();
    final send = find
        .ancestor(
          of: find.byIcon(BuzzIcons.arrowUp),
          matching: find.byType(IconButton),
        )
        .hitTestable();
    String text() =>
        tester.widget<TextField>(find.byType(TextField)).controller!.text;
    void expectMicLeftOfSend() {
      expect(mic, findsOneWidget);
      expect(send, findsOneWidget);
      expect(tester.getCenter(mic).dx, lessThan(tester.getCenter(send).dx));
    }

    // 1. Empty: only the mic, in Send's place.
    expect(mic, findsOneWidget);
    expect(send, findsNothing);

    // 2. Text: Send plus the mic beside it.
    await _expandComposer(tester);
    await tester.enterText(find.byType(TextField), 'see this');
    await tester.pumpAndSettle();
    expectMicLeftOfSend();

    // 5. Talking with text there adds to it instead of replacing it.
    await tester.tap(mic);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Stop and turn into text'));
    await tester.pumpAndSettle();
    expect(text(), 'see this with context');
    expectMicLeftOfSend();
    await tester.tap(mic);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Stop and send'));
    await tester.pumpAndSettle();
    expect(sent.single.content, 'see this with context and more');
    sent.clear();

    // 3. A photo alone: Send plus the mic beside it.
    await _openSystemPhotoPicker(tester);
    await tester.pumpAndSettle();
    expect(find.byTooltip('Remove attachment'), findsOneWidget);
    await _expandComposer(tester);
    expect(text(), isEmpty);
    expectMicLeftOfSend();

    // 4. Talking with a photo attached keeps the photo and adds the words.
    await tester.tap(mic);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Stop and turn into text'));
    await tester.pumpAndSettle();
    expect(text(), 'photo note');
    expect(find.byTooltip('Remove attachment'), findsOneWidget);
    expectMicLeftOfSend();
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(sent.single.content, startsWith('photo note'));
    expect(
      sent.single.content,
      contains('https://relay.example/media/test.png'),
    );
    expect(sent.single.media, hasLength(1));

    // Sent: back to just the mic.
    expect(mic, findsOneWidget);
    expect(send, findsNothing);
  });
}
