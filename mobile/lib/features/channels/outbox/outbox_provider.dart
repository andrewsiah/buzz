import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:image_picker/image_picker.dart' show XFile;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../../../shared/community/community_changed_error.dart';
import '../../../shared/crypto/event_signing.dart';
import '../../../shared/relay/relay.dart';
import '../channel_messages_provider.dart';
import '../local_message_send_animation_provider.dart';
import '../me/me_messages_provider.dart';
import 'outbox_item.dart';
import 'outbox_store.dart';

export 'outbox_item.dart';

/// Keeps iOS from suspending the app while a message is still going out
/// (`UIApplication.beginBackgroundTask`). A no-op elsewhere and in tests.
class OutboxBackgroundTask {
  static const _channel = MethodChannel('snack/outbox_background');

  /// Native `begin` is idempotent and starts a fresh task after iOS ended
  /// the last one, so every change is passed through.
  Future<void> hold(bool hold) async {
    if (kIsWeb || !Platform.isIOS) return;
    try {
      await _channel.invokeMethod<void>(hold ? 'begin' : 'end');
    } catch (_) {
      // Older native shells without the channel still deliver in foreground.
    }
  }
}

final outboxStoreProvider = Provider<OutboxStore>((ref) => OutboxStore());

final outboxBackgroundTaskProvider = Provider<OutboxBackgroundTask>(
  (ref) => OutboxBackgroundTask(),
);

/// A finished upload: its URL plus the event's `imeta` tag and link.
typedef OutboxUpload = ({String url, List<String> imeta, String markdown});

/// Uploads the files of an outbox message. Overridable in tests.
///
/// Reports byte progress to [UploadProgress] under the attachment's path, so
/// the bubble's photo draws its ring.
typedef OutboxUploader =
    Future<OutboxUpload> Function(OutboxAttachment attachment);

final outboxUploaderProvider = Provider<OutboxUploader>((ref) {
  return (attachment) async {
    final service = ref.read(mediaUploadServiceProvider);
    final file = XFile(attachment.path, name: attachment.filename);
    void progress(double value) =>
        UploadProgress.instance.report(attachment.path, value);
    final descriptor = await switch (attachment.kind) {
      OutboxAttachmentKind.image => service.uploadImage(
        file,
        onProgress: progress,
      ),
      OutboxAttachmentKind.video => service.uploadVideo(
        file,
        onProgress: progress,
      ),
      OutboxAttachmentKind.voiceNote => service.uploadVoiceNote(
        file,
        duration: Duration(milliseconds: attachment.durationMs ?? 0),
        onProgress: progress,
      ),
      OutboxAttachmentKind.file => service.uploadFile(
        file,
        onProgress: progress,
      ),
    };
    return (
      url: descriptor.url,
      imeta: descriptor.toImetaTag(),
      markdown: descriptor.toMarkdownImage(),
    );
  };
});

/// Retries before a bubble says "Not sent". Delivery still resumes on its own
/// when the app comes back or the connection returns.
const outboxAttemptsBeforeFailed = 8;

Duration outboxBackoff(int attempt) =>
    Duration(seconds: math.min(30, 1 << math.min(attempt, 5)));

const _permanentMark = 'permanent: ';

/// Errors that retrying the same bytes cannot fix.
bool isPermanentOutboxError(Object error) {
  if (error is MediaPolicyUploadException) return true;
  final text = error.toString().toLowerCase();
  if (text.startsWith(_permanentMark)) return true;
  const relayRefusals = ['invalid:', 'blocked:', 'restricted:', 'pow:'];
  if (relayRefusals.any(text.contains)) return true;
  const fileProblems = [
    'too large',
    'is empty',
    'unsupported',
    "aren't available",
  ];
  return fileProblems.any(text.contains);
}

String communityKeyFor(RelayConfig config) {
  final pubkey = pubkeyForNsec(config.nsec);
  return '${config.baseUrl}|${pubkey ?? ''}';
}

String? pubkeyForNsec(String? nsec) {
  if (nsec == null || nsec.isEmpty) return null;
  try {
    final hex = nostr.Nip19.decode(payload: nsec).data;
    if (hex.isEmpty) return null;
    return derivePublicKeyHex(hex);
  } catch (_) {
    return null;
  }
}

/// The outbox: every message the user sent that the relay has not yet
/// confirmed, keyed by outbox id.
///
/// Send writes the message to disk and shows it as sent right away. This
/// provider lives for the whole app (not the chat page), uploads the files,
/// signs the event once, and publishes it, retrying with backoff. It picks up
/// again after the chat closes, the app comes back from the background, the
/// connection returns, or the app is relaunched.
class OutboxNotifier extends Notifier<Map<String, OutboxItem>> {
  final Set<String> _running = {};
  final Set<String> _shown = {};
  final Map<String, Completer<void>> _wakers = {};
  bool _loaded = false;
  Future<void>? _loading;

  OutboxStore get _store => ref.read(outboxStoreProvider);

  @override
  Map<String, OutboxItem> build() {
    ref.listen(relayConfigProvider, (previous, next) {
      if (previous == null ||
          communityKeyFor(previous) != communityKeyFor(next)) {
        // The new community's chats start empty; draw its outbox again.
        _shown.clear();
        _showAndKickAll();
      }
    });
    ref.listen(relaySessionProvider, (previous, next) {
      if (next.status == SessionStatus.connected &&
          previous?.status != SessionStatus.connected) {
        resumeAll();
      }
    });
    ref.listen(appLifecycleProvider, (previous, next) {
      if (next == AppLifecycleState.resumed &&
          previous != AppLifecycleState.resumed) {
        resumeAll();
      }
    });
    ref.onDispose(() {
      for (final waker in _wakers.values) {
        if (!waker.isCompleted) waker.complete();
      }
    });
    Future.microtask(ensureLoaded);
    return const {};
  }

  /// Loads what a previous run left on disk (once), shows it and sends it.
  Future<void> ensureLoaded() => _loading ??= _load();

  Future<void> _load() async {
    final List<OutboxItem> saved;
    try {
      saved = await _store.loadAll();
    } catch (error) {
      // Tried again on the next resume or reconnect.
      debugPrint('[Outbox] load failed: $error');
      _loading = null;
      return;
    }
    if (!ref.mounted) return;
    state = {for (final item in saved) item.id: item, ...state};
    _loaded = true;
    unawaited(_store.pruneMedia(state.keys.toSet()));
    _showAndKickAll();
  }

  /// The outbox message drawn as [eventId], if any.
  OutboxItem? itemForEvent(String eventId) {
    for (final item in state.values) {
      if (item.displayedEventId == eventId || item.placeholderId == eventId) {
        return item;
      }
    }
    return null;
  }

  /// Saves [item] to disk, shows it in the chat as sent, and starts sending.
  ///
  /// Returns once the message is safe on disk and on screen; delivery runs on.
  Future<void> enqueue(OutboxItem item, {bool animate = true}) async {
    await _store.save(item);
    if (!ref.mounted) return;
    state = {...state, item.id: item};
    _show(item, animate: animate);
    _kick(item.id);
  }

  /// Tap to retry on a "Not sent" bubble.
  Future<void> retry(String itemId) async {
    final item = state[itemId];
    if (item == null) return;
    await _update(item.copyWith(failed: false, attempts: 0, clearError: true));
    _kick(itemId);
  }

  /// Discards a message the user deleted before it went out: its record,
  /// its files and its bubble. Returns the item, or null if it wasn't here.
  Future<OutboxItem?> cancel(String itemId) async {
    final item = state[itemId];
    if (item == null) return null;
    state = {...state}..remove(itemId);
    _headStarts.removeWhere((key, _) => key.startsWith('$itemId/'));
    for (final attachment in item.attachments) {
      UploadProgress.instance.end(attachment.path);
    }
    final waker = _wakers[itemId];
    if (waker != null && !waker.isCompleted) waker.complete();
    await _store.delete(itemId);
    try {
      _messages(item).removeLocalMessage(item.displayedEventId);
    } catch (_) {}
    _shown.remove(item.displayedEventId);
    return item;
  }

  /// Uploads already under way when Send was tapped (started at pick), by
  /// `itemId/index`. Used once; if one fails the outbox uploads it itself.
  final Map<String, Future<OutboxUpload>> _headStarts = {};

  void giveHeadStart(String itemId, int index, Future<OutboxUpload> upload) {
    upload.ignore();
    _headStarts['$itemId/$index'] = upload;
  }

  /// Wakes everything waiting: after a reconnect, a resume or a relaunch.
  /// Items that gave up on a passing error get another full round.
  void resumeAll() {
    if (!_loaded) {
      unawaited(ensureLoaded());
      return;
    }
    for (final item in state.values.toList()) {
      if (item.failed && !isPermanentOutboxError(item.lastError ?? '')) {
        unawaited(
          _update(item.copyWith(failed: false, attempts: 0)).then((_) {
            _kick(item.id);
          }),
        );
      }
    }
    for (final waker in _wakers.values.toList()) {
      if (!waker.isCompleted) waker.complete();
    }
    _showAndKickAll();
  }

  void _showAndKickAll() {
    if (!_loaded) return;
    final key = communityKeyFor(ref.read(relayConfigProvider));
    for (final item in state.values) {
      if (item.communityKey != key) continue;
      _show(item, animate: false);
      _kick(item.id);
    }
  }

  ChannelMessagesNotifier _messages(OutboxItem item) => ref.read(
    (item.personal ? meMessagesProvider : channelMessagesProvider)(
      item.channelId,
    ).notifier,
  );

  String? _authorFor(OutboxItem item) {
    final sep = item.communityKey.lastIndexOf('|');
    final pubkey = item.communityKey.substring(sep + 1);
    return pubkey.isEmpty ? null : pubkey;
  }

  void _registerAliases(OutboxItem item) {
    for (var i = 0; i < item.attachments.length; i++) {
      final attachment = item.attachments[i];
      LocalMediaAliases.register(
        outboxLocalMediaUrl(item.id, i, attachment),
        attachment.path,
      );
      final uploaded = attachment.uploadedUrl;
      if (uploaded != null) {
        LocalMediaAliases.register(uploaded, attachment.path);
      }
    }
  }

  /// Puts the bubble for [item] in its chat, once per run.
  void _show(OutboxItem item, {required bool animate}) {
    if (item.communityKey != communityKeyFor(ref.read(relayConfigProvider))) {
      return;
    }
    _registerAliases(item);
    final shownId = item.displayedEventId;
    if (!_shown.add(shownId)) return;
    final author = _authorFor(item);
    if (author == null) return;
    final event = item.signed ?? item.placeholder(author);
    try {
      if (animate) {
        ref
            .read(localMessageSendAnimationProvider(item.channelId).notifier)
            .mark(event.id);
      }
      _messages(item).addLocalMessage(event);
    } catch (error) {
      _shown.remove(shownId);
      debugPrint('[Outbox] could not show ${item.id}: $error');
    }
  }

  /// Saves of one item run one after another, newest last.
  final Map<String, Future<void>> _saves = {};

  Future<OutboxItem> _update(OutboxItem item) async {
    if (!state.containsKey(item.id)) return item;
    state = {...state, item.id: item};
    final previous = _saves[item.id] ?? Future<void>.value();
    final save = previous.catchError((_) {}).then((_) {
      // Cancelled meanwhile: don't bring the record back.
      if (!state.containsKey(item.id)) return null;
      return _store.save(item);
    });
    _saves[item.id] = save;
    try {
      await save;
    } finally {
      if (identical(_saves[item.id], save)) _saves.remove(item.id);
    }
    return item;
  }

  bool _sameCommunity(OutboxItem item) =>
      item.communityKey == communityKeyFor(ref.read(relayConfigProvider));

  void _kick(String itemId) {
    if (_running.contains(itemId)) {
      final waker = _wakers[itemId];
      if (waker != null && !waker.isCompleted) waker.complete();
      return;
    }
    final item = state[itemId];
    if (item == null || item.failed) return;
    _running.add(itemId);
    unawaited(_holdBackground());
    unawaited(
      _deliver(itemId).whenComplete(() {
        _running.remove(itemId);
        _wakers.remove(itemId);
        unawaited(_holdBackground());
        // A retry or resume that landed while this loop was ending.
        final item = state[itemId];
        if (ref.mounted &&
            item != null &&
            !item.failed &&
            _sameCommunity(item)) {
          _kick(itemId);
        }
      }),
    );
  }

  Future<void> _holdBackground() =>
      ref.read(outboxBackgroundTaskProvider).hold(_running.isNotEmpty);

  /// Waits [delay] unless something (reconnect, resume, retry) wakes it.
  Future<void> _sleep(String itemId, Duration delay) {
    final waker = _wakers[itemId] = Completer<void>();
    return Future.any([waker.future, Future<void>.delayed(delay)]);
  }

  Future<void> _deliver(String itemId) async {
    while (ref.mounted) {
      var item = state[itemId];
      if (item == null || item.failed) return;
      final config = ref.read(relayConfigProvider);
      if (communityKeyFor(config) != item.communityKey) {
        // Another community or account is active. Keep it for when it's back.
        return;
      }
      try {
        item = await _uploadMissing(item);
        item = await _signOnce(item, config);
        await ref
            .read(relaySessionProvider.notifier)
            .publish(item.signed!, timeout: const Duration(seconds: 15));
        await _finish(item);
        return;
      } catch (error) {
        if (!ref.mounted) return;
        final current = state[itemId];
        if (current == null) return;
        final attempts = current.attempts + 1;
        final permanent = isPermanentOutboxError(error);
        final failed = permanent || attempts >= outboxAttemptsBeforeFailed;
        debugPrint('[Outbox] $itemId attempt $attempts failed: $error');
        try {
          await _update(
            current.copyWith(
              attempts: attempts,
              failed: failed,
              lastError: error is CommunityChangedError
                  ? 'community changed'
                  : '${permanent ? _permanentMark : ''}$error',
            ),
          );
        } catch (saveError) {
          // Disk trouble: the in-memory state is updated; keep retrying.
          debugPrint('[Outbox] $itemId save failed: $saveError');
        }
        if (failed) return;
        await _sleep(itemId, outboxBackoff(attempts));
      }
    }
  }

  /// Uploads every file not yet uploaded: photos up to
  /// [maxConcurrentMediaUploads] at once, videos and other files (read whole
  /// into memory, videos transcoded first) one at a time alongside. Each
  /// finished file is saved straight away, so a relaunch or retry only
  /// uploads what's left; one failure fails the attempt after the others
  /// settle.
  Future<OutboxItem> _uploadMissing(OutboxItem item) async {
    if (item.allUploaded) return item;
    final upload = ref.read(outboxUploaderProvider);
    final progress = UploadProgress.instance;

    Future<void> uploadOne(int i, OutboxAttachment attachment) async {
      final head = _headStarts.remove('${item.id}/$i');
      progress.begin(attachment.path);
      OutboxUpload result;
      try {
        try {
          result = await (head ?? upload(attachment));
        } catch (error) {
          if (head == null) rethrow;
          result = await upload(attachment);
        }
      } finally {
        progress.end(attachment.path);
      }
      LocalMediaAliases.register(result.url, attachment.path);
      final latest = state[item.id];
      // Deleted meanwhile: nothing left to save.
      if (latest == null) return;
      final attachments = [...latest.attachments];
      attachments[i] = attachment.uploaded(
        url: result.url,
        imeta: result.imeta,
        markdown: result.markdown,
      );
      await _update(latest.copyWith(attachments: attachments));
    }

    final missing = [
      for (final (i, attachment) in item.attachments.indexed)
        if (!attachment.isUploaded) (i, attachment),
    ];
    Future<void> lane(
      Iterable<(int, OutboxAttachment)> files,
      int width,
    ) async {
      final queue = files.toList();
      Future<void> worker() async {
        while (queue.isNotEmpty) {
          final (i, attachment) = queue.removeAt(0);
          await uploadOne(i, attachment);
        }
      }

      final workers = [for (var n = 0; n < width; n++) worker()];
      // Every worker settles before the first error is passed on.
      await Future.wait(workers);
    }

    bool isImage((int, OutboxAttachment) file) =>
        file.$2.kind == OutboxAttachmentKind.image;
    await Future.wait([
      lane(missing.where(isImage), maxConcurrentMediaUploads),
      lane(missing.where((file) => !isImage(file)), 1),
    ]);
    final current = state[item.id];
    if (current == null) throw StateError('Deleted before it was sent');
    return current;
  }

  /// Signs the final event the first time and stores it before publishing,
  /// so every later attempt resends the identical event (same id).
  Future<OutboxItem> _signOnce(OutboxItem item, RelayConfig config) async {
    if (item.signed != null) return item;
    final nsec = config.nsec;
    if (nsec == null || nsec.isEmpty) {
      throw StateError('Not signed in');
    }
    final secret = nostr.Nip19.decode(payload: nsec).data;
    final parts = item.finalContentAndTags();
    final signed = NostrEvent.fromJson(
      signNostrEvent(
        kind: item.kind,
        content: parts.content,
        tags: parts.tags,
        secretKey: secret,
        createdAt: item.createdAt,
      ).toMap(),
    );
    final next = await _update(item.copyWith(signed: signed));
    _swapToSigned(next);
    return next;
  }

  /// Replaces the stand-in bubble with the real event. The photos keep
  /// drawing from the same local files, so nothing visibly changes.
  void _swapToSigned(OutboxItem item) {
    final signed = item.signed!;
    if (!_shown.contains(item.placeholderId)) {
      _show(item, animate: false);
      return;
    }
    try {
      final messages = _messages(item);
      messages.removeLocalMessage(item.placeholderId);
      _shown.remove(item.placeholderId);
      _shown.add(signed.id);
      messages.addLocalMessage(signed);
    } catch (error) {
      debugPrint('[Outbox] swap failed for ${item.id}: $error');
    }
  }

  Future<void> _finish(OutboxItem item) async {
    await _saves[item.id]?.catchError((_) {});
    await _store.delete(item.id);
    if (!ref.mounted) return;
    state = {...state}..remove(item.id);
    try {
      _messages(item).completeLocalMessage(item.signed!.id);
    } catch (_) {}
  }
}

final outboxProvider =
    NotifierProvider<OutboxNotifier, Map<String, OutboxItem>>(
      OutboxNotifier.new,
    );

/// Delivery state of the bubble drawn as [eventId]; null once it is sent.
/// [signed] is false while it still shows a stand-in (files uploading):
/// replies, reactions and edits wait until the real event exists.
final outboxDeliveryProvider = Provider.autoDispose
    .family<({bool failed, bool signed})?, String>((ref, eventId) {
      final items = ref.watch(outboxProvider);
      for (final item in items.values) {
        if (item.displayedEventId == eventId || item.placeholderId == eventId) {
          return (failed: item.failed, signed: item.signed != null);
        }
      }
      return null;
    });
