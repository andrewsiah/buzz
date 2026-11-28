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
    return Semantics(
      button: true,
      label: 'Message not sent. Retry',
      excludeSemantics: true,
      child: InkWell(
        key: ValueKey('outbox-retry-$eventId'),
        borderRadius: BorderRadius.circular(Radii.sm),
        onTap: () => outbox.retry(item.id),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Grid.xxs,
            vertical: Grid.quarter,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.error_outline, size: 14, color: color),
              const SizedBox(width: Grid.quarter),
              Text(
                'Not sent · Tap to retry',
                style: context.textTheme.labelSmall?.copyWith(color: color),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
