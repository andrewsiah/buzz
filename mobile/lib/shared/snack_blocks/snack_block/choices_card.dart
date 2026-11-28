part of '../snack_block.dart';

/// A question with its options, drawn like Snack web's choice buttons:
/// rounded pills in a row under the question. With [onChoice] each pill posts
/// its option as a message; without, the pills only show what was offered.
class _ChoicesCard extends HookConsumerWidget {
  const _ChoicesCard({
    required this.choices,
    this.ink,
    this.choiceKey,
    this.onChoice,
  });

  final SnackChoices choices;
  final Color? ink;
  final String? choiceKey;
  final SnackChoiceAnswer? onChoice;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final key = choiceKey;
    final picked = key == null
        ? null
        : ref.watch(snackChoicePicksProvider.select((picks) => picks[key]));
    final sending = useState(false);
    final answer = onChoice;

    Future<void> pick(String option) async {
      if (answer == null || sending.value || picked != null) return;
      final picks = ref.read(snackChoicePicksProvider.notifier);
      final messenger = ScaffoldMessenger.maybeOf(context);
      unawaited(HapticFeedback.selectionClick());
      sending.value = true;
      if (key != null) picks.pick(key, option);
      try {
        await answer(option);
      } catch (error) {
        if (key != null) picks.clear(key);
        messenger
          ?..hideCurrentSnackBar()
          ..showFeedbackSnackBar(
            const SnackBar(content: Text("Couldn't send that. Try again.")),
            kind: ToastKind.error,
          );
        debugPrint('Snack choice failed: $error');
      } finally {
        if (context.mounted) sending.value = false;
      }
    }

    final card = _CardFrame(
      ink: ink,
      child: Column(
        key: const ValueKey('snack-choices-card'),
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (choices.question.isNotEmpty) ...[
            Text(
              choices.question,
              style: context.textTheme.bodyLarge?.copyWith(
                color: ink,
                fontWeight: FontWeight.w600,
                height: 1.3,
              ),
            ),
            const SizedBox(height: Grid.twelve),
          ],
          Wrap(
            spacing: Grid.xxs,
            runSpacing: Grid.xxs,
            children: [
              for (final option in choices.options)
                if (answer == null)
                  _ChoiceLabel(option: option, ink: ink)
                else if (option == picked)
                  _PickedChoice(
                    option: option,
                    ink: ink,
                    sending: sending.value,
                  )
                else
                  _ChoiceButton(
                    option: option,
                    ink: ink,
                    onPressed: picked == null && !sending.value
                        ? () => unawaited(pick(option))
                        : null,
                  ),
            ],
          ),
        ],
      ),
    );
    // Answerable cards keep their taps: a dimmed or picked pill must not
    // fall through to a row behind it (Catch Up opens the conversation).
    return answer == null
        ? card
        : GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {},
            child: card,
          );
  }
}

/// The pill shape and size every choice shares, like web's small capsule.
ButtonStyle _pillStyle(BuildContext context) => ButtonStyle(
  minimumSize: const WidgetStatePropertyAll(Size(64, 44)),
  padding: const WidgetStatePropertyAll(
    EdgeInsets.symmetric(horizontal: Grid.xs, vertical: Grid.xxs),
  ),
  shape: const WidgetStatePropertyAll(StadiumBorder()),
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  visualDensity: VisualDensity.standard,
  elevation: const WidgetStatePropertyAll(0),
  textStyle: WidgetStatePropertyAll(
    context.textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600),
  ),
);

/// Web's "subtle" button: a soft filled pill, faded once another is picked.
class _ChoiceButton extends StatelessWidget {
  const _ChoiceButton({required this.option, this.ink, this.onPressed});

  final String option;
  final Color? ink;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final text = ink ?? context.colors.onSurface;
    final fill = text.withValues(alpha: ink == null ? 0.08 : 0.16);
    return OutlinedButton(
      onPressed: onPressed,
      style: _pillStyle(context).copyWith(
        side: const WidgetStatePropertyAll(BorderSide.none),
        backgroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled)
              ? fill.withValues(alpha: fill.a * 0.5)
              : states.contains(WidgetState.pressed)
              ? text.withValues(alpha: fill.a + 0.08)
              : fill,
        ),
        foregroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled)
              ? text.withValues(alpha: 0.4)
              : text,
        ),
        overlayColor: const WidgetStatePropertyAll(Colors.transparent),
      ),
      child: Text(option),
    );
  }
}

/// Web's "primary" button: the picked answer, solid, with a check (or a
/// small spinner while it is on its way).
class _PickedChoice extends StatelessWidget {
  const _PickedChoice({required this.option, this.ink, required this.sending});

  final String option;
  final Color? ink;
  final bool sending;

  @override
  Widget build(BuildContext context) {
    final fill = ink ?? context.colors.onSurface;
    final text = ink == null ? context.colors.surface : context.colors.primary;
    return FilledButton(
      onPressed: null,
      style: _pillStyle(context).copyWith(
        backgroundColor: WidgetStatePropertyAll(fill),
        foregroundColor: WidgetStatePropertyAll(text),
        padding: const WidgetStatePropertyAll(
          EdgeInsets.fromLTRB(Grid.twelve, Grid.xxs, Grid.xs, Grid.xxs),
        ),
      ),
      child: Semantics(
        selected: true,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox.square(
              dimension: 16,
              child: sending
                  ? CircularProgressIndicator(
                      strokeWidth: 2,
                      color: text,
                      semanticsLabel: 'Sending',
                    )
                  : Icon(BuzzIcons.check, size: 16, color: text),
            ),
            const SizedBox(width: Grid.half + Grid.quarter),
            Flexible(child: Text(option)),
          ],
        ),
      ),
    );
  }
}

/// An option where the viewer can't answer: the same pill, quiet and inert.
class _ChoiceLabel extends StatelessWidget {
  const _ChoiceLabel({required this.option, this.ink});

  final String option;
  final Color? ink;

  @override
  Widget build(BuildContext context) {
    final text = ink ?? context.colors.onSurfaceVariant;
    return Container(
      constraints: const BoxConstraints(minHeight: 36),
      padding: const EdgeInsets.symmetric(
        horizontal: Grid.twelve + Grid.half,
        vertical: Grid.half + Grid.quarter,
      ),
      decoration: ShapeDecoration(
        shape: StadiumBorder(
          side: BorderSide(color: text.withValues(alpha: 0.3)),
        ),
      ),
      child: Text(
        option,
        style: context.textTheme.labelLarge?.copyWith(
          color: text,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}
