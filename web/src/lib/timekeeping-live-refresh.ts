export type TimekeepingLiveChangeReason =
  | 'clock_in'
  | 'clock_out'
  | 'break_start'
  | 'break_end'
  | 'category_switch'
  | 'staff_punch';

const WINDOW_EVENT = 'cornerstone:timekeeping-live-change';
const CHANNEL_NAME = 'cornerstone-timekeeping-live';
const TAB_ID = globalThis.crypto?.randomUUID?.() ?? `${Date.now()}-${Math.random().toString(36).slice(2)}`;

/**
 * Broadcasts a punch or break transition so open Who's Working / Today views
 * refresh immediately (same tab via CustomEvent, other tabs via BroadcastChannel).
 */
export function notifyTimekeepingLiveChange(reason: TimekeepingLiveChangeReason): void {
  const payload = { reason, at: Date.now(), tabId: TAB_ID };
  if (typeof window !== 'undefined') {
    window.dispatchEvent(new CustomEvent(WINDOW_EVENT, { detail: payload }));
  }
  if (typeof BroadcastChannel !== 'undefined') {
    try {
      const channel = new BroadcastChannel(CHANNEL_NAME);
      channel.postMessage(payload);
      channel.close();
    } catch {
      // Ignore BroadcastChannel errors in restricted contexts.
    }
  }
}

/**
 * Subscribes to live punch/break notifications and returns a cleanup callback.
 */
export function subscribeTimekeepingLiveChange(onChange: () => void): () => void {
  const handleWindowEvent = () => onChange();
  if (typeof window !== 'undefined') {
    window.addEventListener(WINDOW_EVENT, handleWindowEvent);
  }

  let channel: BroadcastChannel | null = null;
  if (typeof BroadcastChannel !== 'undefined') {
    try {
      channel = new BroadcastChannel(CHANNEL_NAME);
      channel.onmessage = (event: MessageEvent<{ tabId?: string }>) => {
        if (event.data?.tabId === TAB_ID) return;
        onChange();
      };
    } catch {
      channel = null;
    }
  }

  return () => {
    if (typeof window !== 'undefined') {
      window.removeEventListener(WINDOW_EVENT, handleWindowEvent);
    }
    if (channel) {
      channel.onmessage = null;
      channel.close();
    }
  };
}
