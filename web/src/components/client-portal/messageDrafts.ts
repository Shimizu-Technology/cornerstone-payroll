import type { ClientDocument } from '@/services/api';

// A file picked from the device. Its upload key stays the same across
// retries, so a retried upload returns the files the server already saved.
export type LocalAttachment = { kind: 'file'; id: string; file: File; uploadKey: string; status: 'waiting' | 'uploading' | 'failed'; error?: string };
export type SavedAttachment = { kind: 'document'; id: string; document: ClientDocument };
export type ComposerAttachment = LocalAttachment | SavedAttachment;

export type MessageDraft = {
  subject: string;
  body: string;
  attachments: ComposerAttachment[];
  // The send retry key and the exact content it was first used for.
  sendKey?: { identity: string; key: string };
};

export const EMPTY_DRAFT: MessageDraft = { subject: '', body: '', attachments: [] };
const STORAGE_PREFIX = 'portal-message-draft:';

// Drafts are keyed by company and conversation, so text or files never move
// to another client or topic. Text and uploaded files also survive a reload
// in this tab; device files that have not uploaded yet stay in memory only.
const memory = new Map<string, MessageDraft>();

function storageKey(key: string): string {
  return `${STORAGE_PREFIX}${key}`;
}

/** One person's drafts for one client; conversations add ":new" or ":thread:<id>". */
export function messageDraftScope(userId: number | null | undefined, companyId: number | null | undefined): string {
  return `${userId ?? 'anonymous'}:${companyId}`;
}

/**
 * Starts a message somewhere else in the app (it opens in Messages, unsent).
 * Text already being written there is kept, with the new text added after it.
 */
export function startDraft(key: string, text: { subject?: string; body: string }): void {
  const current = readDraft(key);
  if (current.body.includes(text.body)) return;
  writeDraft(key, {
    ...current,
    subject: current.subject || text.subject || '',
    body: current.body.trim() ? `${current.body.trimEnd()}\n\n${text.body}` : text.body,
    sendKey: undefined,
  });
}

// A message started on a page that may still ask about unsaved changes. It waits
// here, and only the Messages page that navigation reaches writes it as a draft:
// someone who chooses to stay leaves nothing behind.
let offered: { id: string; key: string; text: { subject?: string; body: string } } | null = null;

/** Navigation state that carries a new message to Messages (claimOfferedDraft). */
export function offerDraft(key: string, text: { subject?: string; body: string }): { offeredDraft: string } {
  offered = { id: `${Date.now()}:${Math.random()}`, key, text };
  return { offeredDraft: offered.id };
}

/** Writes the message this visit to Messages was opened with, once. A reload finds nothing to write again. */
export function claimOfferedDraft(state: unknown): void {
  if (!offered || (state as { offeredDraft?: unknown } | null)?.offeredDraft !== offered.id) return;
  const { key, text } = offered;
  offered = null;
  startDraft(key, text);
}

export function readDraft(key: string): MessageDraft {
  const cached = memory.get(key);
  if (cached) return cached;
  try {
    const raw = window.sessionStorage.getItem(storageKey(key));
    if (!raw) return EMPTY_DRAFT;
    const parsed = JSON.parse(raw) as { subject?: string; body?: string; documents?: ClientDocument[]; sendKey?: MessageDraft['sendKey'] };
    const draft: MessageDraft = {
      subject: typeof parsed.subject === 'string' ? parsed.subject : '',
      body: typeof parsed.body === 'string' ? parsed.body : '',
      attachments: Array.isArray(parsed.documents) ? parsed.documents.map(document => ({ kind: 'document' as const, id: `document:${document.id}`, document })) : [],
      sendKey: parsed.sendKey,
    };
    memory.set(key, draft);
    return draft;
  } catch {
    return EMPTY_DRAFT;
  }
}

export function writeDraft(key: string, draft: MessageDraft): void {
  const empty = !draft.subject && !draft.body && !draft.attachments.length;
  if (empty) memory.delete(key); else memory.set(key, draft);
  try {
    if (empty) {
      window.sessionStorage.removeItem(storageKey(key));
      return;
    }
    const documents = draft.attachments.filter((item): item is SavedAttachment => item.kind === 'document').map(item => item.document);
    window.sessionStorage.setItem(storageKey(key), JSON.stringify({ subject: draft.subject, body: draft.body, documents, sendKey: draft.sendKey }));
  } catch {
    // Storage can be full or disabled; the in-memory draft still works.
  }
}

export function clearDraft(key: string): void {
  writeDraft(key, EMPTY_DRAFT);
}

export function hasDraft(key: string): boolean {
  const draft = readDraft(key);
  return Boolean(draft.subject.trim() || draft.body.trim() || draft.attachments.length);
}

// Forgets every draft in this tab, for example after signing out.
export function clearAllDrafts(): void {
  offered = null;
  memory.clear();
  try {
    Object.keys(window.sessionStorage).filter(key => key.startsWith(STORAGE_PREFIX)).forEach(key => window.sessionStorage.removeItem(key));
  } catch {
    // Storage unavailable; memory is already cleared.
  }
}
