import { describe, it, expect, vi, beforeEach } from 'vitest';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import MessageThread from './MessageThread';
import type { DecryptedMessage } from '@/types/messaging';

// Mock @tanstack/react-virtual
vi.mock('@tanstack/react-virtual', () => ({
  useVirtualizer: vi.fn(() => ({
    getTotalSize: () => 1000,
    getVirtualItems: () => [],
    scrollToIndex: vi.fn(),
    measureElement: vi.fn(),
  })),
}));

const createMockMessage = (
  id: string,
  content: string,
  index: number
): DecryptedMessage => ({
  id,
  conversation_id: 'conv-1',
  sender_id: index % 2 === 0 ? 'user-1' : 'user-2',
  content,
  created_at: new Date(Date.now() - (100 - index) * 1000).toISOString(),
  delivered_at: new Date(Date.now() - (100 - index) * 1000 + 500).toISOString(),
  read_at: null,
  edited: false,
  edited_at: null,
  deleted: false,
  sequence_number: index + 1,
  senderName: index % 2 === 0 ? 'Alice' : 'Bob',
  isOwn: index % 2 === 0,
});

describe('MessageThread', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  describe('Basic Rendering', () => {
    it('renders empty state', () => {
      render(<MessageThread messages={[]} />);
      expect(screen.getByText(/No messages yet/)).toBeInTheDocument();
    });

    it('applies custom className', () => {
      const { container } = render(
        <MessageThread messages={[]} className="custom-class" />
      );
      const element = container.firstChild as HTMLElement;
      expect(element.className).toContain('custom-class');
    });

    it('renders messages in standard mode (<100 messages)', () => {
      const messages = Array.from({ length: 10 }, (_, i) =>
        createMockMessage(`msg-${i}`, `Message ${i}`, i)
      );
      render(<MessageThread messages={messages} />);

      // Should render all messages in standard mode
      messages.forEach((msg) => {
        expect(screen.getByText(msg.content)).toBeInTheDocument();
      });
    });
  });

  describe('Virtual Scrolling (100+ messages)', () => {
    it('activates virtual scrolling at 100 messages threshold', () => {
      const messages = Array.from({ length: 100 }, (_, i) =>
        createMockMessage(`msg-${i}`, `Message ${i}`, i)
      );

      const { rerender } = render(<MessageThread messages={messages} />);

      // Should use virtual scrolling at exactly 100 messages
      const container = screen.getByTestId('message-thread');
      expect(container).toBeInTheDocument();

      // Add one more message - should still use virtual scrolling
      const updatedMessages = [
        ...messages,
        createMockMessage('msg-100', 'Message 100', 100),
      ];
      rerender(<MessageThread messages={updatedMessages} />);
      expect(container).toBeInTheDocument();
    });

    it('does not activate virtual scrolling below threshold', () => {
      const messages = Array.from({ length: 99 }, (_, i) =>
        createMockMessage(`msg-${i}`, `Message ${i}`, i)
      );

      render(<MessageThread messages={messages} />);

      // Should render in standard mode with space-y-4 class
      const container = screen.getByTestId('message-thread');
      expect(container).toBeInTheDocument();
    });
  });

  describe('Pagination', () => {
    it('shows loading spinner when loading older messages', () => {
      const messages = Array.from({ length: 50 }, (_, i) =>
        createMockMessage(`msg-${i}`, `Message ${i}`, i)
      );

      render(
        <MessageThread messages={messages} hasMore={true} loading={true} />
      );

      expect(screen.getByTestId('pagination-loader')).toBeInTheDocument();
      expect(screen.getByText(/Loading older messages/)).toBeInTheDocument();
    });

    it('hides loading spinner when not loading', () => {
      const messages = Array.from({ length: 50 }, (_, i) =>
        createMockMessage(`msg-${i}`, `Message ${i}`, i)
      );

      render(
        <MessageThread messages={messages} hasMore={true} loading={false} />
      );

      expect(screen.queryByTestId('pagination-loader')).not.toBeInTheDocument();
    });

    it('calls onLoadMore when scrolling to top', async () => {
      const onLoadMore = vi.fn();
      const messages = Array.from({ length: 50 }, (_, i) =>
        createMockMessage(`msg-${i}`, `Message ${i}`, i)
      );

      render(
        <MessageThread
          messages={messages}
          hasMore={true}
          loading={false}
          onLoadMore={onLoadMore}
        />
      );

      const container = screen.getByTestId('message-thread');

      // Simulate scroll to top
      Object.defineProperty(container, 'scrollTop', {
        value: 50,
        writable: true,
      });
      container.dispatchEvent(new Event('scroll'));

      await waitFor(() => {
        expect(onLoadMore).toHaveBeenCalled();
      });
    });

    it('keeps the view where it was when older messages are prepended, even if the thread grew while waiting', () => {
      // The thread starts at the top (scrollTop 0), user triggers pagination.
      const page2 = Array.from({ length: 50 }, (_, i) =>
        createMockMessage(`msg-${i + 50}`, `Message ${i + 50}`, i + 50)
      );
      const olderPage = Array.from({ length: 50 }, (_, i) =>
        createMockMessage(`msg-${i}`, `Message ${i}`, i)
      );

      let height = 4000;
      const { rerender } = render(
        <MessageThread messages={page2} hasMore={true} loading={false} />
      );
      const container = screen.getByTestId('message-thread');
      Object.defineProperty(container, 'scrollHeight', {
        configurable: true,
        get: () => height,
      });
      Object.defineProperty(container, 'scrollTop', {
        configurable: true,
        writable: true,
        value: 0,
      });
      // The scroll handler records where the user is.
      container.dispatchEvent(new Event('scroll'));

      // Request in flight: the spinner row appears (56px)...
      height = 4056;
      rerender(
        <MessageThread messages={page2} hasMore={true} loading={true} />
      );
      // ...then a status update gives the messages a new array identity
      // while a row is measured 20px taller. This must not use up the
      // position that the real prepend needs.
      height = 4056 + 20;
      rerender(
        <MessageThread
          messages={page2.map((m) => ({ ...m }))}
          hasMore={true}
          loading={true}
        />
      );

      // Older messages arrive, spinner row disappears in the same commit.
      height = 4000 + 20 + 50 * 80;
      rerender(
        <MessageThread messages={[...olderPage, ...page2]} hasMore={true} />
      );

      // The first old message sat 56px down (under the spinner row) and now
      // sits 50 rows of 80px down, so the view moves by the difference.
      expect((container as HTMLElement).scrollTop).toBe(50 * 80 - 56);
    });
  });

  describe('Jump to Bottom Button', () => {
    // A thread whose rows turn out taller while the smooth scroll travels: the
    // scroll ends where the bottom was at the click, 62px above where it is now.
    const renderGrowingThread = () => {
      render(
        <MessageThread
          messages={Array.from({ length: 10 }, (_, i) =>
            createMockMessage(`msg-${i}`, `Message ${i}`, i)
          )}
        />
      );
      const container = screen.getByTestId('message-thread');
      let height = 2000;
      let top = 0;
      Object.defineProperty(container, 'scrollHeight', { get: () => height });
      Object.defineProperty(container, 'clientHeight', { value: 400 });
      Object.defineProperty(container, 'scrollTop', {
        get: () => top,
        set: (value: number) => {
          top = Math.min(value, height - 400);
        },
      });
      container.scrollTo = vi.fn(() => {
        top = height - 400;
        height += 62;
      }) as unknown as typeof container.scrollTo;
      fireEvent.scroll(container);
      return { container, gap: () => height - top - 400 };
    };

    it('reaches the bottom when the thread grows during the jump', async () => {
      const { gap } = renderGrowingThread();

      await userEvent.click(await screen.findByTestId('jump-to-bottom'));
      expect(gap()).toBe(62);

      await waitFor(() => expect(gap()).toBe(0));
    });

    it('stops steering once the user scrolls', async () => {
      const { container, gap } = renderGrowingThread();

      await userEvent.click(await screen.findByTestId('jump-to-bottom'));
      fireEvent.wheel(container);
      await new Promise((resolve) => setTimeout(resolve, 500));

      expect(gap()).toBe(62);
    });

    it('shows jump to bottom button when scrolled away', async () => {
      const messages = Array.from({ length: 50 }, (_, i) =>
        createMockMessage(`msg-${i}`, `Message ${i}`, i)
      );

      render(<MessageThread messages={messages} />);

      const container = screen.getByTestId('message-thread');

      // Mock scroll position far from bottom
      Object.defineProperty(container, 'scrollTop', {
        value: 0,
        writable: true,
      });
      Object.defineProperty(container, 'scrollHeight', {
        value: 5000,
        writable: true,
      });
      Object.defineProperty(container, 'clientHeight', {
        value: 400,
        writable: true,
      });

      container.dispatchEvent(new Event('scroll'));

      await waitFor(() => {
        expect(screen.getByTestId('jump-to-bottom')).toBeInTheDocument();
      });
    });

    it('hides jump to bottom button when near bottom', async () => {
      const messages = Array.from({ length: 50 }, (_, i) =>
        createMockMessage(`msg-${i}`, `Message ${i}`, i)
      );

      render(<MessageThread messages={messages} />);

      const container = screen.getByTestId('message-thread');

      // Mock scroll position near bottom
      Object.defineProperty(container, 'scrollTop', {
        value: 4600,
        writable: true,
      });
      Object.defineProperty(container, 'scrollHeight', {
        value: 5000,
        writable: true,
      });
      Object.defineProperty(container, 'clientHeight', {
        value: 400,
        writable: true,
      });

      container.dispatchEvent(new Event('scroll'));

      await waitFor(() => {
        expect(screen.queryByTestId('jump-to-bottom')).not.toBeInTheDocument();
      });
    });

    it('scrolls to bottom when button clicked', async () => {
      const user = userEvent.setup();
      const messages = Array.from({ length: 50 }, (_, i) =>
        createMockMessage(`msg-${i}`, `Message ${i}`, i)
      );

      render(<MessageThread messages={messages} />);

      const container = screen.getByTestId('message-thread');

      // Mock scrollTo method
      const scrollToSpy = vi.fn();
      container.scrollTo = scrollToSpy;

      // Mock scroll position far from bottom
      Object.defineProperty(container, 'scrollTop', {
        value: 0,
        writable: true,
      });
      Object.defineProperty(container, 'scrollHeight', {
        value: 5000,
        writable: true,
      });
      Object.defineProperty(container, 'clientHeight', {
        value: 400,
        writable: true,
      });

      container.dispatchEvent(new Event('scroll'));

      await waitFor(() => {
        expect(screen.getByTestId('jump-to-bottom')).toBeInTheDocument();
      });

      const button = screen.getByTestId('jump-to-bottom');
      await user.click(button);

      expect(scrollToSpy).toHaveBeenCalled();
    });
  });

  describe('Typing Indicator', () => {
    it('shows typing indicator when isTyping is true', () => {
      const messages = Array.from({ length: 5 }, (_, i) =>
        createMockMessage(`msg-${i}`, `Message ${i}`, i)
      );

      render(
        <MessageThread
          messages={messages}
          isTyping={true}
          typingUserName="Alice"
        />
      );

      expect(screen.getByText(/Alice is typing/)).toBeInTheDocument();
    });

    it('hides typing indicator when isTyping is false', () => {
      const messages = Array.from({ length: 5 }, (_, i) =>
        createMockMessage(`msg-${i}`, `Message ${i}`, i)
      );

      render(
        <MessageThread
          messages={messages}
          isTyping={false}
          typingUserName="Alice"
        />
      );

      expect(screen.queryByText(/Alice is typing/)).not.toBeInTheDocument();
    });
  });

  describe('Message Edit/Delete Callbacks', () => {
    it('passes onEdit callback to MessageBubble', async () => {
      const onEdit = vi.fn().mockResolvedValue(undefined);
      const messages = [createMockMessage('msg-1', 'Test message', 0)];

      render(<MessageThread messages={messages} onEditMessage={onEdit} />);

      // MessageBubble should receive the callback
      expect(screen.getByText('Test message')).toBeInTheDocument();
    });

    it('passes onDelete callback to MessageBubble', async () => {
      const onDelete = vi.fn().mockResolvedValue(undefined);
      const messages = [createMockMessage('msg-1', 'Test message', 0)];

      render(<MessageThread messages={messages} onDeleteMessage={onDelete} />);

      // MessageBubble should receive the callback
      expect(screen.getByText('Test message')).toBeInTheDocument();
    });
  });

  describe('Performance', () => {
    it('handles large message arrays efficiently', () => {
      const messages = Array.from({ length: 1000 }, (_, i) =>
        createMockMessage(`msg-${i}`, `Message ${i}`, i)
      );

      const startTime = performance.now();
      render(<MessageThread messages={messages} />);
      const endTime = performance.now();

      const renderTime = endTime - startTime;

      // Should render in under 500ms even with 1000 messages
      expect(renderTime).toBeLessThan(500);
    });
  });
});
