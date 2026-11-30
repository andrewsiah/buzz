part of '../catch_up_card.dart';

class _MessageList extends HookConsumerWidget {
  const _MessageList({
    required this.channelId,
    required this.viewer,
    required this.rows,
    required this.dividerId,
    required this.onOpen,
    required this.onOpenThread,
  });

  final String channelId;
  final String? viewer;
  final List<CatchUpMessage> rows;
  final String? dividerId;
  final ValueChanged<String> onOpen;
  final ValueChanged<String>? onOpenThread;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final labelFor = ref.watch(catchUpAuthorLabelProvider(channelId));
    final profiles = ref.watch(catchUpProfilesProvider);
    final divider = rows.indexWhere((row) => row.id == dividerId);
    final controller = useScrollController();
    final newest = rows.lastOrNull;
    final shownNewest = useRef(newest?.id);
    // A reply sent from the card stays on it (2026-11-30), so the viewer's
    // own new message scrolls into view. A list without a New line is
    // reversed: its newest row is already in view.
    useEffect(() {
      final arrived = newest != null && newest.id != shownNewest.value;
      shownNewest.value = newest?.id;
      final mine =
          viewer != null &&
          newest != null &&
          newest.pubkey.toLowerCase() == viewer!.toLowerCase();
      if (arrived && mine && divider >= 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) async {
          if (!controller.hasClients) return;
          await controller.animateTo(
            controller.position.maxScrollExtent,
            duration: const Duration(milliseconds: 250),
            curve: Curves.easeOut,
          );
          // Lazily built rows can grow the extent while it scrolls.
          if (controller.hasClients) {
            controller.jumpTo(controller.position.maxScrollExtent);
          }
        });
      }
      return null;
    }, [newest?.id]);
    // Start at the New line, else at the newest message.
    return ListView.builder(
      key: ValueKey('catch-up-rows-$channelId-$dividerId'),
      controller: controller,
      reverse: divider < 0,
      padding: const EdgeInsets.symmetric(vertical: Grid.xxs),
      itemCount: rows.length,
      itemBuilder: (context, index) {
        final row = rows[divider < 0 ? rows.length - 1 - index : index];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (row.id == dividerId) const _NewLine(),
            _MessageRow(
              message: row,
              author: labelFor(row.pubkey),
              labelFor: labelFor,
              profiles: profiles,
              ownMessage:
                  viewer != null &&
                  row.pubkey.toLowerCase() == viewer!.toLowerCase(),
              onOpen: () => onOpen(row.id),
              onOpenThread: onOpenThread == null || row.replyCount == 0
                  ? null
                  : () => onOpenThread!(row.id),
            ),
          ],
        );
      },
    );
  }
}

class _MessageRow extends StatelessWidget {
  const _MessageRow({
    required this.message,
    required this.author,
    required this.labelFor,
    required this.profiles,
    required this.ownMessage,
    required this.onOpen,
    required this.onOpenThread,
  });

  final CatchUpMessage message;
  final String author;
  final String Function(String pubkey) labelFor;
  final Map<String, UserProfile> profiles;

  /// The viewer's own message: its choice cards only list, as in chat.
  final bool ownMessage;
  final VoidCallback onOpen;
  final VoidCallback? onOpenThread;

  @override
  Widget build(BuildContext context) {
    final choiceSender = SnackChoiceScope.maybeOf(context);
    final SnackChoiceAnswer? answerChoice = choiceSender == null || ownMessage
        ? null
        : (option) =>
              choiceSender(option: option, authorPubkey: message.pubkey);
    final mentioned = {
      for (final pubkey in mentionedPubkeysFromTags(message.tags))
        pubkey.toLowerCase(),
    };
    final replies = message.replyCount == 1
        ? '1 reply'
        : '${message.replyCount} replies';
    return InkWell(
      onTap: onOpen,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Grid.xs,
          vertical: Grid.xxs,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ExcludeSemantics(
              child: SmallAvatar(
                pubkey: message.pubkey,
                userCache: profiles,
                size: 32,
              ),
            ),
            const SizedBox(width: Grid.twelve),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          author,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.textTheme.labelLarge?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      const SizedBox(width: Grid.xxs),
                      Text(
                        formatMessageTime(message.createdAt),
                        style: context.textTheme.bodySmall?.copyWith(
                          color: context.colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: Grid.quarter),
                  // The channel page's renderer: Markdown, mentions, cards,
                  // and attachments (imeta and media links) as previews.
                  MessageContent(
                    content: message.content,
                    tags: message.tags,
                    // Text binds by plain profile names, as on the channel
                    // page; the contextual label is presentation only.
                    mentionNames: {
                      for (final pubkey in mentioned)
                        pubkey: ?profiles[pubkey]?.displayName,
                    },
                    mentionLabels: {
                      for (final pubkey in mentioned) pubkey: labelFor(pubkey),
                    },
                    choiceKey: message.id,
                    onChoice: answerChoice,
                    baseStyle: messageBodyTextStyle.copyWith(
                      color: context.colors.onSurface,
                    ),
                  ),
                  if (onOpenThread != null)
                    TextButton(
                      style: TextButton.styleFrom(
                        padding: EdgeInsets.zero,
                        minimumSize: const Size(0, 36),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        alignment: Alignment.centerLeft,
                      ),
                      onPressed: onOpenThread,
                      child: Text(replies),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _NewLine extends StatelessWidget {
  const _NewLine();

  @override
  Widget build(BuildContext context) {
    final color = context.colors.error;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Grid.xs,
        vertical: Grid.half,
      ),
      child: Row(
        children: [
          Expanded(child: Divider(color: color, height: 1)),
          const SizedBox(width: Grid.xxs),
          Text(
            'New',
            style: context.textTheme.labelSmall?.copyWith(
              color: color,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

class _Status extends StatelessWidget {
  const _Status(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(Grid.xs),
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: context.textTheme.bodyMedium?.copyWith(
          color: context.colors.onSurfaceVariant,
        ),
      ),
    ),
  );
}

class _Verdict extends StatelessWidget {
  const _Verdict({required this.read, required this.strength});
  final bool read;
  final double strength;

  @override
  Widget build(BuildContext context) {
    final color = read ? context.colors.primary : context.colors.tertiary;
    return Opacity(
      opacity: strength,
      child: ColoredBox(
        color: context.colors.surface.withValues(alpha: 0.85),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              read ? BuzzIcons.check : BuzzIcons.mail,
              size: 32,
              color: color,
            ),
            const SizedBox(height: Grid.xxs),
            Text(
              read ? 'Mark as read' : 'Keep unread',
              style: context.textTheme.titleLarge?.copyWith(color: color),
            ),
          ],
        ),
      ),
    );
  }
}
