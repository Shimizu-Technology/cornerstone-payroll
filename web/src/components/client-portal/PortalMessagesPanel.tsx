import { formatGuamDateTime } from '@/lib/utils';
import { useFeedback, useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, type ReactElement } from 'react';
import { useLocation, useNavigate, useSearchParams } from 'react-router';
import { ArrowLeft, CheckCircle2, FileQuestion, MessageSquare, Plus, Wifi } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Select } from '@/components/ui/select';
import { LoadMoreFooter } from '@/components/ui/load-more';
import { appendUniqueById, hasMorePages } from '@/lib/paged-list';
import { InboxReturnLink } from './InboxReturnLink';
import { ResourceActivity, type ResourceActivityApi } from './ResourceActivity';
import { useDisplayedMessages } from './useDisplayedMessages';
import { MessageComposer, type ComposerSend, type ComposerSent } from './MessageComposer';
import { MessageAttachments } from './MessageAttachments';
import { FileRequestAnswer, FileRequestCard } from './FileRequestCard';
import { sentFileMarkedWrong, stepLabel, wrongFileNote, type PortalDocumentsApi } from './portalFiles';
import { RequestFileDialog } from './RequestFileDialog';
import { claimOfferedDraft, hasDraft, messageDraftScope } from './messageDrafts';
import { useCompany } from '@/contexts/CompanyContext';
import { useAuth } from '@/contexts/AuthContext';
import { useOptionalEntitlements } from '@/hooks/useEntitlements';
import { useFirmName } from '@/hooks/useFirmName';
import { PORTALS_MODULE } from '@/lib/coworker-access';
import { Badge } from '@/components/ui/badge';
import { subscribeToClientPortalThreads } from '@/services/clientPortalCable';
import { appScroller } from '@/lib/app-scroll';
import { useSupportSession } from '@/lib/support-session';
import { supportToken } from '@/support/grant';
import { WhoToCall } from './WhoToCall';
import type { BoundedListMeta, ClientDocument, ClientPortalMessage, ClientPortalThread, PortalFileRequest, PortalReadDisplay } from '@/services/api';

type PortalThreadsApi = ResourceActivityApi & {
  unreadCount: () => Promise<{ data: { unread_count: number } }>;
  list: (params?: { status?: string; page?: number }) => Promise<{ data: ClientPortalThread[]; meta?: BoundedListMeta & { unread_count?: number } }>;
  markRead: (id: number, data: PortalReadDisplay) => Promise<{ data: ClientPortalThread }>;
  get: (id: number) => Promise<{ data: ClientPortalThread }>;
  create: (data: { subject: string; body?: string; document_ids?: number[]; idempotency_key: string }) => Promise<{ data: ClientPortalThread }>;
  update: (id: number, data: { subject?: string; status?: 'open' | 'resolved' }) => Promise<{ data: ClientPortalThread }>;
  createMessage: (threadId: number, data: { body?: string; document_ids?: number[]; idempotency_key: string }) => Promise<{ data: ClientPortalMessage }>;
};

type PortalPeriodRefDetail = {
  id: number | null;
  ref: string;
  label: string;
  thread_id: number | null;
};

type PortalPeriodMessagesApi = {
  get: (ref: string) => Promise<{ data: PortalPeriodRefDetail }>;
  message: (ref: string, data: { body?: string; document_ids?: number[]; idempotency_key: string }) => Promise<{ data: ClientPortalMessage; thread_id: number }>;
};

type Props = {
  api: PortalThreadsApi;
  periodApi?: PortalPeriodMessagesApi;
  documents: ClientDocument[];
  documentsApi?: PortalDocumentsApi;
  audience?: 'client' | 'staff';
  audienceLabel: string;
  description: string;
  canResolve?: boolean;
  initialThreadId?: number | null;
};

const FILTERS = [{ value: '', label: 'All conversations' }, { value: 'open', label: 'Open' }, { value: 'resolved', label: 'Resolved' }];
const noDocumentsApi: PortalDocumentsApi = {
  list: () => Promise.resolve({ data: [] }),
  upload: () => Promise.reject(new Error('Uploads are not available here.')),
  preview: () => Promise.reject(new Error('Preview is not available here.')),
  download: () => Promise.reject(new Error('Download is not available here.')),
  opened: () => Promise.resolve(),
  activity: () => Promise.resolve({ data: [], meta: { current_page: 1, total_pages: 1, total_count: 0, per_page: 25 } as BoundedListMeta }),
};

function formatDateTime(value?: string | null) {
  if (!value) return 'No messages yet';
  return formatGuamDateTime(value);
}

function upsertThread(threads: ClientPortalThread[], next: ClientPortalThread): ClientPortalThread[] {
  const exists = threads.some((thread) => thread.id === next.id);
  const merged = exists ? threads.map((thread) => (thread.id === next.id ? next : thread)) : [next, ...threads];
  return merged.sort((a, b) => {
    const aTime = new Date(a.last_message_at || a.created_at).getTime();
    const bTime = new Date(b.last_message_at || b.created_at).getTime();
    return bTime - aTime || b.id - a.id;
  });
}

function messageDocuments(message: ClientPortalMessage): ClientDocument[] {
  if (message.documents) return message.documents;
  return message.document ? [message.document] : [];
}

function preview(message?: ClientPortalMessage | null): string {
  if (!message) return 'No message body';
  if (message.kind === 'file_request' && message.file_request) return `File requested: ${message.file_request.title}`;
  return stepLabel(message) || message.body || messageDocuments(message)[0]?.title || 'No message body';
}

export function PortalMessagesPanel(props: Props): ReactElement {
  const { activeCompanyId, refreshCompanies } = useCompany();
  // A message offered while this page is already open (from Find) starts it again, so the
  // new message opens with its text. Later address changes drop the offer and keep the page.
  const arriving = (useLocation().state as { offeredDraft?: string } | null)?.offeredDraft;
  const [offer, setOffer] = useState(arriving);
  if (arriving && arriving !== offer) setOffer(arriving);
  return <PortalMessagesContent key={`${activeCompanyId}:${offer ?? ''}`} {...props} companyId={activeCompanyId} refreshCompanies={refreshCompanies} />;
}

function PortalMessagesContent({ api, periodApi, documents, documentsApi = noDocumentsApi, audience = 'client', initialThreadId = null, audienceLabel, description, canResolve = false, companyId, refreshCompanies }: Props & {
  companyId: number | null;
  refreshCompanies: () => Promise<void>;
}): ReactElement {
  const panelRef = useRef<HTMLDivElement>(null);
  const { user, isClientViewer } = useAuth();
  const supportSession = useSupportSession();
  // A Client viewer starts and answers conversations in words; sending files is a manager's.
  const textOnly = audience === 'client' && isClientViewer === true;
  // Staff in View As, or signed in as a viewer, read conversations but can't write in them.
  // So does a client whose plan has no messages: the server refuses the send.
  const { permitsCompanyModule } = useOptionalEntitlements();
  const readOnly = audience === 'client'
    && (Boolean(supportToken) || (textOnly && supportSession) || !permitsCompanyModule(PORTALS_MODULE, companyId));
  // Drafts belong to one person and one client.
  const draftScope = messageDraftScope(user?.id, companyId);
  // A question asked on another page ("Ask …") becomes a draft here, before anything below reads drafts.
  const { state: arrivedWith } = useLocation();
  useState(() => claimOfferedDraft(arrivedWith));
  const [searchParams, setSearchParams] = useSearchParams();
  const navigate = useNavigate();
  const filter = FILTERS.some(option => option.value === searchParams.get('conversations')) ? searchParams.get('conversations') || '' : '';
  const urlThreadId = Number(searchParams.get('thread_id')) || null;
  // A link to one file request (from the home page or its email).
  const urlRequestId = Number(searchParams.get('request')) || null;
  const urlPeriodRef = (searchParams.get('period_ref') || searchParams.get('pay_period_id') || '').trim() || null;
  // "Send a message" from a payday: the cursor goes in its message box, once.
  const composeOnce = useRef(searchParams.get('compose') === '1');
  // On a phone the conversation heading takes focus when it opens, except for
  // that link's conversation: there the message box keeps it.
  const composeHeadingSkip = useRef(composeOnce.current ? urlThreadId : null);
  // Only a deep link scrolls the panel into view, not later selections.
  const deepLinkThreadId = useRef(initialThreadId);
  useEffect(() => {
    if (deepLinkThreadId.current) panelRef.current?.scrollIntoView?.({ block: 'start' });
  }, []);
  const [unreadCount, setUnreadCount] = useState<number | null>(null);
  const unreadFetchVersion = useRef(0);
  const threadFetchVersions = useRef(new Map<number, number>());
  const [threads, setThreads] = useState<ClientPortalThread[]>([]);
  const [threadsMeta, setThreadsMeta] = useState<BoundedListMeta | null>(null);
  // Ids already included in meta.total_count: rows from list pages, plus live
  // rows a later page response has since counted. A conversation that arrives
  // live, is not counted, and has an id above every listed id was created after
  // the list was read, so it is added to the shown total until a page counts it.
  // A live update to an older, not-yet-loaded conversation (lower id) is
  // already in total_count and is not added.
  const countedThreadIds = useRef(new Set<number>());
  const maxListedThreadId = useRef(0);
  const [liveNewThreadIds, setLiveNewThreadIds] = useState<number[]>([]);
  const liveNewThreadIdsRef = useRef<number[]>([]);
  const [loadingMore, setLoadingMore] = useState(false);
  const [loadMoreError, setLoadMoreError] = useState<string | null>(null);
  const [selectedId, setSelectedId] = useState<number | null>(initialThreadId || urlThreadId);
  const [selectedThread, setSelectedThread] = useState<ClientPortalThread | null>(null);
  // Which message box that link's cursor goes in: a conversation's, the new
  // one's, or not known until the pay period loads. Null once it has gone there.
  const [composeIn, setComposeIn] = useState<number | 'new' | 'period' | null>(() => (
    composeOnce.current ? urlThreadId ?? (urlPeriodRef && periodApi ? 'period' : 'new') : null
  ));
  const [loading, setLoading] = useState(true);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const { notify } = useFeedback();
  const [connected, setConnected] = useState(false);
  const [unavailable, setUnavailable] = useState(false);
  const [refreshingAccess, setRefreshingAccess] = useState(false);
  const [connectionAttempt, setConnectionAttempt] = useState(0);
  const unavailableRef = useRef(false);
  const dataGeneration = useRef(0);
  const [mobileConversationOpen, setMobileConversationOpen] = useState(Boolean(initialThreadId || urlThreadId));
  const [newFormOpen, setNewFormOpen] = useState(() => hasDraft(`${draftScope}:new`) || Boolean(urlPeriodRef && periodApi) || (composeOnce.current && !urlThreadId));
  const [linkedPeriod, setLinkedPeriod] = useState<PortalPeriodRefDetail | null>(null);
  const [loadingLinkedPeriod, setLoadingLinkedPeriod] = useState(Boolean(urlPeriodRef && periodApi));
  const [linkedPeriodError, setLinkedPeriodError] = useState<string | null>(null);
  const [requestOpen, setRequestOpen] = useState<{ threadId: number | null; subject: string | null } | null>(null);
  // The client's choice in a conversation: answer this request, or (null) write a message.
  const [answerChoice, setAnswerChoice] = useState<{ threadId: number; requestId: number | null } | null>(null);
  // The conversation that opened with a reply drafted (see keepReply).
  // "Send a message" opens the reply box even when a file request is waiting.
  const [replyKeptFor, setReplyKeptFor] = useState<number | null>(() => (composeOnce.current ? urlThreadId : null));
  const [sendingRequestIds, setSendingRequestIds] = useState<number[]>([]);
  // Phone history: opening a conversation pushes an entry, so the browser's
  // Back and the in-page Back both return to the same filtered list.
  const pushedConversation = useRef(false);
  const listScroll = useRef(0);
  const restoreListFocus = useRef<number | null>(null);
  const rowRefs = useRef(new Map<number, HTMLButtonElement>());
  const conversationHeading = useRef<HTMLParagraphElement>(null);
  const scrollToEnd = useRef(false);

  const [desktop, setDesktop] = useState(() => window.matchMedia('(min-width: 1024px)').matches);
  useEffect(() => {
    const query = window.matchMedia('(min-width: 1024px)');
    const update = () => setDesktop(query.matches);
    query.addEventListener('change', update);
    return () => query.removeEventListener('change', update);
  }, []);
  const scrollContainer = (): HTMLElement => appScroller(panelRef.current);

  const openConversation = useCallback((id: number): void => {
    setSelectedId(id);
    setMobileConversationOpen(true);
    const hasPeriodParam = Boolean(searchParams.get('period_ref') || searchParams.get('pay_period_id'));
    if (desktop) {
      // Keeps the selection in the URL for reloads and links, without a history entry.
      if (Number(searchParams.get('thread_id')) === id && !hasPeriodParam) return;
      const next = new URLSearchParams(searchParams);
      next.delete('period_ref');
      next.delete('pay_period_id');
      next.set('thread_id', String(id));
      setSearchParams(next, { replace: true });
      return;
    }
    listScroll.current = scrollContainer().scrollTop;
    restoreListFocus.current = id;
    if (Number(searchParams.get('thread_id')) === id && !hasPeriodParam) return;
    const next = new URLSearchParams(searchParams);
    next.delete('period_ref');
    next.delete('pay_period_id');
    next.set('thread_id', String(id));
    pushedConversation.current = !hasPeriodParam;
    setSearchParams(next, hasPeriodParam ? { replace: true } : undefined);
  }, [desktop, searchParams, setSearchParams]);

  const clearPeriodLink = useCallback((): void => {
    setLinkedPeriod(null);
    setLinkedPeriodError(null);
    setLoadingLinkedPeriod(false);
    if (!searchParams.get('period_ref') && !searchParams.get('pay_period_id')) return;
    const next = new URLSearchParams(searchParams);
    next.delete('period_ref');
    next.delete('pay_period_id');
    setSearchParams(next, { replace: true });
  }, [searchParams, setSearchParams]);

  useEffect(() => {
    if (!urlPeriodRef || !periodApi || !companyId || unavailable) {
      setLinkedPeriod(null);
      setLinkedPeriodError(null);
      setLoadingLinkedPeriod(false);
      return;
    }
    let active = true;
    const generation = dataGeneration.current;
    setLoadingLinkedPeriod(true);
    setLinkedPeriodError(null);
    periodApi.get(urlPeriodRef)
      .then((response) => {
        if (!active || generation !== dataGeneration.current || unavailableRef.current) return;
        const period = response.data;
        if (period.thread_id) {
          // "Send a message" keeps its reply box and cursor in the conversation it turned out to have.
          if (composeOnce.current) {
            composeHeadingSkip.current = period.thread_id;
            setReplyKeptFor(period.thread_id);
          }
          setComposeIn(current => (current === 'period' ? period.thread_id ?? null : current));
          setLinkedPeriod(null);
          setNewFormOpen(false);
          openConversation(period.thread_id);
          return;
        }
        setComposeIn(current => (current === 'period' ? 'new' : current));
        setLinkedPeriod(period);
        setNewFormOpen(true);
        setMobileConversationOpen(false);
      })
      .catch((err) => {
        if (!active || generation !== dataGeneration.current || unavailableRef.current) return;
        setLinkedPeriod(null);
        setLinkedPeriodError(err instanceof Error ? err.message : 'Could not load that pay period.');
        setNewFormOpen(true);
      })
      .finally(() => {
        if (active) setLoadingLinkedPeriod(false);
      });
    return () => { active = false; };
  }, [companyId, openConversation, periodApi, unavailable, urlPeriodRef]);

  const closeConversation = useCallback((): void => {
    setMobileConversationOpen(false);
    if (!searchParams.get('thread_id')) return;
    if (pushedConversation.current) {
      pushedConversation.current = false;
      navigate(-1);
      return;
    }
    const next = new URLSearchParams(searchParams);
    next.delete('thread_id');
    next.delete('request');
    setSearchParams(next, { replace: true });
  }, [navigate, searchParams, setSearchParams]);

  // The browser's Back and Forward drive the phone view.
  const previousUrlThread = useRef(urlThreadId);
  useEffect(() => {
    const previous = previousUrlThread.current;
    previousUrlThread.current = urlThreadId;
    if (previous === urlThreadId) return;
    if (urlThreadId) { setSelectedId(urlThreadId); setMobileConversationOpen(true); }
    else { pushedConversation.current = false; setMobileConversationOpen(false); }
  }, [urlThreadId]);

  // Back on a phone restores the list's scroll position and focus.
  useLayoutEffect(() => {
    if (desktop || mobileConversationOpen) return;
    scrollContainer().scrollTop = listScroll.current;
    const id = restoreListFocus.current;
    restoreListFocus.current = null;
    if (id) rowRefs.current.get(id)?.focus({ preventScroll: true });
  }, [desktop, mobileConversationOpen]);

  const selectedThreadId = selectedThread?.id;
  useEffect(() => {
    if (!desktop && mobileConversationOpen && selectedThreadId) {
      if (composeHeadingSkip.current === selectedThreadId) { composeHeadingSkip.current = null; return; }
      conversationHeading.current?.focus({ preventScroll: true });
    }
  }, [desktop, mobileConversationOpen, selectedThreadId]);

  // Runs after the message box has taken the cursor, so it never takes it again.
  useEffect(() => {
    if (composeIn === null || (composeIn === 'new' ? loadingLinkedPeriod || readOnly : composeIn !== selectedThreadId)) return;
    composeOnce.current = false;
    setComposeIn(null);
  }, [composeIn, loadingLinkedPeriod, readOnly, selectedThreadId]);

  // A link to one request brings that request into view once, after the
  // conversation heading above has had focus: the answer form when this person
  // can answer it, otherwise the request in the conversation (view-only people,
  // or a request that is already closed).
  const followedRequest = useRef<number | null>(null);
  useEffect(() => {
    if (!urlRequestId) { followedRequest.current = null; return; }
    // On a phone the conversation may not be showing yet; wait until it is.
    if (followedRequest.current === urlRequestId || (!desktop && !mobileConversationOpen)) return;
    const target = panelRef.current?.querySelector<HTMLElement>(`[data-file-request-answer="${urlRequestId}"]`)
      ?? panelRef.current?.querySelector<HTMLElement>(`[data-file-request="${urlRequestId}"]`);
    if (!target) return;
    followedRequest.current = urlRequestId;
    target.scrollIntoView?.({ block: 'center' });
    target.focus({ preventScroll: true });
  }, [desktop, mobileConversationOpen, selectedThread, urlRequestId]);

  const fetchThread = useCallback(async (id: number): Promise<{ data: ClientPortalThread } | null> => {
    const version = (threadFetchVersions.current.get(id) ?? 0) + 1;
    threadFetchVersions.current.set(id, version);
    const response = await api.get(id);
    return threadFetchVersions.current.get(id) === version ? response : null;
  }, [api]);
  // List pages also carry an unread count. Apply one only if no count request
  // started after the page was requested, and retire any older one in flight.
  const applyPageUnreadCount = useCallback((requestedAt: number, count: number | undefined): void => {
    if (requestedAt !== unreadFetchVersion.current) return;
    unreadFetchVersion.current += 1;
    setUnreadCount(count ?? null);
  }, []);

  const refreshUnreadCount = useCallback(async (): Promise<void> => {
    const generation = dataGeneration.current;
    const version = ++unreadFetchVersion.current;
    const response = await api.unreadCount();
    if (generation === dataGeneration.current && version === unreadFetchVersion.current && !unavailableRef.current) setUnreadCount(response.data.unread_count);
  }, [api]);
  const markDisplayed = useCallback(async (id: number, data: PortalReadDisplay): Promise<void> => {
    const response = await api.markRead(id, data);
    if (unavailableRef.current) return;
    setThreads(current => current.map(thread => thread.id === id ? { ...thread, unread: response.data.unread } : thread));
    await refreshUnreadCount();
    window.dispatchEvent(new Event('portal-work-changed'));
  }, [api, refreshUnreadCount]);
  const messagesContainer = useDisplayedMessages(selectedThread, !unavailable && (desktop || mobileConversationOpen), markDisplayed);

  const updateLiveNewThreadIds = useCallback((update: (ids: number[]) => number[]): void => {
    liveNewThreadIdsRef.current = update(liveNewThreadIdsRef.current);
    setLiveNewThreadIds(liveNewThreadIdsRef.current);
  }, []);

  const resetThreadCounts = useCallback((listed: ClientPortalThread[]): void => {
    countedThreadIds.current = new Set(listed.map(thread => thread.id));
    maxListedThreadId.current = listed.reduce((max, thread) => Math.max(max, thread.id), 0);
    updateLiveNewThreadIds(() => []);
  }, [updateLiveNewThreadIds]);

  const noteLiveThread = useCallback((thread: ClientPortalThread): void => {
    if (countedThreadIds.current.has(thread.id) || thread.id <= maxListedThreadId.current) return;
    updateLiveNewThreadIds(ids => (ids.includes(thread.id) ? ids : [...ids, thread.id]));
  }, [updateLiveNewThreadIds]);

  // Live updates and local changes respect the selected filter. A counted
  // conversation that leaves the filter is taken out of the shown total.
  const filterRef = useRef(filter);
  useLayoutEffect(() => { filterRef.current = filter; }, [filter]);
  const departedThreadIds = useRef(new Set<number>());
  const [departedCount, setDepartedCount] = useState(0);
  const applyListedThread = useCallback((thread: ClientPortalThread): void => {
    const current = filterRef.current;
    if (current && thread.status !== current) {
      if (countedThreadIds.current.has(thread.id) && !departedThreadIds.current.has(thread.id)) {
        departedThreadIds.current.add(thread.id);
        setDepartedCount(departedThreadIds.current.size);
      }
      updateLiveNewThreadIds(ids => ids.filter(id => id !== thread.id));
      setThreads(listed => listed.filter(item => item.id !== thread.id));
      return;
    }
    if (departedThreadIds.current.delete(thread.id)) setDepartedCount(departedThreadIds.current.size);
    noteLiveThread(thread);
    setThreads(listed => upsertThread(listed, thread));
  }, [noteLiveThread, updateLiveNewThreadIds]);
  const clearDeparted = useCallback((): void => {
    departedThreadIds.current = new Set();
    setDepartedCount(0);
  }, []);

  const listParams = useCallback((page?: number): { status?: string; page?: number } | undefined => {
    const params: { status?: string; page?: number } = {};
    if (filter) params.status = filter;
    if (page) params.page = page;
    return Object.keys(params).length ? params : undefined;
  }, [filter]);

  const loadThreads = useCallback(async () => {
    if (!companyId || unavailableRef.current) return;
    const generation = dataGeneration.current;
    const unreadRequestedAt = unreadFetchVersion.current;
    try {
      setLoading(true);
      setError(null);
      const response = await api.list(listParams());
      if (generation !== dataGeneration.current || unavailableRef.current) return;
      const companyThreads = response.data.filter(thread => thread.company_id === companyId);
      setThreads(companyThreads);
      setThreadsMeta(response.meta ?? null);
      // The header always shows the all-conversations count.
      if (!filter) applyPageUnreadCount(unreadRequestedAt, response.meta?.unread_count);
      else void refreshUnreadCount();
      resetThreadCounts(companyThreads);
      clearDeparted();
      setLoadMoreError(null);
      setSelectedId((current) => current || response.data.find(thread => thread.company_id === companyId)?.id || null);
    } catch (err) {
      if (generation === dataGeneration.current && !unavailableRef.current) setError(err instanceof Error ? err.message : 'Failed to load messages');
    } finally {
      if (generation === dataGeneration.current && !unavailableRef.current) setLoading(false);
    }
  }, [api, applyPageUnreadCount, clearDeparted, companyId, filter, listParams, refreshUnreadCount, resetThreadCounts, setError]);

  useEffect(() => {
    void loadThreads();
  }, [loadThreads, connectionAttempt]);

  const loadMoreThreads = async () => {
    if (!companyId || !threadsMeta || unavailableRef.current) return;
    const generation = dataGeneration.current;
    // Live conversations that arrived before this request are in its total_count.
    const countedByRequest = [...liveNewThreadIdsRef.current];
    const unreadRequestedAt = unreadFetchVersion.current;
    try {
      setLoadingMore(true);
      setLoadMoreError(null);
      const response = await api.list(listParams(threadsMeta.current_page + 1));
      if (generation !== dataGeneration.current || unavailableRef.current) return;
      const pageThreads = response.data.filter(thread => thread.company_id === companyId);
      const nowCounted = new Set([...countedByRequest, ...pageThreads.map(thread => thread.id)]);
      nowCounted.forEach(id => countedThreadIds.current.add(id));
      updateLiveNewThreadIds(ids => ids.filter(id => !nowCounted.has(id)));
      setThreads((current) => appendUniqueById(current, pageThreads));
      setThreadsMeta(response.meta ?? null);
      clearDeparted();
      if (!filter) applyPageUnreadCount(unreadRequestedAt, response.meta?.unread_count);
    } catch (err) {
      if (generation === dataGeneration.current) setLoadMoreError(err instanceof Error ? err.message : 'Failed to load more conversations');
    } finally {
      setLoadingMore(false);
    }
  };

  useEffect(() => {
    if (!companyId) return;
    let active = true;
    let unsubscribe: (() => void) | undefined;
    subscribeToClientPortalThreads(companyId, {
      onThread: ({ thread }) => {
        if (!active || unavailableRef.current) return;
        setConnected(true);
        // Company broadcasts carry no personal read state or display proof.
        const generation = dataGeneration.current;
        void fetchThread(thread.id).then(response => {
          if (!response || !active || generation !== dataGeneration.current || unavailableRef.current || response.data.company_id !== companyId) return;
          applyListedThread(response.data);
          setSelectedThread(current => current?.id === thread.id ? response.data : current);
          void refreshUnreadCount();
        }).catch(() => setConnected(false));
      },
      onConnected: () => {
        if (!active) return;
        const wasUnavailable = unavailableRef.current;
        unavailableRef.current = false;
        setUnavailable(false);
        setConnected(true);
        if (wasUnavailable) void loadThreads();
      },
      onError: () => { if (active) setConnected(false); },
      onUnavailable: () => {
        if (!active) return;
        unavailableRef.current = true;
        dataGeneration.current += 1;
        setUnavailable(true);
        setConnected(false);
        setLoading(false);
        setThreads([]);
        setThreadsMeta(null);
        resetThreadCounts([]);
        setLoadMoreError(null);
        setSelectedId(null);
        setSelectedThread(null);
        setMobileConversationOpen(false);
      },
    }).then((cleanup) => {
      if (active) unsubscribe = cleanup;
      else cleanup();
    }).catch(() => { if (active) setConnected(false); });

    return () => {
      active = false;
      unsubscribe?.();
    };
  }, [companyId, connectionAttempt, loadThreads, applyListedThread, resetThreadCounts, fetchThread, refreshUnreadCount]);

  useEffect(() => {
    if (!selectedId) {
      setSelectedThread(null);
      return;
    }

    let active = true;
    fetchThread(selectedId)
      .then((response) => {
        if (!response || !active || unavailableRef.current || response.data.company_id !== companyId) return;
        setSelectedThread(response.data);
        applyListedThread(response.data);
      })
      .catch((err) => { if (active && !unavailableRef.current) { setMobileConversationOpen(false); setError(err instanceof Error ? err.message : 'Failed to load conversation'); } });

    return () => {
      active = false;
    };
  }, [applyListedThread, fetchThread, companyId, selectedId, setError]);

  // After a send, show the newest message without animated scrolling.
  useEffect(() => {
    if (!scrollToEnd.current) return;
    scrollToEnd.current = false;
    const node = messagesContainer.current;
    if (node) node.scrollTop = node.scrollHeight;
  }, [selectedThread, messagesContainer]);

  // A changed archive marker in the documents list follows an archive or
  // unarchive, so re-read the open conversation. Its own markers stay
  // authoritative over list data that has not changed.
  const documentArchiveSignature = useMemo(
    () => documents.map(document => `${document.id}:${document.archived_at ?? ''}`).join(','),
    [documents]
  );
  const seenArchiveSignature = useRef(documentArchiveSignature);
  useEffect(() => {
    if (seenArchiveSignature.current === documentArchiveSignature) return;
    seenArchiveSignature.current = documentArchiveSignature;
    if (!selectedId || unavailableRef.current) return;

    let active = true;
    api.get(selectedId)
      .then((response) => {
        if (!active || unavailableRef.current || response.data.company_id !== companyId) return;
        setSelectedThread(current => (current?.id === response.data.id ? response.data : current));
      })
      .catch(() => undefined);

    return () => {
      active = false;
    };
  }, [api, companyId, documentArchiveSignature, selectedId]);

  const refreshSelected = useCallback(async (id: number): Promise<void> => {
    const generation = dataGeneration.current;
    const response = await fetchThread(id);
    if (!response || generation !== dataGeneration.current || unavailableRef.current || response.data.company_id !== companyId) return;
    scrollToEnd.current = true;
    setSelectedThread(current => (current?.id === id ? response.data : current));
    applyListedThread(response.data);
  }, [applyListedThread, companyId, fetchThread]);

  const createThread = async ({ subject, body, document_ids, idempotency_key }: ComposerSend): Promise<ComposerSent> => {
    if (unavailableRef.current) throw new Error('This client is unavailable.');
    const generation = dataGeneration.current;
    if (linkedPeriod && periodApi) {
      if (!body && !document_ids.length) throw new Error('Write a message or attach a file.');
      const periodRef = linkedPeriod.id ? String(linkedPeriod.id) : linkedPeriod.ref;
      const posted = await periodApi.message(periodRef, {
        body: body || undefined,
        document_ids: document_ids.length ? document_ids : undefined,
        idempotency_key,
      });
      if (generation !== dataGeneration.current || unavailableRef.current) return;
      window.dispatchEvent(new Event('portal-work-changed'));
      setLinkedPeriod(null);
      setNewFormOpen(false);
      let refreshFailed = false;
      try {
        const threadResponse = await fetchThread(posted.thread_id);
        if (threadResponse && generation === dataGeneration.current && !unavailableRef.current && threadResponse.data.company_id === companyId) {
          applyListedThread(threadResponse.data);
          setSelectedThread(threadResponse.data);
        }
      } catch {
        refreshFailed = true;
      }
      openConversation(posted.thread_id);
      return { refreshFailed };
    }
    if (!subject && !body && !document_ids.length) throw new Error('Add a subject or message to start a conversation.');
    const response = await api.create({ subject: subject || 'Portal message', body: body || undefined, document_ids: document_ids.length ? document_ids : undefined, idempotency_key });
    if (generation !== dataGeneration.current || unavailableRef.current || response.data.company_id !== companyId) return;
    applyListedThread(response.data);
    setSelectedThread(response.data);
    setNewFormOpen(false);
    openConversation(response.data.id);
  };

  const sendReply = async (thread: ClientPortalThread, { body, document_ids, idempotency_key }: ComposerSend): Promise<ComposerSent> => {
    if (unavailableRef.current) throw new Error('This client is unavailable.');
    const generation = dataGeneration.current;
    await api.createMessage(thread.id, { body: body || undefined, document_ids: document_ids.length ? document_ids : undefined, idempotency_key });
    if (generation !== dataGeneration.current || unavailableRef.current) return;
    setError(null);
    window.dispatchEvent(new Event('portal-work-changed'));
    try {
      await refreshSelected(thread.id);
    } catch {
      // The composer turns this into one "sent, reload" warning.
      return { refreshFailed: true };
    }
  };

  const updateStatus = async (status: 'open' | 'resolved') => {
    if (unavailableRef.current || !selectedThread) return;

    const generation = dataGeneration.current;
    try {
      setError(null);
      const response = await api.update(selectedThread.id, { status });
      if (generation !== dataGeneration.current || unavailableRef.current || response.data.company_id !== companyId) return;
      setSelectedThread(response.data);
      applyListedThread(response.data);
      notify({ tone: 'success', message: status === 'resolved' ? 'Conversation marked resolved.' : 'Conversation reopened.' });
    } catch (err) {
      if (generation === dataGeneration.current && !unavailableRef.current) setError(err instanceof Error ? err.message : 'Failed to update conversation status');
    }
  };

  const refreshAccess = async () => {
    setRefreshingAccess(true);
    try {
      await refreshCompanies();
      setError(null);
      setConnectionAttempt(attempt => attempt + 1);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Unable to refresh client access');
    } finally {
      setRefreshingAccess(false);
    }
  };

  const changeFilter = (value: string): void => {
    const next = new URLSearchParams(searchParams);
    if (value) next.set('conversations', value); else next.delete('conversations');
    setSearchParams(next, { replace: true });
  };

  // Library copies win for archive state, except that the conversation's own
  // archived marker is authoritative.
  const libraryById = useMemo(() => new Map(documents.map(document => [document.id, document])), [documents]);
  const bubbleDocuments = (message: ClientPortalMessage): ClientDocument[] => messageDocuments(message)
    .map(document => (document.archived_at ? document : libraryById.get(document.id) || document));

  const staff = audience === 'staff';
  const openRequests = selectedThread?.open_file_request_count ?? 0;
  // The client answers each open request outside the scrolling conversation,
  // one form at a time: a request's form or the reply box, never both, so
  // there is one upload button and Send stays in view.
  const clientRequests: PortalFileRequest[] = !staff && !textOnly && !readOnly && selectedThread
    ? (selectedThread.messages || []).flatMap(message => (message.kind === 'file_request' && message.file_request
      && (message.file_request.status === 'requested' || message.file_request.status === 'responded') ? [message.file_request] : []))
    : [];
  const linkedRequest = clientRequests.find(request => request.id === urlRequestId);
  // A reply already drafted here (say, from "A check didn't arrive?") opens in the reply box, not behind a request,
  // and the box stays while the person clears the draft to rewrite it. A request link still opens its request.
  const replyDrafted = Boolean(selectedThread) && hasDraft(`${draftScope}:thread:${selectedThread?.id}`);
  if (selectedThread && replyDrafted && replyKeptFor !== selectedThread.id) setReplyKeptFor(selectedThread.id);
  const keepReply = replyDrafted || (selectedThread != null && replyKeptFor === selectedThread.id);
  const defaultAnswerId = (linkedRequest?.status === 'requested' ? linkedRequest
    : keepReply ? null : clientRequests.find(request => request.status === 'requested'))?.id ?? null;
  const chosenAnswerId = selectedThread && answerChoice?.threadId === selectedThread.id ? answerChoice.requestId : defaultAnswerId;
  const answeringId = clientRequests.some(request => request.id === chosenAnswerId) ? chosenAnswerId : null;
  const chooseAnswer = (requestId: number | null): void => { if (selectedThread) setAnswerChoice({ threadId: selectedThread.id, requestId }); };
  // Pressing Send makes that form the person's choice, so a live update can't
  // swap it for the next request while the file is on its way.
  const requestSending = (threadId: number, requestId: number, sending: boolean): void => {
    setSendingRequestIds(current => [...current.filter(id => id !== requestId), ...(sending ? [requestId] : [])]);
    if (sending) setAnswerChoice({ threadId, requestId });
  };
  // A send can finish after the person opened another conversation or request:
  // it closes only its own form.
  const closeSentAnswer = (threadId: number, requestId: number): void => {
    setAnswerChoice(current => (current?.requestId === requestId ? { threadId, requestId: null } : current));
  };

  return (
    <div ref={panelRef} className="scroll-mt-40"><Card>
      <CardHeader>
        {initialThreadId && <InboxReturnLink />}
        <div className="flex flex-wrap items-start justify-between gap-3">
          <div>
            <CardTitle>Portal Messages <span className="text-sm font-normal text-neutral-500">{unreadCount === null ? null : `${unreadCount} unread`}</span></CardTitle>
            <CardDescription>{description}</CardDescription>
            {audience === 'client' && !readOnly && <WhoToCall quiet className="mt-1" />}
          </div>
          <div className="flex items-center gap-2 rounded-full bg-neutral-100 px-3 py-1 text-xs text-neutral-600">
            <Wifi className="h-3.5 w-3.5" aria-hidden />
            {connected ? 'Live updates on' : unavailable ? 'Live updates unavailable' : 'Live updates pending'}
          </div>
        </div>
      </CardHeader>
      <CardContent>
        {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}

        {unavailable && <div className="mb-4 space-y-2" role="status">
          <p className="text-sm text-neutral-700">This client's connection is unavailable. Refresh access before sending messages.</p>
          <Button type="button" variant="outline" disabled={refreshingAccess} onClick={() => void refreshAccess()}>
            {refreshingAccess ? 'Refreshing access…' : 'Refresh access'}
          </Button>
        </div>}
        <div className="grid gap-5 lg:grid-cols-[320px_minmax(0,1fr)]">
          <div className={`${mobileConversationOpen ? 'hidden lg:block' : 'block'} min-w-0 space-y-4`}>
            {!readOnly && <>
            <div className="flex flex-wrap gap-2 lg:hidden">
              <Button type="button" variant={newFormOpen ? 'outline' : 'primary'} aria-expanded={newFormOpen} aria-controls="portal-new-conversation" onClick={() => setNewFormOpen(open => !open)}>
                <Plus className="mr-2 h-4 w-4" aria-hidden />{newFormOpen ? 'Hide new conversation' : 'New conversation'}
              </Button>
              {staff && <Button type="button" variant="outline" disabled={unavailable} onClick={() => setRequestOpen({ threadId: null, subject: null })}><FileQuestion className="mr-2 h-4 w-4" aria-hidden />Request a file</Button>}
            </div>
            <div id="portal-new-conversation" className={`${newFormOpen ? 'block' : 'hidden lg:block'} rounded-lg border border-neutral-200 bg-neutral-50 p-4`}>
              {urlPeriodRef && periodApi && loadingLinkedPeriod && (
                <p role="status" className="mb-3 text-sm text-neutral-600">Loading pay period…</p>
              )}
              {linkedPeriodError && (
                <div role="alert" className="mb-3 rounded-md border border-danger-200 bg-danger-50 p-3 text-sm text-danger-800">
                  <p>{linkedPeriodError}</p>
                  <button type="button" onClick={clearPeriodLink} className="mt-1 inline-flex min-h-11 items-center font-semibold underline">
                    Start a general conversation instead
                  </button>
                </div>
              )}
              {linkedPeriod && (
                <div className="mb-3 rounded-md border border-primary-200 bg-primary-50/70 px-3 py-2 text-sm text-neutral-900">
                  <p className="font-semibold">Payroll {linkedPeriod.label}</p>
                  <p className="mt-0.5 text-xs text-neutral-700">{textOnly && !linkedPeriod.thread_id
                    ? 'The conversation is named after this pay period, so the firm knows which one you mean.'
                    : 'This conversation stays linked to this pay period.'}</p>
                  <button type="button" onClick={clearPeriodLink} className="mt-1 inline-flex min-h-11 items-center text-xs font-semibold text-primary-800 underline">
                    Start a general conversation instead
                  </button>
                </div>
              )}
              {/* Not while the pay period loads: what's typed would go to the general draft, then vanish from view. */}
              {!(urlPeriodRef && periodApi && loadingLinkedPeriod) && <MessageComposer
                draftKey={linkedPeriod ? `${draftScope}:period:${linkedPeriod.id ? String(linkedPeriod.id) : linkedPeriod.ref}` : `${draftScope}:new`}
                documentsApi={documentsApi}
                textOnly={textOnly}
                withSubject={!linkedPeriod}
                label={`Message ${audienceLabel}`}
                placeholder={`Message ${audienceLabel}`}
                submitLabel="Send"
                autoFocus={composeIn === 'new'}
                disabled={unavailable || (Boolean(urlPeriodRef && periodApi) && Boolean(linkedPeriodError))}
                onSend={createThread}
                actions={staff ? <Button type="button" variant="ghost" className="hidden lg:inline-flex" disabled={unavailable} onClick={() => setRequestOpen({ threadId: null, subject: null })}><FileQuestion className="mr-2 h-4 w-4" aria-hidden />Request a file</Button> : undefined}
              />}
            </div>
            </>}
            {readOnly && <WhoToCall question="Questions about anything here?" />}

            <label className="block text-xs font-medium text-neutral-600">Show
              <Select value={filter} onChange={event => changeFilter(event.target.value)}>
                {FILTERS.map(option => <option key={option.value} value={option.value}>{option.label}</option>)}
              </Select>
            </label>
            <div className="overflow-hidden rounded-lg border border-neutral-200">
              {loading ? (
                <div className="p-4 text-sm text-neutral-500" role="status">Loading conversations...</div>
              ) : threads.length === 0 ? (
                <div className="p-4 text-sm text-neutral-500">{filter ? 'No conversations match this filter.' : 'No portal conversations yet.'}</div>
              ) : (
                threads.map((thread) => (
                  <button
                    key={thread.id}
                    ref={node => { if (node) rowRefs.current.set(thread.id, node); else rowRefs.current.delete(thread.id); }}
                    type="button"
                    aria-current={selectedId === thread.id ? 'true' : undefined}
                    onClick={() => openConversation(thread.id)}
                    className={`block min-h-11 w-full border-b border-neutral-100 px-4 py-3 text-left last:border-b-0 hover:bg-neutral-50 focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-primary-500 ${
                      selectedId === thread.id ? 'bg-primary-50' : 'bg-white'
                    }`}
                  >
                    <div className="flex items-center justify-between gap-3">
                      <p className="min-w-0 break-words text-sm font-semibold text-neutral-900 [overflow-wrap:anywhere]">{thread.subject}</p>
                      {thread.unread && <span aria-label="Unread conversation" className="h-2 w-2 shrink-0 rounded-full bg-primary-600" />}
                    </div>
                    <p className="mt-1 truncate text-xs text-neutral-500">{preview(thread.latest_message)}</p>
                    <p className="mt-1 text-xs text-neutral-500">
                      {formatDateTime(thread.last_message_at || thread.created_at)}
                      {thread.status === 'resolved' ? ' · Resolved' : ''}
                      {thread.open_file_request_count ? ` · ${thread.open_file_request_count === 1 ? '1 file requested' : `${thread.open_file_request_count} files requested`}` : ''}
                    </p>
                  </button>
                ))
              )}
              {!loading && (
                <LoadMoreFooter
                  shown={threads.length}
                  total={threadsMeta ? Math.max(threads.length, threadsMeta.total_count + liveNewThreadIds.length - departedCount) : threads.length}
                  noun="conversations"
                  hasMore={hasMorePages(threadsMeta)}
                  loading={loadingMore}
                  error={loadMoreError}
                  onLoadMore={() => void loadMoreThreads()}
                />
              )}
            </div>
          </div>

          <div className={`${mobileConversationOpen ? 'block' : 'hidden lg:block'} min-w-0 rounded-lg border border-neutral-200`}>
            {selectedThread ? (
              <>
                <div className="flex flex-wrap items-center justify-between gap-3 border-b border-neutral-200 px-4 py-3">
                  <div className="flex min-w-0 items-start gap-2">
                    <button type="button" className="-ml-1 inline-flex min-h-11 items-center justify-center gap-1 rounded-lg px-1 text-sm font-medium text-neutral-700 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-500 lg:hidden" onClick={closeConversation} aria-label="Back to conversations"><ArrowLeft className="h-5 w-5" aria-hidden /><span aria-hidden>Back</span></button>
                    <div className="min-w-0 break-words">
                    <p ref={conversationHeading} tabIndex={-1} className="font-semibold text-neutral-900 focus:outline-none [overflow-wrap:anywhere]">{selectedThread.subject}</p>
                    <p className="text-xs text-neutral-500">
                      {selectedThread.status === 'resolved' ? `Resolved ${formatDateTime(selectedThread.resolved_at)}.${readOnly ? '' : ' A new message reopens it.'}` : 'Open conversation'}
                      {openRequests ? ` · ${openRequests === 1 ? '1 file requested' : `${openRequests} files requested`}` : ''}
                    </p>
                    </div>
                  </div>
                  <div className="flex flex-wrap gap-2">
                    {staff && (
                      <Button type="button" variant="outline" size="sm" disabled={unavailable} onClick={() => setRequestOpen({ threadId: selectedThread.id, subject: selectedThread.subject })}>
                        <FileQuestion className="mr-2 h-4 w-4" aria-hidden />Request a file
                      </Button>
                    )}
                    {canResolve && (
                      <Button
                        type="button"
                        variant="outline"
                        size="sm"
                        disabled={unavailable}
                        onClick={() => void updateStatus(selectedThread.status === 'resolved' ? 'open' : 'resolved')}
                      >
                        <CheckCircle2 className="mr-2 h-4 w-4" aria-hidden />
                        {selectedThread.status === 'resolved' ? 'Reopen' : 'Resolve'}
                      </Button>
                    )}
                  </div>
                </div>

                <div ref={messagesContainer} className="max-h-[min(520px,60dvh)] space-y-3 overflow-y-auto bg-neutral-50/60 p-4">
                  {(selectedThread.messages || []).map((message) => (
                    <MessageBubble key={message.id} message={message} documents={bubbleDocuments(message)} documentsApi={documentsApi}
                      audience={audience} onChanged={() => refreshSelected(selectedThread.id)} />
                  ))}
                </div>

                {clientRequests.length > 0 && (
                  <div className="space-y-3 border-t border-neutral-200 p-4">
                    {clientRequests.map(request => (
                      <FileRequestAnswer key={request.id} request={request} active={answeringId === request.id} sending={sendingRequestIds.includes(request.id)}
                        onSendingChange={sending => requestSending(selectedThread.id, request.id, sending)}
                        draftScope={draftScope} documentsApi={documentsApi} onOpen={() => chooseAnswer(request.id)} onClose={() => chooseAnswer(null)} onSent={() => closeSentAnswer(selectedThread.id, request.id)}
                        onChanged={() => refreshSelected(selectedThread.id)} />
                    ))}
                  </div>
                )}
                <ResourceActivity key={selectedThread.id} id={selectedThread.id} api={api} revision={selectedThread.updated_at} />
                {/* Support staff who can only read get who to call here instead of a
                    reply box. On a wide screen the list beside it already shows it. */}
                <div className={`border-t border-neutral-200 p-4${readOnly ? ' lg:hidden' : ''}`}>
                  {readOnly && <WhoToCall question="Questions about this conversation?" />}
                  {!readOnly && (answeringId ? (
                    <Button type="button" variant="ghost" onClick={() => chooseAnswer(null)}>
                      <MessageSquare className="mr-2 h-4 w-4" aria-hidden />Write a message instead
                    </Button>
                  ) : (
                    <MessageComposer key={selectedThread.id} draftKey={`${draftScope}:thread:${selectedThread.id}`} documentsApi={documentsApi} textOnly={textOnly}
                      label={`Reply ${audienceLabel}`} placeholder={`Reply ${audienceLabel}`} submitLabel="Send" disabled={unavailable}
                      autoFocus={composeIn === selectedThread.id}
                      onSend={payload => sendReply(selectedThread, payload)} />
                  ))}
                </div>
              </>
            ) : (
              <div className="p-10 text-center text-sm text-neutral-500">
                <MessageSquare className="mx-auto mb-2 h-5 w-5" aria-hidden />{readOnly ? 'Select a conversation.' : 'Select or start a conversation.'}
              </div>
            )}
          </div>
        </div>
      </CardContent>
      {staff && requestOpen && (
        <RequestFileDialog open onOpenChange={open => { if (!open) setRequestOpen(null); }} threadId={requestOpen.threadId} threadSubject={requestOpen.subject}
          onCreated={thread => {
            applyListedThread(thread);
            setSelectedThread(thread);
            scrollToEnd.current = true;
            openConversation(thread.id);
          }} />
      )}
    </Card></div>
  );
}

function MessageBubble({ message, documents, documentsApi, audience, onChanged }: {
  message: ClientPortalMessage;
  documents: ClientDocument[];
  documentsApi: PortalDocumentsApi;
  audience: 'client' | 'staff';
  onChanged: () => Promise<void>;
}): ReactElement {
  const firm = useFirmName();
  const fromStaff = message.author_audience === 'staff';
  const step = stepLabel(message);
  // A later file for the same request replaced this one; the file itself stays.
  const replaced = message.kind === 'file_response' && Boolean(message.file_request?.last_response_message_id)
    && message.file_request?.last_response_message_id !== message.id;
  // The file the client said was the wrong one; it keeps the mark after a newer file or a withdrawal.
  const wrongFile = message.kind === 'file_response' && Boolean(message.marked_wrong);
  // Still the request's last file, and the request still waits for the right one.
  const stillOwed = wrongFile && message.file_request?.last_response_message_id === message.id && sentFileMarkedWrong(message.file_request);
  return (
    <article data-message-id={message.id} className={`rounded-lg border px-4 py-3 shadow-sm ${fromStaff ? 'border-neutral-200 bg-white' : 'border-primary-100 bg-white'}`}>
      <div className="flex flex-wrap items-center justify-between gap-2">
        <p className="text-sm font-semibold text-neutral-900">
          {message.author_name || 'Unknown user'}
          {fromStaff && audience === 'client' ? <span className="font-normal text-neutral-600"> · {firm}</span> : null}
        </p>
        <p className="text-xs text-neutral-500"><time dateTime={message.created_at}>{formatDateTime(message.created_at)}</time></p>
      </div>
      {step && <p className="mt-2 flex flex-wrap items-center gap-2 text-xs font-semibold text-neutral-700">{step}{replaced && <Badge variant="default">Replaced</Badge>}{wrongFile && <Badge variant="warning">Wrong file</Badge>}</p>}
      {stillOwed && <p className="mt-1 text-xs text-neutral-600">{audience === 'client'
        ? 'The request is still open.'
        : 'The right one is coming.'}</p>}
      {replaced && <p className="mt-1 text-xs text-neutral-600">{audience === 'client' ? 'You sent a different file after this one.' : 'The client sent a different file after this one.'}</p>}
      {message.body && <p className="mt-2 whitespace-pre-wrap break-words text-sm text-neutral-700">{message.body}</p>}
      <MessageAttachments documents={documents} api={documentsApi} note={wrongFileNote(message, audience)} />
      {message.kind === 'file_request' && message.file_request && (
        <FileRequestCard request={message.file_request} audience={audience} onChanged={onChanged} />
      )}
    </article>
  );
}
