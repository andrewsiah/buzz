import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../../shared/theme/theme.dart';
import 'outbox_provider.dart';

/// "Not sent · Tap to retry" under a message the outbox gave up on.
///
/// Shown only after every automatic retry failed; while a message is still
/// on its way it looks sent. The message is never dropped: it stays here
/// until a retry gets it through.
class OutboxRetryFooter extends ConsumerWidget {
  final String eventId;

  const OutboxRetryFooter({super.key, required this.eventId});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final outbox = ref.read(outboxProvider.notifier);
    final item = outbox.itemForEvent(eventId);
    if (item == null) return const SizedBox.shrink();
    final color = context.colors.error;
    final style = context.textTheme.labelSmall?.copyWith(color: color);
    Widget action(String label, String semantics, VoidCallback onTap) =>
        Semantics(
          button: true,
          label: semantics,
          excludeSemantics: true,
          child: InkWell(
            key: ValueKey('outbox-$label-$eventId'),
            borderRadius: BorderRadius.circular(Radii.sm),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: Grid.xxs,
                vertical: Grid.quarter,
              ),
              child: Text(label, style: style),
            ),
          ),
        );
    return Wrap(
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        ExcludeSemantics(
          child: Icon(Icons.error_outline, size: 14, color: color),
        ),
        action(
          'Not sent · Tap to retry',
          'Message not sent. Retry',
          () => outbox.retry(item.id),
        ),
        action('Delete', 'Delete unsent message', () => outbox.cancel(item.id)),
      ],
    );
  }
}
