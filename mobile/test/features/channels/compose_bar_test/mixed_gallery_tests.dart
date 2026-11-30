part of '../compose_bar_test.dart';

/// Picks two photos; each upload waits on its own completer.
class _EagerPhotoService extends MediaUploadService {
  _EagerPhotoService([this.names = const ['one.png', 'two.png']])
    : super(
        baseUrl: 'https://relay.example',
        nsec: null,
        pickGalleryImage: () async => null,
        pickGalleryVideo: () async => null,
      );

  final List<String> names;
  final started = <String>[];
  final tokens = <String, UploadCancellationToken?>{};
  final pending = <String, Completer<BlobDescriptor>>{};
  final progress = <String, ValueChanged<double>?>{};

  @override
  Future<List<XFile>> pickGalleryImages() async => [
    for (final name in names)
      XFile.fromData(_pngBytes, name: name, path: '/fixtures/$name'),
  ];

  @override
  Future<BlobDescriptor> uploadImage(
    XFile image, {
    ValueChanged<double>? onProgress,
    UploadCancellationToken? cancellationToken,
  }) {
    final name = image.path.split('/').last;
    started.add(name);
    tokens[name] = cancellationToken;
    progress[name] = onProgress;
    return (pending[name] = Completer<BlobDescriptor>()).future;
  }

  void fail(String name) =>
      pending[name]!.completeError(Exception('upload failed (502)'));

  void finish(String name) => pending[name]!.complete(
    BlobDescriptor(
      url: 'https://relay.example/$name',
      sha256: name,
      size: 10,
      type: 'image/png',
      uploaded: 1,
    ),
  );
}

class _MixedGalleryService extends _FakeVideoUploadService {
  _MixedGalleryService(super.video);
  final uploaded = <String>[];
  @override
  Future<Uint8List?> prepareVideoPoster(String path) async => _gifBytes;
  @override
  Future<List<XFile>> pickGalleryImages() async => [
    XFile.fromData(_pngBytes, name: 'photo.png'),
    video,
  ];
  @override
  Future<BlobDescriptor> uploadImage(
    XFile image, {
    ValueChanged<double>? onProgress,
    UploadCancellationToken? cancellationToken,
  }) async {
    uploaded.add('image');
    return const BlobDescriptor(
      url: 'https://relay.example/photo.png',
      sha256: 'photo',
      size: 10,
      type: 'image/png',
      uploaded: 1,
    );
  }

  @override
  Future<BlobDescriptor> uploadVideo(
    XFile video, {
    ValueChanged<double>? onProgress,
    UploadCancellationToken? cancellationToken,
  }) async {
    uploaded.add('video');
    return super.uploadVideo(
      video,
      onProgress: onProgress,
      cancellationToken: cancellationToken,
    );
  }
}

void _mixedGalleryTests() {
  for (final filename in [
    'camera.MOV',
    'clip.mp4',
    'clip.m4v',
    'clip.3gpp',
    'clip.3g2',
  ]) {
    testWidgets('Photos queues $filename as a video alongside photos', (
      tester,
    ) async {
      // XFile.fromData ignores its name on IO platforms; picker results are paths.
      final video = XFile('/fixtures/$filename');
      final service = _MixedGalleryService(video);
      String? sent;
      await tester.pumpWidget(
        _buildComposeBar(
          uploadService: service,
          onSend:
              (content, mentions, {mediaTags = const <List<String>>[]}) async {
                sent = content;
              },
        ),
      );
      await _openSystemPhotoPicker(tester);
      await tester.pumpAndSettle();
      expect(find.byTooltip('Remove attachment'), findsNWidgets(2));
      // The photo starts uploading as soon as it is picked; the video waits
      // for Send.
      expect(service.uploaded, ['image']);
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is Image &&
              widget.image is MemoryImage &&
              identical((widget.image as MemoryImage).bytes, _gifBytes),
        ),
        findsOneWidget,
      );
      await _expandComposer(tester);
      await tester.tap(find.byIcon(BuzzIcons.arrowUp));
      await tester.pumpAndSettle();
      expect(service.uploaded, ['image', 'video']);
      expect(service.uploadedVideo, same(video));
      expect(sent, contains('![video]'));
    });
  }

  testWidgets('Photos upload as soon as they are picked and Send reuses them', (
    tester,
  ) async {
    final service = _EagerPhotoService();
    String? sent;
    await tester.pumpWidget(
      _buildComposeBar(
        uploadService: service,
        onSend:
            (content, mentions, {mediaTags = const <List<String>>[]}) async {
              sent = content;
            },
      ),
    );
    await _openSystemPhotoPicker(tester);
    await tester.pumpAndSettle();

    expect(find.byTooltip('Remove attachment'), findsNWidgets(2));
    expect(service.started, ['one.png', 'two.png']);

    // The second photo finishes first; the message keeps picker order.
    service.finish('two.png');
    await tester.pump();
    await _expandComposer(tester);
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await tester.pump();
    expect(sent, isNull);
    service.finish('one.png');
    await tester.pumpAndSettle();

    expect(service.started, ['one.png', 'two.png'], reason: 'no re-upload');
    expect(sent, isNotNull);
    expect(
      sent!.indexOf('https://relay.example/one.png'),
      lessThan(sent!.indexOf('https://relay.example/two.png')),
    );
  });

  testWidgets('Removing a picked photo cancels its upload', (tester) async {
    final service = _EagerPhotoService();
    await tester.pumpWidget(
      _buildComposeBar(
        uploadService: service,
        onSend:
            (content, mentions, {mediaTags = const <List<String>>[]}) async {},
      ),
    );
    await _openSystemPhotoPicker(tester);
    await tester.pumpAndSettle();
    expect(service.started, ['one.png', 'two.png']);

    await tester.tap(find.byTooltip('Remove attachment').first);
    await tester.pumpAndSettle();

    expect(find.byTooltip('Remove attachment'), findsOneWidget);
    expect(
      service.tokens.values.where((token) => token!.isCancelled),
      hasLength(1),
    );
    service.finish('one.png');
    service.finish('two.png');
    await tester.pumpAndSettle();
  });

  testWidgets(
    'A picked photo shows its upload filling, and retries a failure',
    (tester) async {
      final service = _EagerPhotoService();
      String? sent;
      await tester.pumpWidget(
        _buildComposeBar(
          uploadService: service,
          onSend:
              (content, mentions, {mediaTags = const <List<String>>[]}) async {
                sent = content;
              },
        ),
      );
      await _openSystemPhotoPicker(tester);
      await tester.pumpAndSettle();
      Finder ring(double progress) => find.byWidgetPredicate(
        (widget) => widget is UploadProgressRing && widget.progress == progress,
      );
      final retry = find.bySemanticsLabel('Upload failed. Retry');

      // Both rings show the moment the photos are picked.
      expect(ring(0), findsNWidgets(2));

      service.progress['one.png']!(0.5);
      await tester.pumpAndSettle();
      expect(ring(0.5), findsOneWidget);
      expect(
        tester.getSemantics(find.byType(UploadProgressRing).first),
        isSemantics(label: 'Uploading', value: '50%'),
      );

      // A failed upload says so on its thumbnail; tapping retries it.
      service.fail('two.png');
      await tester.pumpAndSettle();
      expect(retry, findsOneWidget);
      expect(find.byType(UploadProgressRing), findsOneWidget);
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(service.started, ['one.png', 'two.png', 'two.png']);
      expect(retry, findsNothing);
      expect(ring(0), findsOneWidget);

      // Finished uploads drop their rings; Send reuses them.
      service.finish('one.png');
      service.finish('two.png');
      await tester.pumpAndSettle();
      expect(find.byType(UploadProgressRing), findsNothing);
      await _expandComposer(tester);
      await tester.tap(find.byIcon(BuzzIcons.arrowUp));
      await tester.pumpAndSettle();
      expect(service.started, hasLength(3), reason: 'no re-upload');
      expect(sent, contains('https://relay.example/two.png'));
    },
  );

  testWidgets('A big pick prepares six photos at a time', (tester) async {
    final service = _EagerPhotoService([
      for (var i = 1; i <= 8; i++) 'p$i.png',
    ]);
    String? sent;
    await tester.pumpWidget(
      _buildComposeBar(
        uploadService: service,
        onSend:
            (content, mentions, {mediaTags = const <List<String>>[]}) async {
              sent = content;
            },
      ),
    );
    await _openSystemPhotoPicker(tester);
    await tester.pumpAndSettle();
    expect(service.started, [for (var i = 1; i <= 6; i++) 'p$i.png']);

    service.finish('p2.png');
    await tester.pumpAndSettle();
    expect(service.started, [for (var i = 1; i <= 7; i++) 'p$i.png']);

    for (final name in ['p1.png', 'p3.png', 'p4.png', 'p5.png', 'p6.png']) {
      service.finish(name);
    }
    await tester.pumpAndSettle();
    service.finish('p7.png');
    service.finish('p8.png');
    await _expandComposer(tester);
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await tester.pumpAndSettle();
    expect(service.started, hasLength(8), reason: 'no re-upload');
    for (var i = 1; i < 8; i++) {
      expect(
        sent!.indexOf('/p$i.png'),
        lessThan(sent!.indexOf('/p${i + 1}.png')),
      );
    }
  });
}
