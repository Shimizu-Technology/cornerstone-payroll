import { useEffect, useRef, type RefObject } from 'react';
import { refreshPortalCounts } from '@/hooks/usePortalCounts';
import { ApiError, type ClientPortalThread, type PortalReadDisplay } from '@/services/api';

// DOM visibility, focus and the server-issued fetched range are all required.
// Cable/prefetch can update data, but cannot themselves acknowledge a message.
export function useDisplayedMessages(thread: ClientPortalThread | null, enabled: boolean,
  markRead: (id: number, data: PortalReadDisplay) => Promise<unknown>): RefObject<HTMLDivElement | null> {
  const pausedUntil = useRef(0);
  const container = useRef<HTMLDivElement>(null);
  // Every message shown in the foreground so far, per conversation. The server
  // advances the cursor only through a contiguous shown run, so reporting just
  // the current viewport would strand a message seen before scrolling away.
  const shownByThread = useRef(new Map<number, Set<number>>());
  useEffect(() => {
    const node = container.current;
    if (!node || !thread?.display_token || !enabled || !window.IntersectionObserver) return;
    const visible = new Set<number>();
    const shown = shownByThread.current.get(thread.id) ?? new Set<number>();
    shownByThread.current.set(thread.id, shown);
    const loaded = new Set((thread.messages || []).map(message => message.id));
    const sent = new Set<string>();
    let timer: ReturnType<typeof setTimeout>;
    let active = true;
    const flush = () => {
      clearTimeout(timer);
      timer = setTimeout(() => {
        if (!active || document.visibilityState !== 'visible' || !document.hasFocus() || node.closest('[inert]') || document.querySelector('[role="dialog"][aria-modal="true"]') || !node.getClientRects().length) return;
        if (Date.now() < pausedUntil.current) return;
        visible.forEach(id => shown.add(id));
        const ids = [...shown].filter(id => loaded.has(id)).sort((a, b) => a - b);
        const key = ids.join(',');
        if (!visible.size || !ids.length || sent.has(key)) return;
        sent.add(key);
        void markRead(thread.id, { foreground: true, display_token: thread.display_token!, displayed_message_ids: ids })
          // The live feed doesn't announce your own reads, so the unread badge asks again.
          .then(refreshPortalCounts)
          .catch((error: unknown) => {
            if (error instanceof ApiError && error.isWriteMaintenance) {
              pausedUntil.current = Date.now() + (error.retryAfterMs ?? 60_000);
            }
            sent.delete(key);
          });
      }, 200);
    };
    const onEntries: IntersectionObserverCallback = entries => {
      for (const entry of entries) {
        const id = Number((entry.target as HTMLElement).dataset.messageId);
        if (entry.isIntersecting && entry.intersectionRatio >= 0.5) visible.add(id);
        else visible.delete(id);
      }
      flush();
    };
    // On phones the document scrolls under the sticky top bar (and the support
    // bar above it), so a message behind them is not shown. Their height changes
    // when the window crosses lg, rotates, or the support bar grows, so the
    // observer is rebuilt whenever that top inset moves.
    let observer: IntersectionObserver | null = null;
    let inset = -1;
    const watch = () => {
      const top = Math.max(0, Math.round(document.querySelector('[data-app-top-bar]')?.getBoundingClientRect().bottom ?? 0));
      if (observer && top === inset) return;
      inset = top;
      observer?.disconnect();
      visible.clear();
      observer = new IntersectionObserver(onEntries, { threshold: [0, 0.5, 1], rootMargin: `-${top}px 0px 0px 0px` });
      node.querySelectorAll('[data-message-id]').forEach(element => observer!.observe(element));
    };
    watch();
    const wide = window.matchMedia?.('(min-width: 64rem)');
    wide?.addEventListener?.('change', watch);
    const topBar = document.querySelector('[data-app-top-bar]');
    const resize = topBar && typeof ResizeObserver !== 'undefined' ? new ResizeObserver(watch) : null;
    if (topBar) resize?.observe(topBar);
    // ClientSupportView publishes its bar height as an inline style on <html>.
    const rootStyle = new MutationObserver(watch);
    rootStyle.observe(document.documentElement, { attributes: true, attributeFilter: ['style'] });
    const overlays = new MutationObserver(flush);
    overlays.observe(document.body, { childList: true, subtree: true, attributes: true, attributeFilter: ['aria-modal', 'inert'] });
    window.addEventListener('focus', flush);
    document.addEventListener('visibilitychange', flush);
    return () => { active = false; observer?.disconnect(); wide?.removeEventListener?.('change', watch); resize?.disconnect(); rootStyle.disconnect(); overlays.disconnect(); clearTimeout(timer); window.removeEventListener('focus', flush); document.removeEventListener('visibilitychange', flush); };
  }, [thread, enabled, markRead]);
  return container;
}
