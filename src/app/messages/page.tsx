'use client';

import React, {
  useState,
  useEffect,
  Suspense,
  useCallback,
  useRef,
} from 'react';
import { useSearchParams, useRouter } from 'next/navigation';
import ChatWindow from '@/components/organisms/ChatWindow';
import UnifiedSidebar from '@/components/organisms/UnifiedSidebar';
import ErrorBoundary from '@/components/ErrorBoundary';
import { ReAuthModal } from '@/components/auth/ReAuthModal';
import { MessagingGate } from '@/components/auth/MessagingGate';
import { messageService } from '@/services/messaging/message-service';
import { keyManagementService } from '@/services/messaging/key-service';
import { checkMessagingKeys } from '@/lib/messaging/key-check';
import { connectionService } from '@/services/messaging/connection-service';
import { realtimeService } from '@/lib/messaging/realtime';
import { coalesce } from '@/lib/messaging/coalesce';
import { useTypingIndicator } from '@/hooks/useTypingIndicator';
import { createLogger } from '@/lib/logger/logger';
import type { DecryptedMessage, SidebarTab } from '@/types/messaging';

const logger = createLogger('app:messages');

/**
 * Messages Content Component - wrapped in Suspense boundary
 */
function MessagesContent() {
  const searchParams = useSearchParams();
  const router = useRouter();
  const conversationId = searchParams?.get('conversation');
  const tabParam = searchParams?.get('tab') as SidebarTab | null;

  // Tab state - default to 'chats'
  const [activeTab, setActiveTab] = useState<SidebarTab>(tabParam || 'chats');

  // Scroll position refs for tab state preservation
  const scrollPositions = useRef<Record<SidebarTab, number>>({
    chats: 0,
    connections: 0,
  });

  // Mobile drawer state
  const [isMobileDrawerOpen, setIsMobileDrawerOpen] = useState(!conversationId);

  const [messages, setMessages] = useState<DecryptedMessage[]>([]);
  // Only an older-page load sets this. Background refreshes must not, or a
  // scroll to the top that lands during one is silently dropped.
  const [loadingOlder, setLoadingOlder] = useState(false);
  const [sending, setSending] = useState(false);
  // Set when a send fails, so MessageInput can put the text back. The token
  // makes the same content restorable more than once.
  const [restoreDraft, setRestoreDraft] = useState<{
    content: string;
    token: number;
  } | null>(null);
  const [hasMore, setHasMore] = useState(false);
  const [cursor, setCursor] = useState<number | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [participantName, setParticipantName] = useState('Unknown User');
  const [needsReAuth, setNeedsReAuth] = useState(false);
  const [checkingKeys, setCheckingKeys] = useState(true);
  // True when the key check could not reach the network (offline).
  const [keysUnreachable, setKeysUnreachable] = useState(false);

  // Badge counts (will be populated from child components)
  const [unreadCount, setUnreadCount] = useState(0);
  const [pendingConnectionCount, setPendingConnectionCount] = useState(0);

  // Sync tab state with URL
  useEffect(() => {
    if (tabParam && tabParam !== activeTab) {
      setActiveTab(tabParam);
    } else if (!tabParam && activeTab !== 'chats') {
      // Reset to chats tab when no tab param in URL
      setActiveTab('chats');
    }
  }, [tabParam, activeTab]);

  // Handle tab change - update URL
  const handleTabChange = useCallback(
    (tab: SidebarTab) => {
      // Save current scroll position
      const sidebarContent = document.querySelector('[role="tabpanel"]');
      if (sidebarContent) {
        scrollPositions.current[activeTab] = sidebarContent.scrollTop;
      }

      setActiveTab(tab);

      // Update URL without navigation
      const params = new URLSearchParams(searchParams?.toString() || '');
      params.set('tab', tab);
      router.replace(`/messages?${params.toString()}`, { scroll: false });

      // Restore scroll position for new tab
      setTimeout(() => {
        const newSidebarContent = document.querySelector('[role="tabpanel"]');
        if (newSidebarContent) {
          newSidebarContent.scrollTop = scrollPositions.current[tab];
        }
      }, 0);
    },
    [activeTab, router, searchParams]
  );

  // Handle conversation selection
  const handleConversationSelect = useCallback(
    (convId: string) => {
      const params = new URLSearchParams(searchParams?.toString() || '');
      params.set('conversation', convId);
      params.set('tab', 'chats');
      router.push(`/messages?${params.toString()}`);

      // Close drawer on mobile
      setIsMobileDrawerOpen(false);
    },
    [router, searchParams]
  );

  // Handle starting a conversation (from ConnectionManager "Message" button)
  const handleStartConversation = useCallback(
    async (userId: string): Promise<string> => {
      const convId = await connectionService.getOrCreateConversation(userId);
      return convId;
    },
    []
  );

  // State for post-setup toast
  const [showSetupToast, setShowSetupToast] = useState(false);
  const toastTimeoutRef = useRef<NodeJS.Timeout | null>(null);

  // Check if encryption keys are available on mount
  useEffect(() => {
    const showSetupToastIfPending = () => {
      if (typeof sessionStorage === 'undefined') return;
      const setupComplete = sessionStorage.getItem('messaging_setup_complete');
      if (setupComplete === 'true') {
        setShowSetupToast(true);
        sessionStorage.removeItem('messaging_setup_complete');
        // Auto-dismiss after 10 seconds - store in ref for cleanup (FR-003)
        toastTimeoutRef.current = setTimeout(
          () => setShowSetupToast(false),
          10000
        );
      }
    };

    const checkKeys = async () => {
      const supabase = (await import('@/lib/supabase/client')).createClient();
      // Restores from the localStorage cache BEFORE touching the database (a DB
      // failure must not cause a false redirect to /messages/setup, which
      // triggers Argon2id and crashes Firefox on CI), finding the user id from
      // the locally stored session so this also works offline. See key-check.ts.
      const result = await checkMessagingKeys(supabase, keyManagementService);

      if (result === 'no-keys') {
        // No keys at all - redirect to setup page (full page for password manager)
        // The spinner stays up while the navigation unmounts this page; a throw
        // from push() lands in the .catch() below, which clears it.
        router.push('/messages/setup');
        return;
      }

      // 'unreachable' (offline): we cannot tell whether keys exist, so never
      // go to setup. Show an offline notice instead of a route that can't load.
      setKeysUnreachable(result === 'unreachable');
      // 'needs-reauth': keys exist in DB but not in cache, unlock via password
      setNeedsReAuth(result === 'needs-reauth');
      setCheckingKeys(false);

      showSetupToastIfPending();
    };
    checkKeys().catch((err) => {
      // Never leave the route on its spinner, whatever threw.
      logger.error('Key check failed', { error: err });
      setCheckingKeys(false);
    });

    // Cleanup toast timeout on unmount (FR-003)
    return () => {
      if (toastTimeoutRef.current) {
        clearTimeout(toastTimeoutRef.current);
      }
    };
  }, [router]);

  useEffect(() => {
    if (conversationId && !needsReAuth && !checkingKeys && !keysUnreachable) {
      olderLoadedRef.current = false;
      // The previous conversation's paging state must not be used for this one
      setHasMore(false);
      setCursor(null);
      // Chain loadConversationInfo then loadMessages to ensure participant info is available before messages render (FR-019)
      loadConversationInfo().then(() => loadMessages());
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps -- loadConversationInfo and loadMessages are intentionally excluded to prevent re-fetching when other state changes; they should only run when conversationId/auth state changes (FR-005)
  }, [conversationId, needsReAuth, checkingKeys, keysUnreachable]);

  // Subscribe to new messages via Realtime (T098) + polling fallback.
  // Supabase Realtime on the free tier can silently drop messages under
  // connection contention. The polling fallback refetches every 10s when
  // Realtime hasn't delivered recently, guaranteeing eventual delivery.
  const lastRealtimeEventRef = useRef(0);
  // Realtime, update, reconnect and poll refreshes all go through one
  // coalescing runner: a burst becomes one request in flight plus one queued,
  // instead of hundreds that exhaust the browser's connections and starve
  // "load older messages" (issue 151).
  const loadMessagesRef = useRef<(loadMore?: boolean) => Promise<void>>(
    async () => {}
  );
  const refreshMessages = useRef(
    coalesce(() => loadMessagesRef.current(false))
  ).current;
  // Set once an older page has been prepended: later refreshes must keep it
  // and must not rewind the paging cursor.
  const olderLoadedRef = useRef(false);
  useEffect(() => {
    if (!conversationId || needsReAuth || checkingKeys) return;

    const unsubscribe = realtimeService.subscribeToMessages(
      conversationId,
      () => {
        lastRealtimeEventRef.current = Date.now();
        void refreshMessages();
      },
      () => {
        // Reconnection catch-up
        void refreshMessages();
      },
      () => {
        // Signal subscription readiness (used by E2E tests)
        if (typeof document !== 'undefined') {
          document.body.setAttribute(
            'data-messages-subscribed',
            conversationId
          );
        }
      }
    );

    // Polling fallback: refetch every 10s when Realtime is quiet
    const pollTimer = setInterval(() => {
      if (typeof document !== 'undefined' && document.hidden) return;
      if (Date.now() - lastRealtimeEventRef.current < 10_000) return;
      refreshMessages().then(() => {
        if (typeof document !== 'undefined') {
          document.body.setAttribute(
            'data-messages-last-poll',
            new Date().toISOString()
          );
        }
      });
    }, 10_000);

    return () => {
      unsubscribe();
      clearInterval(pollTimer);
      if (typeof document !== 'undefined') {
        document.body.removeAttribute('data-messages-subscribed');
        document.body.removeAttribute('data-messages-last-poll');
      }
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [conversationId, needsReAuth, checkingKeys]);

  // Subscribe to message updates (delivery/read status changes) (T102)
  useEffect(() => {
    if (!conversationId || needsReAuth || checkingKeys) return;

    const unsubscribe = realtimeService.subscribeToMessageUpdates(
      conversationId,
      () => {
        // Reload messages when a status changes (delivered_at, read_at, edits)
        void refreshMessages();
      }
    );

    return () => unsubscribe();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [conversationId, needsReAuth, checkingKeys]);

  // Typing indicator (T099)
  const typingIndicator = useTypingIndicator(conversationId || '');

  // Update drawer state when conversation changes
  useEffect(() => {
    if (conversationId) {
      setIsMobileDrawerOpen(false);
    }
  }, [conversationId]);

  const loadConversationInfo = async () => {
    if (!conversationId) return;

    try {
      const { createClient } = await import('@/lib/supabase/client');
      const { createMessagingClient } = await import(
        '@/lib/supabase/messaging-client'
      );
      const supabase = createClient();
      const msgClient = createMessagingClient(supabase);

      const {
        data: { user },
      } = await supabase.auth.getUser();

      if (!user) return;

      const result = await msgClient
        .from('conversations')
        .select('participant_1_id, participant_2_id')
        .eq('id', conversationId)
        .single();

      const conversation = result.data as {
        participant_1_id: string;
        participant_2_id: string;
      } | null;

      if (!conversation) {
        logger.warn('Conversation not found', { conversationId });
        return;
      }

      const otherParticipantId =
        conversation.participant_1_id === user.id
          ? conversation.participant_2_id
          : conversation.participant_1_id;

      const { data: profile, error: profileError } = await supabase
        .from('user_profiles')
        .select('username, display_name')
        .eq('id', otherParticipantId)
        .maybeSingle();

      if (profileError) {
        logger.warn('Profile query error', { error: profileError.message });
        setParticipantName('Unknown User');
        return;
      }

      if (profile) {
        // Prefer display_name, fallback to username, then "Unknown User"
        setParticipantName(
          profile.display_name || profile.username || 'Unknown User'
        );
      } else {
        // Profile not found - could be deleted user or orphaned conversation
        logger.warn('Profile not found', { otherParticipantId });
        setParticipantName('Unknown User');
      }
    } catch (err) {
      // Log the error for debugging (FR-004)
      logger.warn('Error loading participant info', { error: err });
      setParticipantName('Unknown User');
    }
  };

  const loadMessages = async (loadMore = false) => {
    if (!conversationId) return;

    try {
      if (loadMore) {
        setLoadingOlder(true);
        // Before the request, so a refresh that finishes meanwhile does not
        // rewind the paging cursor
        olderLoadedRef.current = true;
      }
      setError(null);

      const result = await messageService.getMessageHistory(
        conversationId,
        loadMore ? cursor : null,
        50
      );

      if (loadMore) {
        setMessages((prev) => [...result.messages, ...prev]);
      } else {
        setMessages((prev) => {
          // A refresh returns only the newest page. Once older pages have
          // been loaded, keep them so a background refresh does not throw
          // the user's history away.
          const firstSeq = result.messages[0]?.sequence_number;
          const older =
            olderLoadedRef.current && firstSeq !== undefined
              ? prev.filter(
                  (m) =>
                    !m.id.startsWith('optimistic-') &&
                    m.sequence_number < firstSeq
                )
              : [];
          // Preserve optimistic messages not yet confirmed by server
          const optimistic = prev.filter((m) => m.id.startsWith('optimistic-'));
          if (optimistic.length === 0) return [...older, ...result.messages];
          // Remove optimistic messages whose content already appears in server results
          const serverOwnContent = new Set(
            result.messages.filter((m) => m.isOwn).map((m) => m.content)
          );
          const pending = optimistic.filter(
            (m) => !serverOwnContent.has(m.content)
          );
          return [...older, ...result.messages, ...pending];
        });

        if (result.messages.length > 0) {
          const firstOtherMessage = result.messages.find((m) => !m.isOwn);
          if (firstOtherMessage) {
            setParticipantName(firstOtherMessage.senderName);
          }
        }
      }

      // Mark messages from other users as delivered (T111)
      // Read marking is handled separately by useReadReceipts IntersectionObserver
      const undeliveredMessages = result.messages.filter(
        (m) => !m.isOwn && !m.delivered_at
      );
      if (undeliveredMessages.length > 0) {
        const messageIds = undeliveredMessages.map((m) => m.id);
        messageService.markAsDelivered(messageIds).catch(() => {});
      }

      if (loadMore || !olderLoadedRef.current) {
        setHasMore(result.has_more);
        setCursor(result.cursor);
      }
    } catch (err: unknown) {
      const message =
        err instanceof Error ? err.message : 'Failed to load messages';
      setError(message);
    } finally {
      if (loadMore) setLoadingOlder(false);
    }
  };

  const handleSendMessage = async (content: string) => {
    if (!conversationId) return;

    // Optimistic render: show message with "sent" status immediately (T111)
    const tempId = `optimistic-${Date.now()}`;
    const optimisticMsg: DecryptedMessage = {
      id: tempId,
      conversation_id: conversationId,
      sender_id: '', // Will be replaced by loadMessages
      content,
      sequence_number: 0,
      deleted: false,
      edited: false,
      edited_at: null,
      delivered_at: null,
      read_at: null,
      created_at: new Date().toISOString(),
      isOwn: true,
      senderName: participantName,
    };
    setMessages((prev) => [...prev, optimisticMsg]);

    try {
      setSending(true);
      setError(null);

      const result = await messageService.sendMessage({
        conversation_id: conversationId,
        content,
      });

      // Only reload from server when message was sent online.
      // When queued offline, keep the optimistic message in the UI.
      if (!result.queued) {
        // Replace the optimistic message with the server-confirmed message
        // immediately. This avoids waiting for loadMessages() which reads
        // from the read replica (can lag 30s+ under CI load) or Realtime
        // which may not fire on CI. The INSERT response already has the
        // server UUID, sequence_number, and timestamps.
        setMessages((prev) =>
          prev.map((m) =>
            m.id === tempId
              ? {
                  ...m,
                  id: result.message.id,
                  sequence_number: result.message.sequence_number,
                  created_at: result.message.created_at,
                  sender_id: result.message.sender_id,
                }
              : m
          )
        );
        // Do NOT call loadMessages() here — the read replica may not have
        // the new message yet, and the background reload would race with
        // the setMessages above, dropping the swapped message (the
        // "preserve optimistic" filter only keeps IDs starting with
        // "optimistic-", not server UUIDs). Let Realtime or the next
        // poll cycle handle full sync.
      }
    } catch (err: unknown) {
      // Remove optimistic message on error
      setMessages((prev) => prev.filter((m) => m.id !== tempId));

      // ...but give the text back. Deleting the bubble without restoring the
      // draft is how a failed send used to destroy what the user wrote: the
      // composer had already cleared optimistically, so the words existed
      // nowhere. sendMessage queues the message itself when it gets far enough
      // to encrypt it; the paths that throw before that (conversation lookup,
      // recipient key fetch) cannot queue without writing plaintext to
      // IndexedDB, so returning the text to the box is the fix for those.
      setRestoreDraft({ content, token: Date.now() });

      const message =
        err instanceof Error
          ? err.message
          : 'Failed to send message. Please try again.';
      setError(message);
    } finally {
      setSending(false);
    }
  };

  const handleEditMessage = async (messageId: string, newContent: string) => {
    try {
      await messageService.editMessage({
        message_id: messageId,
        new_content: newContent,
      });
      setMessages((prev) =>
        prev.map((msg) =>
          msg.id === messageId
            ? {
                ...msg,
                content: newContent,
                edited: true,
                edited_at: new Date().toISOString(),
              }
            : msg
        )
      );
    } catch (err: unknown) {
      const message =
        err instanceof Error ? err.message : 'Failed to edit message.';
      setError(message);
      throw err;
    }
  };

  const handleDeleteMessage = async (messageId: string) => {
    try {
      await messageService.deleteMessage(messageId);
      setMessages((prev) =>
        prev.map((msg) =>
          msg.id === messageId ? { ...msg, deleted: true } : msg
        )
      );
    } catch (err: unknown) {
      const message =
        err instanceof Error ? err.message : 'Failed to delete message.';
      setError(message);
      throw err;
    }
  };

  loadMessagesRef.current = loadMessages;

  const handleLoadMore = () => {
    if (!loadingOlder && hasMore) {
      loadMessages(true);
    }
  };

  const handleReAuthSuccess = useCallback(() => {
    setNeedsReAuth(false);
  }, []);

  // Toggle drawer on mobile
  const toggleDrawer = useCallback(() => {
    setIsMobileDrawerOpen((prev) => !prev);
  }, []);

  if (checkingKeys) {
    return (
      <div className="fixed inset-x-0 top-16 bottom-28 flex items-center justify-center">
        <span className="loading loading-spinner loading-lg"></span>
      </div>
    );
  }

  return (
    <>
      <ReAuthModal isOpen={needsReAuth} onSuccess={handleReAuthSuccess} />

      {/* Post-setup toast reminder to save password */}
      {showSetupToast && (
        <div className="toast toast-top toast-center z-50">
          <div className="alert alert-success">
            <svg
              xmlns="http://www.w3.org/2000/svg"
              className="h-6 w-6 shrink-0 stroke-current"
              fill="none"
              viewBox="0 0 24 24"
            >
              <path
                strokeLinecap="round"
                strokeLinejoin="round"
                strokeWidth="2"
                d="M9 12l2 2 4-4m6 2a9 9 0 11-18 0 9 9 0 0118 0z"
              />
            </svg>
            <div>
              <span className="font-semibold">Encryption set up!</span>
              <p className="text-sm">
                Make sure you saved your messaging password - you&apos;ll need
                it on new devices.
              </p>
            </div>
            <button
              onClick={() => setShowSetupToast(false)}
              className="btn btn-ghost btn-sm min-h-11 min-w-11"
              aria-label="Dismiss"
            >
              Dismiss
            </button>
          </div>
        </div>
      )}

      <div className="bg-base-100 fixed inset-x-0 top-16 bottom-28 overflow-hidden">
        {/* Mobile Drawer Pattern - fixed positioning with footer clearance */}
        <div className="drawer md:drawer-open h-full">
          <input
            id="sidebar-drawer"
            type="checkbox"
            className="drawer-toggle"
            checked={isMobileDrawerOpen}
            onChange={toggleDrawer}
          />

          {/* Main Content (Chat Window) - CSS Grid for reliable height */}
          <div className="drawer-content flex h-full flex-col overflow-hidden md:ml-80 lg:ml-96">
            {/* Mobile header with menu button - shrink-0 keeps fixed height */}
            <div className="navbar bg-base-100 border-base-300 shrink-0 border-b md:hidden">
              <div className="flex-none">
                <label
                  htmlFor="sidebar-drawer"
                  className="btn btn-square btn-ghost min-h-11 min-w-11"
                  aria-label="Open sidebar"
                >
                  <svg
                    xmlns="http://www.w3.org/2000/svg"
                    fill="none"
                    viewBox="0 0 24 24"
                    className="inline-block h-5 w-5 stroke-current"
                  >
                    <path
                      strokeLinecap="round"
                      strokeLinejoin="round"
                      strokeWidth="2"
                      d="M4 6h16M4 12h16M4 18h16"
                    ></path>
                  </svg>
                </label>
              </div>
              <div className="flex-1">
                <span className="text-lg font-semibold">
                  {conversationId ? participantName : 'Messages'}
                </span>
              </div>
            </div>

            {/* Chat content - flex column for error banner + ChatWindow */}
            <div className="flex min-h-0 flex-1 flex-col overflow-hidden">
              {keysUnreachable && (
                <div
                  className="alert alert-warning m-4 shrink-0"
                  role="status"
                  data-testid="messages-offline-notice"
                >
                  <span>
                    You&apos;re offline, so your messages can&apos;t be unlocked
                    right now. They&apos;ll load when you&apos;re back online.
                  </span>
                </div>
              )}
              {conversationId ? (
                <>
                  {error && (
                    <div className="alert alert-info m-4 shrink-0" role="alert">
                      <svg
                        xmlns="http://www.w3.org/2000/svg"
                        fill="none"
                        viewBox="0 0 24 24"
                        className="h-6 w-6 shrink-0 stroke-current"
                      >
                        <path
                          strokeLinecap="round"
                          strokeLinejoin="round"
                          strokeWidth="2"
                          d="M13 16h-1v-4h-1m1-4h.01M21 12a9 9 0 11-18 0 9 9 0 0118 0z"
                        ></path>
                      </svg>
                      <span>{error}</span>
                      <button
                        onClick={() => setError(null)}
                        className="btn btn-ghost btn-sm min-h-11"
                      >
                        Dismiss
                      </button>
                    </div>
                  )}
                  <ErrorBoundary level="component">
                    <ChatWindow
                      conversationId={conversationId}
                      messages={messages}
                      onSendMessage={handleSendMessage}
                      restoreDraft={restoreDraft}
                      onEditMessage={handleEditMessage}
                      onDeleteMessage={handleDeleteMessage}
                      onLoadMore={handleLoadMore}
                      hasMore={hasMore}
                      loading={loadingOlder}
                      sending={sending}
                      participantName={participantName}
                      isTyping={typingIndicator.isTyping}
                      typingUserName={participantName}
                      onTypingChange={typingIndicator.setTyping}
                      className="min-h-0 flex-1"
                    />
                  </ErrorBoundary>
                </>
              ) : (
                <div className="bg-base-200 flex h-full items-center justify-center">
                  <div className="text-center">
                    <svg
                      xmlns="http://www.w3.org/2000/svg"
                      fill="none"
                      viewBox="0 0 24 24"
                      strokeWidth={1.5}
                      stroke="currentColor"
                      className="text-base-content/30 mx-auto mb-4 h-24 w-24"
                    >
                      <path
                        strokeLinecap="round"
                        strokeLinejoin="round"
                        d="M8.625 12a.375.375 0 11-.75 0 .375.375 0 01.75 0zm0 0H8.25m4.125 0a.375.375 0 11-.75 0 .375.375 0 01.75 0zm0 0H12m4.125 0a.375.375 0 11-.75 0 .375.375 0 01.75 0zm0 0h-.375M21 12c0 4.556-4.03 8.25-9 8.25a9.764 9.764 0 01-2.555-.337A5.972 5.972 0 015.41 20.97a5.969 5.969 0 01-.474-.065 4.48 4.48 0 00.978-2.025c.09-.457-.133-.901-.467-1.226C3.93 16.178 3 14.189 3 12c0-4.556 4.03-8.25 9-8.25s9 3.694 9 8.25z"
                      />
                    </svg>
                    <h2 className="mb-2 text-xl font-semibold">
                      Select a conversation
                    </h2>
                    <p className="text-base-content/85">
                      Choose a conversation from the sidebar to start messaging
                    </p>
                    <button
                      className="btn btn-primary mt-4 min-h-11 md:hidden"
                      onClick={toggleDrawer}
                    >
                      Open Sidebar
                    </button>
                  </div>
                </div>
              )}
            </div>
          </div>

          {/* Sidebar Drawer */}
          <div className="drawer-side z-40">
            <label
              htmlFor="sidebar-drawer"
              aria-label="Close sidebar"
              className="drawer-overlay"
            ></label>
            <aside className="bg-base-100 border-base-300 h-full w-80 overflow-y-auto border-r lg:w-96">
              <UnifiedSidebar
                selectedConversationId={conversationId}
                onConversationSelect={handleConversationSelect}
                onStartConversation={handleStartConversation}
                activeTab={activeTab}
                onTabChange={handleTabChange}
                unreadCount={unreadCount}
                onUnreadCountChange={setUnreadCount}
                pendingConnectionCount={pendingConnectionCount}
                onPendingConnectionCountChange={setPendingConnectionCount}
              />
            </aside>
          </div>
        </div>
      </div>
    </>
  );
}

/**
 * Messages Page with Unified Sidebar and Mobile Drawer Pattern
 *
 * Mobile: Drawer-based sidebar with tabs (Chats, Connections)
 * Tablet+: Side-by-side sidebar and chat window
 *
 * Usage:
 * - /messages → Chats tab (default)
 * - /messages?tab=connections → Connections tab (includes UserSearch)
 * - /messages?conversation=<id> → Open specific conversation
 *
 * Feature 038: Consolidated to 2 tabs - UserSearch embedded in ConnectionManager
 * @see Feature 037 - Unified Messaging Sidebar
 */
export default function MessagesPage() {
  return (
    <MessagingGate>
      <Suspense
        fallback={
          <div className="flex h-screen items-center justify-center">
            <span className="loading loading-spinner loading-lg"></span>
          </div>
        }
      >
        <MessagesContent />
      </Suspense>
    </MessagingGate>
  );
}
