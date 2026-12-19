import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'chat_actions.dart' show chatActionsProvider;
import 'domain/message.dart';
import 'services/chat_history_store.dart';
import 'services/conversation_short_window_store.dart';

const int kConversationInitialVisibleCount = 20;
const int kConversationVisiblePageSize = 20;

final conversationVisibleCountProvider =
    StateProvider.autoDispose.family<int, String>(
  (ref, conversationId) => kConversationInitialVisibleCount,
);

// A visible-count change rebuilds the window, not the chat entry.
final _prepareConversationTimelineProvider =
    FutureProvider.autoDispose.family<void, String>((ref, conversationId) async {
  final actions = ref.read(chatActionsProvider);
  final timeline = ref.read(conversationTimelineCacheProvider);
  await actions.recoverInterruptedUserMessages(conversationId);
  await timeline.refreshBackgroundMessages(conversationId);
});

/// Official frontend timeline source.
///
/// Chat page UI only reads the frontend timeline cache and never treats the
/// raw database as a second UI-state source.
final conversationMessageWindowProvider =
    StreamProvider.autoDispose.family<ConversationMessageWindow, String>(
  (ref, conversationId) {
    // Watch dependencies synchronously: an `async*` body starts in a later
    // microtask, leaving the autoDispose visible-count provider unlistened
    // during rebuild, so it is disposed and resets to the initial count.
    final limit = ref.watch(conversationVisibleCountProvider(conversationId));
    final timeline = ref.watch(conversationTimelineCacheProvider);
    return Stream<void>.fromFuture(
      ref.watch(_prepareConversationTimelineProvider(conversationId).future),
    )
        .asyncExpand(
          (_) => timeline.watchWindow(
            conversationId: conversationId,
            limit: limit,
          ),
        )
        .map(
          (window) => ConversationMessageWindow(
            messages: window.messages,
            hasMore: window.hasMoreMessages,
          ),
        );
  },
);

final conversationMessagesProvider = Provider.autoDispose
    .family<AsyncValue<List<Message>>, String>((ref, conversationId) {
  return ref.watch(conversationMessageWindowProvider(conversationId)).whenData(
        (window) => window.messages,
      );
});

final conversationHasMoreProvider =
    Provider.autoDispose.family<bool, String>((ref, conversationId) {
  return ref.watch(conversationMessageWindowProvider(conversationId)).maybeWhen(
        data: (window) => window.hasMore,
        orElse: () => true,
      );
});

final conversationHiddenPieceIdsProvider =
    StreamProvider.autoDispose.family<Set<String>, String>(
  (ref, conversationId) => ref
      .watch(conversationTimelineCacheProvider)
      .watchHiddenPieceIds(conversationId),
);
