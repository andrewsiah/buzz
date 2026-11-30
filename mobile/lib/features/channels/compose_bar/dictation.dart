part of '../compose_bar.dart';

// The composer's mic, as on Snack web: an empty composer shows a mic where
// Send goes; with text or an attachment the mic sits just left of Send. Tapping it listens (X cancels, Stop types the words into the
// box, Send stops and sends them); Snack Cloud turns the speech into text.

enum _DictationStage { idle, starting, listening, transcribing, failed }

class _ComposerDictation {
  const _ComposerDictation({required this.start, required this.strip});

  /// Starts listening; null while the mic can't be used.
  final VoidCallback? start;

  /// Takes the composer's place while listening or transcribing.
  final Widget? strip;

  bool get active => strip != null;
}

_ComposerDictation _useComposerDictation({
  required WidgetRef ref,
  required String channelId,
  required String draftKey,
  required TextEditingController controller,
  required FocusNode focusNode,
  required ValueNotifier<String?> uploadError,
  required ValueNotifier<_AttachmentSurface> attachmentSurface,
  required VoidCallback expand,
  required Future<void> Function() send,
  required bool enabled,
}) {
  final stage = useState(_DictationStage.idle);
  final session = useRef<DictationSession?>(null);
  // The conversation the recording belongs to.
  final sessionDraft = useRef<String?>(null);
  // Whether the failed take was meant to be sent (Retry keeps the choice).
  final sendAfter = useRef(false);
  // Why the take failed, shown in the strip next to Retry.
  final failure = useState<String?>(null);
  final limit = useRef<Timer?>(null);
  final latest = useRef((send: send, expand: expand))
    ..value = (send: send, expand: expand);

  // Ends the current recording, if any. Never touches widget state, so it is
  // safe while the composer is being torn down.
  void release() {
    limit.value?.cancel();
    limit.value = null;
    final current = session.value;
    session.value = null;
    if (current != null) unawaited(current.dispose());
  }

  void reset() {
    release();
    stage.value = _DictationStage.idle;
    failure.value = null;
  }

  // A conversation switch or unmount throws an unfinished recording away.
  useEffect(() => release, [draftKey]);

  Future<void> land(DictationSession current, Future<String> words) async {
    String said;
    try {
      said = (await words).trim();
    } catch (error) {
      if (!identical(session.value, current)) return; // cancelled meanwhile
      if (error is RollingTranscriptionCancelled) return;
      // Nothing is lost: the strip offers Retry for the pieces that failed.
      stage.value = _DictationStage.failed;
      failure.value = voiceDictationFailedMessage(
        error,
        signedOut: 'Sign in to Snack to talk a message, or type it.',
      );
      return;
    }
    if (!identical(session.value, current)) return; // cancelled meanwhile
    reset();
    if (said.isEmpty) {
      uploadError.value = "Didn't catch that. Try again.";
      return;
    }
    final draft = controller.text;
    final joined = draft.isEmpty || RegExp(r'\s$').hasMatch(draft)
        ? '$draft$said'
        : '$draft $said';
    controller.value = TextEditingValue(
      text: joined,
      selection: TextSelection.collapsed(offset: joined.length),
    );
    if (sendAfter.value) {
      await latest.value.send();
    } else {
      latest.value.expand();
    }
  }

  Future<void> finish({required bool andSend}) async {
    final current = session.value;
    if (current == null || stage.value != _DictationStage.listening) return;
    limit.value?.cancel();
    sendAfter.value = andSend;
    stage.value = _DictationStage.transcribing;
    await land(current, current.stop());
  }

  Future<void> retry() async {
    final current = session.value;
    if (current == null || stage.value != _DictationStage.failed) return;
    failure.value = null;
    stage.value = _DictationStage.transcribing;
    await land(current, current.retry());
  }

  Future<void> start() async {
    if (session.value != null) return;
    if (ref.read(huddleSessionProvider).isInSession) {
      uploadError.value = 'Leave the Huddle before talking a message.';
      return;
    }
    uploadError.value = null;
    attachmentSurface.value = _AttachmentSurface.closed;
    _dismissComposerKeyboard(focusNode);
    final transcribe = ref.read(voiceTranscriberProvider);
    final current = DictationSession(
      dictation: ref.read(voiceDictationFactoryProvider)(),
      transcribe: (wav) => transcribe(channelId, wav),
      keepAwake: ref.read(keepAwakeProvider),
    );
    session.value = current;
    sessionDraft.value = draftKey;
    stage.value = _DictationStage.starting;
    try {
      await current.start();
    } catch (error) {
      if (!identical(session.value, current)) return;
      reset();
      uploadError.value = error is VoiceDictationMicDenied
          ? 'Allow microphone access in Settings to talk a message.'
          : "Couldn't start the microphone.";
      return;
    }
    if (!identical(session.value, current)) return; // cancelled meanwhile
    stage.value = _DictationStage.listening;
    limit.value = Timer(
      voiceDictationMaxDuration,
      () => unawaited(finish(andSend: false)),
    );
  }

  // Leaving the app while the mic is open throws the recording away, so a
  // pocketed phone never sends what it overheard. Words already on their way
  // to text still land, and a failed take waits for Retry.
  useOnAppLifecycleStateChange((_, state) {
    if (state != AppLifecycleState.resumed &&
        state != AppLifecycleState.inactive &&
        session.value != null &&
        (stage.value == _DictationStage.starting ||
            stage.value == _DictationStage.listening)) {
      reset();
    }
  });

  // After a conversation switch the recording is gone; show the composer.
  final current = session.value == null || sessionDraft.value != draftKey
      ? _DictationStage.idle
      : stage.value;
  return _ComposerDictation(
    start: enabled && current == _DictationStage.idle
        ? () => unawaited(start())
        : null,
    strip: current == _DictationStage.idle
        ? null
        : _DictationStrip(
            stage: current,
            session: session.value!,
            failure: failure.value,
            onCancel: reset,
            onStop: () => unawaited(finish(andSend: false)),
            onSend: () => unawaited(finish(andSend: true)),
            onRetry: () => unawaited(retry()),
          ),
  );
}

/// Owns the level bars, so only the strip redraws while listening.
class _DictationStrip extends HookWidget {
  const _DictationStrip({
    required this.stage,
    required this.session,
    required this.failure,
    required this.onCancel,
    required this.onStop,
    required this.onSend,
    required this.onRetry,
  });

  final _DictationStage stage;
  final DictationSession session;
  final String? failure;
  final VoidCallback onCancel;
  final VoidCallback onStop;
  final VoidCallback onSend;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final shown = useState<List<double>>(const []);
    useEffect(() {
      final subscription = session.levels.listen((level) {
        final next = [...shown.value, level];
        shown.value = next.length > 48 ? next.sublist(next.length - 48) : next;
      });
      return subscription.cancel;
    }, [session]);
    final progress = useValueListenable(session.progress);
    // A failed take: Retry is the next thing to do.
    final retryFocus = useFocusNode(debugLabel: 'composer-dictation-retry');
    useEffect(() {
      if (stage == _DictationStage.failed) retryFocus.requestFocus();
      return null;
    }, [stage]);
    final colors = context.colors;
    final listening = stage == _DictationStage.listening;
    return Row(
      key: const ValueKey('composer-dictation'),
      children: [
        IconButton(
          key: const ValueKey('composer-dictation-cancel'),
          tooltip: 'Cancel voice typing',
          icon: const Icon(BuzzIcons.x, size: 20),
          onPressed: onCancel,
        ),
        if (stage == _DictationStage.failed)
          Expanded(
            child: Semantics(
              container: true,
              liveRegion: true,
              child: Text(
                failure ?? "Couldn't turn that into text.",
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: context.textTheme.bodySmall?.copyWith(
                  color: colors.error,
                ),
              ),
            ),
          )
        else
          Expanded(
            child: Semantics(
              container: true,
              liveRegion: true,
              label: switch (stage) {
                _DictationStage.starting => 'Waiting for the microphone',
                _DictationStage.transcribing =>
                  progress.total > 1
                      ? 'Turning speech into text, '
                            '${math.min(progress.done + 1, progress.total)} '
                            'of ${progress.total}'
                      : 'Turning speech into text',
                _ => 'Listening',
              },
              child: SizedBox(
                height: 32,
                child: CustomPaint(
                  painter: DictationLevelsPainter(shown.value, colors.primary),
                ),
              ),
            ),
          ),
        const SizedBox(width: Grid.half),
        if (stage == _DictationStage.transcribing)
          SizedBox.square(
            dimension: 36,
            child: Padding(
              padding: const EdgeInsets.all(Grid.xxs),
              child: CircularProgressIndicator(
                strokeWidth: 2,
                value: progress.total > 1
                    ? progress.done / progress.total
                    : null,
              ),
            ),
          )
        else if (stage == _DictationStage.failed)
          TextButton(
            key: const ValueKey('composer-dictation-retry'),
            focusNode: retryFocus,
            onPressed: onRetry,
            child: const Text('Retry'),
          )
        else ...[
          IconButton(
            key: const ValueKey('composer-dictation-stop'),
            tooltip: 'Stop and turn into text',
            icon: const Icon(BuzzIcons.square, size: 18),
            onPressed: listening ? onStop : null,
          ),
          const SizedBox(width: Grid.half),
          SizedBox.square(
            dimension: 36,
            child: IconButton.filled(
              key: const ValueKey('composer-dictation-send'),
              tooltip: 'Stop and send',
              padding: EdgeInsets.zero,
              icon: const Icon(BuzzIcons.arrowUp, size: 18),
              onPressed: listening ? onSend : null,
            ),
          ),
        ],
      ],
    );
  }
}

/// Where Send goes while the composer is empty: talk instead of typing.
/// With [besideSend] it sits just left of Send as a plain icon, and what is
/// said is added to the text and attachments already there.
class _DictationMicButton extends StatelessWidget {
  const _DictationMicButton({required this.onTap, this.besideSend = false});

  final VoidCallback onTap;
  final bool besideSend;

  @override
  Widget build(BuildContext context) {
    const icon = Icon(BuzzIcons.mic, size: 18);
    void tap() => _runComposerAction(onTap);
    return SizedBox.square(
      dimension: 36,
      child: besideSend
          ? IconButton(
              key: const ValueKey('composer-mic'),
              tooltip: 'Voice typing',
              padding: EdgeInsets.zero,
              color: context.colors.onSurfaceVariant,
              icon: icon,
              onPressed: tap,
            )
          : IconButton.filledTonal(
              key: const ValueKey('composer-mic'),
              tooltip: 'Voice typing',
              padding: EdgeInsets.zero,
              icon: icon,
              onPressed: tap,
            ),
    );
  }
}
