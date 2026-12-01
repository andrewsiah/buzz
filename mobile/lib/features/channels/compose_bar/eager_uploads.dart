part of '../compose_bar.dart';

/// One attachment's upload, started when the photo was picked or at Send.
///
/// Tells its listeners when the bytes sent move by at least 1%, and when it
/// finishes or fails, so the composer thumbnail can draw its ring.
class _AttachmentUpload extends ChangeNotifier {
  final MediaUploadService service;
  final _PendingAttachment attachment;
  final UploadCancellationToken token = UploadCancellationToken();
  late final Future<BlobDescriptor> future;
  double progress = 0;
  double _shownProgress = 0;
  bool failed = false;
  bool done = false;

  /// Told of each progress change once Send is waiting on this upload.
  VoidCallback? onProgress;

  _AttachmentUpload.start(
    this.service,
    this.attachment,
    _ComposerUploadSlots slots,
  ) {
    future = slots.run(token, () {
      return _uploadPendingAttachment(
        service,
        attachment,
        onProgress: (value) {
          // A retry restarts the byte count; the ring never moves backwards.
          if (value <= progress) return;
          progress = value;
          onProgress?.call();
          if (value - _shownProgress >= 0.01 || value == 1) {
            _shownProgress = value;
            notifyListeners();
          }
        },
        cancellationToken: token,
      );
    });
    // Errors surface when Send awaits the upload; until then they only mark
    // it as needing a fresh start (and show the retry on the thumbnail).
    future.then<void>(
      (_) {
        done = true;
        notifyListeners();
      },
      onError: (_) {
        failed = true;
        notifyListeners();
      },
    );
  }

  /// Failed for a reason other than the person removing the photo.
  bool get showsFailure => failed && !token.isCancelled;
}

/// A first-come, first-served limit on attachment uploads in progress.
class _ComposerUploadSlots {
  int _free;
  final _waiting = <Completer<void>>[];

  _ComposerUploadSlots(this._free);

  Future<T> run<T>(
    UploadCancellationToken token,
    Future<T> Function() action,
  ) async {
    if (_free > 0) {
      _free -= 1;
    } else {
      final turn = Completer<void>();
      _waiting.add(turn);
      // A cancelled upload leaves the line instead of waiting for a turn.
      await Future.any([turn.future, token.whenCancelled]);
      if (!turn.isCompleted) {
        _waiting.remove(turn);
        throw const UploadCancelledException();
      }
    }
    try {
      if (token.isCancelled) throw const UploadCancelledException();
      return await action();
    } finally {
      if (_waiting.isNotEmpty) {
        _waiting.removeAt(0).complete();
      } else {
        _free += 1;
      }
    }
  }
}

/// Attachments read, resized and sent at once: a typical multi-photo pick
/// (up to 6) all starts together, while a bigger pick doesn't hold every
/// original photo in memory together. The upload service itself sends at
/// most [maxConcurrentMediaUploads] at a time.
const _composerPreparingAttachments = 6;

/// Starts uploading composer photos as soon as they're picked, so the upload
/// runs while the person types instead of after they tap Send. Nothing is
/// posted until Send; an attachment removed before then has its upload
/// cancelled. Listeners hear about every upload's progress, finish or failure.
class _EagerAttachmentUploads extends ChangeNotifier {
  /// The upload service in use now (it changes with the community).
  final MediaUploadService Function() _service;
  final _byId = <int, _AttachmentUpload>{};

  _EagerAttachmentUploads(this._service);
  final _slots = _ComposerUploadSlots(_composerPreparingAttachments);

  /// The upload of the attachment [id] while the composer still holds it.
  _AttachmentUpload? uploadFor(int id) => _byId[id];

  _AttachmentUpload _start(
    MediaUploadService service,
    _PendingAttachment attachment,
  ) {
    final upload = _AttachmentUpload.start(service, attachment, _slots)
      ..addListener(notifyListeners);
    _byId[attachment.id] = upload;
    return upload;
  }

  _AttachmentUpload? _drop(int id) =>
      _byId.remove(id)?..removeListener(notifyListeners);

  /// Starts uploads for new photos and cancels those no longer attached.
  void sync(MediaUploadService service, List<_PendingAttachment> attachments) {
    final attachedIds = {for (final attachment in attachments) attachment.id};
    for (final id in _byId.keys.toList()) {
      if (!attachedIds.contains(id)) _drop(id)!.token.cancel();
    }
    for (final attachment in attachments) {
      if (attachment.kind != _PendingAttachmentKind.image) continue;
      final existing = _byId[attachment.id];
      if (existing != null && identical(existing.service, service)) continue;
      _drop(attachment.id)?.token.cancel();
      _start(service, attachment);
    }
  }

  /// Tap to retry on a thumbnail whose upload failed.
  void retry(int id) {
    final failed = _byId[id];
    if (failed == null || !failed.failed) return;
    _drop(id);
    _start(_service(), failed.attachment);
    notifyListeners();
  }

  /// Hands [attachment]'s upload to Send: the eager one when it is still
  /// good for [service], otherwise a fresh one.
  _AttachmentUpload take(
    MediaUploadService service,
    _PendingAttachment attachment,
  ) {
    final eager = _drop(attachment.id);
    if (eager != null && identical(eager.service, service) && !eager.failed) {
      return eager;
    }
    eager?.token.cancel();
    return _AttachmentUpload.start(service, attachment, _slots);
  }

  @override
  void dispose() {
    for (final id in _byId.keys.toList()) {
      _drop(id)!.token.cancel();
    }
    super.dispose();
  }
}

/// Uploads every attachment at once (the service runs as many as the relay
/// allows) and returns their descriptors in attachment order.
Future<List<BlobDescriptor>> _uploadAttachmentsTogether(
  List<_AttachmentUpload> uploads, {
  required UploadCancellationToken cancellation,
  required ValueChanged<double> onProgress,
}) async {
  if (uploads.isEmpty) return const [];
  unawaited(
    cancellation.whenCancelled.then((_) {
      for (final upload in uploads) {
        upload.token.cancel();
      }
    }),
  );
  void report() => onProgress(
    uploads.fold<double>(0, (sum, upload) => sum + upload.progress) /
        uploads.length,
  );
  for (final upload in uploads) {
    upload.onProgress = report;
  }
  try {
    report();
    return await Future.wait([
      for (final upload in uploads) upload.future,
    ], eagerError: true);
  } catch (_) {
    // One failure fails the send; stop the rest instead of waiting on them.
    for (final upload in uploads) {
      upload.token.cancel();
    }
    rethrow;
  } finally {
    for (final upload in uploads) {
      upload.onProgress = null;
    }
  }
}

/// Carries a photo's head-start upload over to its outbox copy at [path]:
/// the sent bubble's ring picks up where the composer's left off.
void _forwardUploadProgress(_AttachmentUpload upload, String path) {
  final progress = UploadProgress.instance;
  if (upload.done) return;
  progress
    ..begin(path)
    ..report(path, upload.progress);
  void forward() => progress.report(path, upload.progress);
  void stop() => upload.removeListener(forward);
  upload.addListener(forward);
  upload.future.then<void>((_) => stop(), onError: (_) => stop());
}

/// The ring or the retry over a composer photo while its upload runs or
/// after it failed; nothing once it's uploaded.
class _ThumbnailUploadState extends StatelessWidget {
  final _EagerAttachmentUploads uploads;
  final int attachmentId;
  final ValueChanged<int> onRetry;

  const _ThumbnailUploadState({
    required this.uploads,
    required this.attachmentId,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: uploads,
      builder: (context, _) {
        final upload = uploads.uploadFor(attachmentId);
        final Widget child;
        if (upload == null || upload.done) {
          child = const SizedBox.shrink(key: ValueKey('uploaded'));
        } else if (upload.showsFailure) {
          child = Center(
            key: const ValueKey('failed'),
            child: Semantics(
              button: true,
              label: 'Upload failed. Retry',
              onTap: () => onRetry(attachmentId),
              excludeSemantics: true,
              child: GestureDetector(
                key: ValueKey('compose-attachment-retry:$attachmentId'),
                behavior: HitTestBehavior.opaque,
                onTap: () => onRetry(attachmentId),
                child: Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: context.colors.error,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    BuzzIcons.refreshCw,
                    size: 18,
                    color: context.colors.onError,
                  ),
                ),
              ),
            ),
          );
        } else {
          child = IgnorePointer(
            key: const ValueKey('uploading'),
            child: Center(
              child: UploadProgressRing(
                key: ValueKey('compose-attachment-progress:$attachmentId'),
                progress: upload.progress,
                size: 30,
              ),
            ),
          );
        }
        return AnimatedSwitcher(
          duration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 200),
          child: child,
        );
      },
    );
  }
}
