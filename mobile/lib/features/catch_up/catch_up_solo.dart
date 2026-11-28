/// Replying from a Catch-up card in the viewer's own Solo chat: the reply
/// goes to the chat's agent, the same one its composer would send to.
library;

import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/me/me_assistants.dart';
import '../../shared/me/me_sync.dart';
import '../channels/channel_management_provider.dart';
import '../channels/channel_messages_provider.dart';
import '../channels/me/me_assistant_picker.dart';
import '../channels/me/me_chat_assistant.dart';
import '../channels/me/me_messages_provider.dart';

/// Solo chats from before the `buzz.solo` label, by id.
final catchUpLegacySoloChatsProvider = Provider<List<String>>(
  (ref) => ref.watch(meGroupsProvider).value?.channels ?? const [],
);

/// Looks up who a Solo reply @mentions; a provider so tests can
/// stand in for the agent directory.
typedef CatchUpSoloRecipients =
    Future<List<String>> Function(ProviderContainer ref, String channelId);

final catchUpSoloRecipientsProvider = Provider<CatchUpSoloRecipients>(
  (_) => catchUpSoloRecipients,
);

/// The agent the chat header remembers for [channelId], else the only one in
/// the chat, else the one the viewer last wrote to there. With none of
/// those the send fails and asks for a choice in the chat, like the composer.
Future<List<String>> catchUpSoloRecipients(
  ProviderContainer ref,
  String channelId,
) async {
  final sync = ref.read(meSyncProvider);
  final (agents, members) = await (
    ref.read(meAssistantsProvider.future),
    ref.read(channelMembersProvider(channelId).future),
  ).wait;
  final selected = resolveMeAssistant(
    selected: sync.prefs?.getString(meAssistantKey(sync, channelId)),
    available: {
      for (final agent in agents)
        if (members.any((member) => member.pubkey == agent.pubkey))
          agent.pubkey,
    },
    viewer: sync.pubkey,
    messages: [
      ...?ref.read(meMessagesProvider(channelId)).value,
      ...?ref.read(channelMessagesProvider(channelId)).value,
    ],
  );
  return meRecipientsIn(ref, channelId, selected, const []);
}
