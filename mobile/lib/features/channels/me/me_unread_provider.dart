import 'package:hooks_riverpod/hooks_riverpod.dart';
import '../../../shared/me/me_sync.dart';
import '../../../shared/read_state/read_state_provider.dart';
import '../channel_unread.dart';
import '../channels_provider.dart';

/// Solo chats with unread messages.
final meUnreadChannelIdsProvider =
    NotifierProvider<MeUnreadChannelIds, Set<String>>(MeUnreadChannelIds.new);

/// SNACK: unread comes from the synced read state alone. There is no local
/// first-sight baseline: one marked a Solo chat read on this device only
/// (seeds never publish), so a chat an agent opened with a message stayed
/// unread on the web and in its Catch-up but read here.
class MeUnreadChannelIds extends Notifier<Set<String>> {
  @override
  Set<String> build() {
    // Labelled chats are known from the channel list alone; legacy ids from
    // the filing record join once it loads.
    final legacyChannels =
        ref.watch(meGroupsProvider).value?.channels ?? const <String>[];
    final channels = ref.watch(channelsProvider).value ?? [];
    final reads = ref.watch(readStateProvider);
    if (reads.pubkey == null || !reads.isReady) return const {};
    return computeUnreadChannelIds(
      channels: channels.where(
        (c) => c.isMember && !c.isArchived && c.isSoloChat(legacyChannels),
      ),
      readState: reads,
      channelsNotifier: ref.read(channelsProvider.notifier),
    );
  }
}
