/// Replying from a Catch-up card without leaving the stack: a reply box at
/// the bottom of the card and a round mic that records, transcribes and
/// sends straight away. The card stays up after a reply, ready for another;
/// only a swipe, Mark as read or Keep unread moves on.
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/dictation/voice_dictation.dart';
import '../../shared/theme/buzz_icons.dart';
import '../../shared/theme/theme.dart';
import '../../shared/widgets/feedback_snackbar.dart';
import '../channels/channel.dart';
import '../../shared/relay/relay.dart';
import '../channels/send_message_provider.dart';
import 'catch_up_solo.dart';

/// Sends [content] to [channelId], inside the thread [rootId] when given,
/// @mentioning [mentionPubkeys] when given (else whoever the text names).
typedef CatchUpReplySender =
    Future<void> Function({
      required String channelId,
      required Channel channel,
      String? rootId,
      required String content,
      List<String>? mentionPubkeys,
    });

/// Sends with the same path as the conversation and thread composers: in the
/// viewer's own Solo chat, outside a thread, that is the Solo composer's.
final catchUpReplySenderProvider = Provider<CatchUpReplySender>((ref) {
  final send = ref.watch(sendMessageProvider);
  final sendSolo = ref.watch(meSendMessageProvider);
  return ({
    required String channelId,
    required Channel channel,
    String? rootId,
    required String content,
    List<String>? mentionPubkeys,
  }) =>
      (rootId == null &&
                  channel.isPersonalChat(
                    ref.read(myPubkeyProvider),
                    ref.read(catchUpLegacySoloChatsProvider),
                  )
              ? sendSolo
              : send)
          .call(
            channelId: channelId,
            content: content,
            mentionPubkeys: mentionPubkeys,
            channel: channel,
            parentEventId: rootId,
            rootEventId: rootId,
          );
});

enum _Mode { idle, recording, transcribing, failed, sending }

/// The reply box at the bottom of a Catch-up card. Typing shows a send
/// button; empty, a round mic. The mic records until the send button (as
/// long as the person talks), then transcribes and sends with no edit step;
/// X throws the recording away. If Snack can't be reached the recording is
/// kept for Retry. A reply that lands calls [onSent].
class CatchUpReplyBar extends HookConsumerWidget {
  const CatchUpReplyBar({
    super.key,
    required this.channel,
    required this.rootId,
    required this.hintText,
    required this.onSent,
    this.recipients,
  });

  final Channel channel;

  /// Who a reply @mentions, looked up as it sends (a Solo chat's agent);
  /// null leaves it to whoever the text names.
  final Future<List<String>?> Function()? recipients;

  /// The thread the reply goes in; null posts in the conversation.
  final String? rootId;
  final String hintText;
  final VoidCallback onSent;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final controller = useTextEditingController();
    useListenable(controller);
    final mode = useState(_Mode.idle);
    final levels = useState<List<double>>(const []);
    final dictation = useRef<DictationSession?>(null);
    final progress = useState<({int done, int total})>((done: 0, total: 0));
    final levelSub = useRef<StreamSubscription<double>?>(null);
    final limit = useRef<Timer?>(null);
    final mounted = useRef(true);
    // Words on their way to text: they still land after the card leaves.
    final landing = useRef(false);
    final retryFocus = useFocusNode(debugLabel: 'catch-up-reply-retry');
    useEffect(() {
      if (mode.value == _Mode.failed) retryFocus.requestFocus();
      return null;
    }, [mode.value]);

    Future<void> release() async {
      limit.value?.cancel();
      limit.value = null;
      unawaited(levelSub.value?.cancel());
      levelSub.value = null;
      final current = dictation.value;
      dictation.value = null;
      await current?.dispose();
    }

    useEffect(
      () => () {
        mounted.value = false;
        if (!landing.value) unawaited(release());
      },
      const [],
    );

    // Read up front: a reply already on its way still lands, and still says
    // when it didn't, after its card has left the stack.
    final messenger = ScaffoldMessenger.maybeOf(context);
    final sendReply = ref.read(catchUpReplySenderProvider);
    final transcribe = ref.read(voiceTranscriberProvider);
    final makeDictation = ref.read(voiceDictationFactoryProvider);
    final keepAwake = ref.read(keepAwakeProvider);

    // The newest outcome replaces an older toast rather than queueing.
    void toast(String message) => messenger
      ?..hideCurrentSnackBar()
      ..showFeedbackSnackBar(
        SnackBar(content: Text(message)),
        kind: ToastKind.error,
      );

    void setMode(_Mode value) {
      if (mounted.value) mode.value = value;
    }

    Future<bool> deliver(String content) async {
      setMode(_Mode.sending);
      try {
        await sendReply(
          channelId: channel.id,
          channel: channel,
          rootId: rootId,
          content: content,
          mentionPubkeys: await recipients?.call(),
        );
      } catch (error) {
        setMode(_Mode.idle);
        toast(_notSent(error));
        return false;
      }
      setMode(_Mode.idle);
      if (mounted.value) onSent();
      return true;
    }

    Future<void> sendTyped() async {
      final text = controller.text.trim();
      if (text.isEmpty || mode.value != _Mode.idle) return;
      if (await deliver(text) && mounted.value) controller.clear();
    }

    Future<void> land(DictationSession current, Future<String> words) async {
      void onProgress() {
        if (mounted.value) progress.value = current.progress.value;
      }

      current.progress.addListener(onProgress);
      landing.value = true;
      String text;
      try {
        text = (await words).trim();
      } catch (error) {
        landing.value = false;
        if (!mounted.value) {
          // The card left meanwhile: nobody can tap Retry, so let go.
          await release();
          return;
        }
        if (!identical(dictation.value, current)) return; // discarded
        if (error is RollingTranscriptionCancelled) return;
        // Nothing is lost: Retry sends the pieces that failed again.
        setMode(_Mode.failed);
        toast(
          voiceDictationFailedMessage(
            error,
            signedOut: 'Sign in to Snack to talk a reply, or type it.',
          ),
        );
        return;
      } finally {
        current.progress.removeListener(onProgress);
      }
      landing.value = false;
      if (!identical(dictation.value, current)) return; // discarded
      final released = release();
      if (text.isEmpty) {
        setMode(_Mode.idle);
        toast("Didn't catch that");
      } else {
        await deliver(text);
      }
      await released;
    }

    Future<void> finishRecording() async {
      final current = dictation.value;
      if (current == null || mode.value != _Mode.recording) return;
      limit.value?.cancel();
      setMode(_Mode.transcribing);
      await land(current, current.stop());
    }

    Future<void> retryRecording() async {
      final current = dictation.value;
      if (current == null || mode.value != _Mode.failed) return;
      setMode(_Mode.transcribing);
      await land(current, current.retry());
    }

    Future<void> startRecording() async {
      if (mode.value != _Mode.idle) return;
      FocusScope.of(context).unfocus();
      final current = DictationSession(
        dictation: makeDictation(),
        transcribe: (wav) => transcribe(channel.id, wav),
        keepAwake: keepAwake,
      );
      dictation.value = current;
      progress.value = (done: 0, total: 0);
      levels.value = const [];
      setMode(_Mode.recording);
      try {
        await current.start();
      } catch (error) {
        // Discarded meanwhile: X already put things back.
        if (!identical(dictation.value, current)) return;
        await release();
        setMode(_Mode.idle);
        toast(
          error is VoiceDictationMicDenied
              ? 'Allow microphone access in Settings to talk a reply.'
              : "Couldn't start the microphone.",
        );
        return;
      }
      if (!identical(dictation.value, current)) return; // discarded meanwhile
      levelSub.value = current.levels.listen((level) {
        if (!mounted.value) return;
        final next = [...levels.value, level];
        levels.value = next.length > 40 ? next.sublist(next.length - 40) : next;
      });
      limit.value = Timer(
        voiceDictationMaxDuration,
        () => unawaited(finishRecording()),
      );
    }

    Future<void> discard() async {
      final current = dictation.value;
      if (current == null ||
          (mode.value != _Mode.recording && mode.value != _Mode.failed)) {
        return;
      }
      // From a failed take, the "kept" message goes with the recording.
      if (mode.value == _Mode.failed) messenger?.hideCurrentSnackBar();
      final released = release();
      if (mounted.value) levels.value = const [];
      setMode(_Mode.idle);
      await released;
    }

    // Leaving the app while recording throws the recording away, so a
    // pocketed phone never sends what it overheard.
    useOnAppLifecycleStateChange((_, state) {
      if (state != AppLifecycleState.resumed &&
          state != AppLifecycleState.inactive &&
          mode.value == _Mode.recording) {
        unawaited(discard());
      }
    });

    final busy =
        mode.value == _Mode.transcribing || mode.value == _Mode.sending;
    final hasText = controller.text.trim().isNotEmpty;
    final colors = context.colors;

    final Widget field;
    if (mode.value == _Mode.failed) {
      field = Row(
        children: [
          IconButton(
            key: const ValueKey('catch-up-reply-discard'),
            tooltip: 'Discard recording',
            icon: const Icon(BuzzIcons.x, size: 20),
            onPressed: () => unawaited(discard()),
          ),
          Expanded(
            child: Semantics(
              liveRegion: true,
              child: Text(
                'Recording kept',
                style: context.textTheme.bodyMedium?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ],
      );
    } else if (mode.value == _Mode.recording) {
      field = Row(
        children: [
          IconButton(
            key: const ValueKey('catch-up-reply-discard'),
            tooltip: 'Discard recording',
            icon: const Icon(BuzzIcons.x, size: 20),
            onPressed: () => unawaited(discard()),
          ),
          Expanded(
            child: Semantics(
              container: true,
              label: 'Recording',
              liveRegion: true,
              child: SizedBox(
                height: 32,
                child: CustomPaint(
                  painter: DictationLevelsPainter(levels.value, colors.primary),
                ),
              ),
            ),
          ),
        ],
      );
    } else if (busy) {
      field = Padding(
        padding: const EdgeInsets.symmetric(horizontal: Grid.twelve),
        child: Row(
          children: [
            const SizedBox.square(
              dimension: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: Grid.xxs),
            Semantics(
              liveRegion: true,
              child: Text(
                mode.value != _Mode.transcribing
                    ? 'Sending…'
                    : progress.value.total > 1
                    ? 'Transcribing… '
                          '${progress.value.done} of ${progress.value.total}'
                    : 'Transcribing…',
                style: context.textTheme.bodyMedium?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      );
    } else {
      field = TextField(
        key: const ValueKey('catch-up-reply-field'),
        controller: controller,
        minLines: 1,
        maxLines: 4,
        textCapitalization: TextCapitalization.sentences,
        textInputAction: TextInputAction.send,
        onSubmitted: (_) => unawaited(sendTyped()),
        decoration: InputDecoration(
          hintText: hintText,
          isDense: true,
          filled: false,
          border: InputBorder.none,
          enabledBorder: InputBorder.none,
          focusedBorder: InputBorder.none,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: Grid.twelve,
            vertical: Grid.xxs,
          ),
        ),
      );
    }

    final Widget action;
    if (mode.value == _Mode.failed) {
      action = IconButton.filled(
        key: const ValueKey('catch-up-reply-retry'),
        tooltip: 'Retry voice reply',
        focusNode: retryFocus,
        icon: const Icon(BuzzIcons.arrowUp, size: 20),
        onPressed: () => unawaited(retryRecording()),
      );
    } else if (mode.value == _Mode.recording) {
      action = IconButton.filled(
        key: const ValueKey('catch-up-reply-mic-send'),
        tooltip: 'Send voice reply',
        icon: const Icon(BuzzIcons.arrowUp, size: 20),
        onPressed: () => unawaited(finishRecording()),
      );
    } else if (hasText && !busy) {
      action = IconButton.filled(
        key: const ValueKey('catch-up-reply-send'),
        tooltip: 'Send reply',
        icon: const Icon(BuzzIcons.arrowUp, size: 20),
        onPressed: () => unawaited(sendTyped()),
      );
    } else {
      action = IconButton.filledTonal(
        key: const ValueKey('catch-up-reply-mic'),
        tooltip: 'Talk a reply',
        icon: const Icon(BuzzIcons.mic, size: 20),
        onPressed: busy ? null : () => unawaited(startRecording()),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Grid.xxs,
        Grid.xxs,
        Grid.xxs,
        Grid.xxs,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            child: Container(
              constraints: const BoxConstraints(minHeight: 44),
              alignment: Alignment.centerLeft,
              decoration: BoxDecoration(
                color: colors.surface,
                borderRadius: BorderRadius.circular(Radii.full),
                border: Border.all(color: colors.outlineVariant),
              ),
              child: field,
            ),
          ),
          const SizedBox(width: Grid.xxs),
          SizedBox.square(dimension: 44, child: action),
        ],
      ),
    );
  }
}

String _notSent(Object error) {
  final text = error is StateError ? error.message : '';
  return text.isNotEmpty ? 'Not sent. $text' : 'Not sent. Try again.';
}
