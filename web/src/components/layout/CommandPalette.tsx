import { createPortal } from 'react-dom';
import { useEffect, useMemo, useRef, useState, type ReactNode } from 'react';
import { useLocation, useNavigate } from 'react-router';
import {
  Building2,
  Calculator,
  Check,
  ClipboardCheck,
  FileSpreadsheet,
  FileStack,
  Mail,
  LockKeyholeOpen,
  MessageSquare,
  Search,
  Users,
  X,
} from 'lucide-react';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { useW2cCorrectionsAvailability } from '@/hooks/useW2cCorrectionsAvailability';
import { useAccountingHandoffAvailability } from '@/hooks/useAccountingHandoffAvailability';
import { useRemittanceQueueAvailability } from '@/hooks/useRemittanceQueueAvailability';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useEntitlements } from '@/hooks/useEntitlements';
import { NO_TAX_NUMBERS, useTaxFind } from '@/hooks/useTaxFind';
import { useSupportSession } from '@/lib/support-session';
import { clientLabels, isUnreadyTestWorkspace, organizationClients } from '@/lib/client-switch-labels';
import { getCompanySwitchRedirect } from '@/lib/company-switching';
import { platformShortcut } from '@/lib/keyboard-shortcuts';
import { addClientPath, employeesPath, newEmployeePath } from '@/lib/routes';
import { cn } from '@/lib/utils';
import { buildNavigationContext, canUseTaxNavigation, getVisibleNavigationGroups, LOCKED_HOURS_WORDS, usesTimekeeping, type NavigationScope } from './navigation';
import { messageDraftScope, offerDraft } from '@/components/client-portal/messageDrafts';
import { useFirmName } from '@/hooks/useFirmName';
import { messageFirmBlock, PORTALS_MODULE } from '@/lib/coworker-access';
import { REPEAT_PAY_MESSAGE } from '@/lib/repeatPay';
import { STAFF_W2_ANCHOR } from '@/lib/staffW2Due';
import { TIME_LOCK_ANCHOR } from '@/lib/time-lock';
import { hasTaxNumber, letterSubject, returnAgency, taxClientPath, taxReturnPath } from '@/lib/tax-practice';
import type { TaxPracticeContext } from '@/services/tax-practice';

type CommandPaletteMode = 'all' | 'companies';

interface CommandPaletteProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  mode?: CommandPaletteMode;
  onModeChange?: (mode: CommandPaletteMode) => void;
  w2cCorrectionsAvailable?: boolean;
  accountingHandoffAvailable?: boolean;
  remittanceQueueAvailable?: boolean;
  taxContext?: TaxPracticeContext | null;
}

type CommandKind = 'navigation' | 'company';

interface CommandItem {
  id: string;
  label: string;
  description: string;
  group: string;
  keywords: string[];
  /** The page's name before the menu cleanup, shown when someone searches for it. */
  formerLabel?: string;
  icon: ReactNode;
  kind: CommandKind;
  href?: string;
  companyId?: number;
  /** Opens Messages with this written, unsent. */
  message?: { subject: string; body: string };
}

const MAX_COMMAND_RESULTS = 20;
const RESERVED_CLIENT_SLOTS = 3;
const ASKS_ABOUT_LOCKED_HOURS = /^(time|hours)$|\b(un)?lock(s|ed|ing)?\b|\breopen/;

const EMPTY_QUERY_PRIORITY: readonly string[] = [
  'client-inbox',
  'home',
  'portal-dashboard',
  'employees',
  'pay-periods',
  'portal-pay-periods',
  'portal-payroll-files',
  'portal-messages',
  'reports',
  'checks-payments',
  'year-end',
  'employee-loans',
  'employee-app-settings',
  'employee-app-switch',
  'employee-app-rollout',
  'employee-app-status',
  'contact-details',
  'portal-contact-details',
  'departments',
  'portal-documents',
  'portal-change-requests',
  'portal-team-access',
  'portal-support-access',
  'new-employee',
];

const EMPTY_QUERY_RANK = new Map(EMPTY_QUERY_PRIORITY.map((id, index) => [id, index]));

/** The badge on each ⌘K result says what the page acts on, matching the sidebar's headings. */
function scopeBadge(scope: NavigationScope, clientName: string | undefined, isClient: boolean): string {
  if (scope === 'personal') return 'Just you';
  if (scope === 'platform') return 'Platform';
  if (scope === 'tax') return 'Tax Practice';
  if (scope === 'firm') return 'All clients';
  return isClient ? 'Your company' : clientName ?? 'This client';
}

function showsFormerLabel(command: CommandItem, query: string): boolean {
  if (!query || !command.formerLabel) return false;
  return command.formerLabel.toLowerCase().includes(query) && !command.label.toLowerCase().includes(query);
}

function normalize(value: string) {
  return value.trim().toLowerCase();
}

function scoreCommand(command: CommandItem, query: string) {
  if (!query) return 1;

  const haystack = [command.label, command.formerLabel ?? '', command.description, command.group, ...command.keywords]
    .join(' ')
    .toLowerCase();
  const label = command.label.toLowerCase();

  if (label === query) return 100;
  if (label.startsWith(query)) return 80;
  if (label.includes(query)) return 65;
  if (haystack.includes(query)) return 50;

  const terms = query.split(/\s+/).filter(Boolean);
  return terms.every((term) => haystack.includes(term)) ? 25 : 0;
}

export function CommandPalette({
  open,
  onOpenChange,
  mode = 'all',
  onModeChange,
  w2cCorrectionsAvailable: w2cCorrectionsAvailableProp,
  accountingHandoffAvailable: accountingHandoffAvailableProp,
  remittanceQueueAvailable: remittanceQueueAvailableProp,
  taxContext,
}: CommandPaletteProps) {
  const navigate = useNavigate();
  const location = useLocation();
  const canManageClientAdministration = useSelectedCompanyCapability('manage_client_administration');
  const canManageClientConfiguration = useSelectedCompanyCapability('manage_client_configuration');
  const locksTimeByRole = useSelectedCompanyCapability('manage_time_tracking_lock');
  const firm = useFirmName();
  const { user, isAdmin, isSuperAdmin, isAccountant, isClient, hasCapability } = useAuth();
  const { companies, activeCompany, activeCompanyId, activeOrganizationId, canViewClientManagement, canSwitchCompany, switchCompany } = useCompany();
  const fetchedW2cCorrectionsAvailable = useW2cCorrectionsAvailability(
    activeCompanyId,
    w2cCorrectionsAvailableProp === undefined && !isClient && hasCapability('payroll_operations'),
  );
  const w2cCorrectionsAvailable = w2cCorrectionsAvailableProp ?? fetchedW2cCorrectionsAvailable;
  const fetchedAccountingHandoffAvailable = useAccountingHandoffAvailability(
    activeOrganizationId ?? user?.organization_id,
    accountingHandoffAvailableProp === undefined && !isClient && hasCapability('payroll_operations'),
  );
  const accountingHandoffAvailable = accountingHandoffAvailableProp ?? fetchedAccountingHandoffAvailable;
  const fetchedRemittanceQueueAvailable = useRemittanceQueueAvailability(
    `${user?.id}:${activeOrganizationId}`,
    remittanceQueueAvailableProp === undefined && !isClient && hasCapability('payroll_operations'),
  );
  const remittanceQueueAvailable = remittanceQueueAvailableProp ?? fetchedRemittanceQueueAvailable;
  // Same /auth/me rules as the sidebar: shortcuts leave only when an enforced plan lacks the module.
  const { staff: staffEntitlements, permitsCompanyModule, permitsOrganizationModule, entitlesCompanyModule } = useEntitlements();
  // Sign in as or View As: pages that only send for the client stay out of the menu and Find.
  const supportSession = useSupportSession();
  const messageBlocked = messageFirmBlock(activeCompany, {
    supportSession, portalMessagesAllowed: permitsCompanyModule(PORTALS_MODULE, activeCompanyId),
  }) !== null;
  const taxOnly = user?.role === 'tax_only';
  const taxSearchAllowed = canUseTaxNavigation({ user, isClient, isSuperAdmin, activeOrganizationId, supportSession, taxContext });
  const [query, setQuery] = useState('');
  const typed = query.trim();
  const searchOrganization = activeOrganizationId ?? user?.organization_id;
  const taxFind = useTaxFind({
    typed: query, enabled: open && mode !== 'companies' && taxSearchAllowed, organization: searchOrganization, userId: user?.id,
  });
  const taxAnswer = taxFind.answer;
  const taxItems = useMemo<CommandItem[]>(() => [
    ...(taxAnswer?.clients ?? []).map((client): CommandItem => ({
      id: `tax-client-${client.id}`,
      label: client.display_name,
      group: 'Tax client',
      description: [client.archived ? 'Archived' : null, client.phone].filter(Boolean).join(' · '),
      icon: <Users className="h-4 w-4" />,
      keywords: [],
      kind: 'navigation',
      href: taxClientPath(client.id),
    })),
    ...(taxAnswer?.returns ?? []).map((item): CommandItem => ({
      id: `tax-return-${item.id}`,
      label: item.client_display_name ?? 'Tax client',
      group: item.return_type === 'notice' ? 'Tax letter' : 'Tax return',
      description: (item.return_type === 'notice'
        ? [item.tax_year, letterSubject(item), returnAgency(item), item.notice_number?.trim()] : [item.tax_year, item.form_type]).filter(Boolean).join(' · '),
      icon: item.return_type === 'notice' ? <Mail className="h-4 w-4" /> : <FileStack className="h-4 w-4" />,
      keywords: [],
      kind: 'navigation',
      href: taxReturnPath(item.id),
    })),
  ], [taxAnswer]);
  const [selectedId, setSelectedId] = useState<string | null>(null);
  const inputRef = useRef<HTMLInputElement>(null);
  const commandButtonRefs = useRef<Array<HTMLButtonElement | null>>([]);

  const { commands, lockedHoursNeedAsking } = useMemo<{ commands: CommandItem[]; lockedHoursNeedAsking: boolean }>(() => {
    const items: CommandItem[] = [];
    const add = (command: CommandItem) => items.push(command);

    const navContext = buildNavigationContext({
      user,
      isAdmin,
      isSuperAdmin,
      isAccountant,
      isClient,
      hasCapability,
      canManageClientConfiguration,
      canManageClientAdministration,
      canViewClientManagement,
      activeCompany,
      activeCompanyId,
      activeOrganizationId,
      companies,
      staffEntitlements,
      permitsCompanyModule,
      permitsOrganizationModule,
      entitlesCompanyModule,
      w2cCorrectionsAvailable,
      accountingHandoffAvailable,
      remittanceQueueAvailable,
      supportSession,
      taxContext,
    });

    for (const { entries } of getVisibleNavigationGroups(navContext, { includeAccountMenu: true, includeSearchOnly: true })) {
      for (const entry of entries) {
        const Icon = entry.icon;
        add({
          id: entry.id,
          label: entry.commandLabel ?? entry.label,
          description: entry.description,
          group: scopeBadge(entry.scope, activeCompany?.name, navContext.isClient),
          keywords: entry.keywords,
          formerLabel: entry.formerLabel,
          icon: <Icon className="h-4 w-4" />,
          kind: 'navigation',
          href: entry.href(navContext),
        });
      }
    }

    if (taxOnly) return { commands: items, lockedHoursNeedAsking: false };

    const shows = (id: string): boolean => items.some((item) => item.id === id);
    // Staff need time-lock rights for the client. A client manager who runs its time has them.
    const locksTime = navContext.isClient || locksTimeByRole || activeCompany?.can_lock_time === true;
    if (shows('timekeeping-review') && locksTime) {
      add({
        id: 'locked-hours',
        label: 'Open locked hours',
        description: 'Fix one locked shift, or unlock dates for everyone.',
        group: 'Help',
        keywords: [...LOCKED_HOURS_WORDS, 'time lock', 'lock dates', 'locked period'],
        icon: <LockKeyholeOpen className="h-4 w-4" />,
        kind: 'navigation',
        href: `/companies/${activeCompanyId}/timekeeping-review#${TIME_LOCK_ANCHOR}`,
      });
    }

    if (navContext.isClient) {
      if (shows('portal-payroll-files')) {
        add({
          id: 'files-reminder',
          label: 'Do we get a reminder email?',
          description: 'See if you’re emailed before payroll files are due, and ask to change it.',
          group: 'Help',
          keywords: ['reminder', 'remind me', 'email me', 'emails', 'alert', 'alerts', 'notify', 'notification', 'notifications', 'day before'],
          icon: <Mail className="h-4 w-4" />,
          kind: 'navigation',
          href: '/payroll-files',
        });
      }
      if (!messageBlocked && activeCompanyId != null) {
        add({
          id: 'same-every-payday',
          label: 'Same every payday?',
          description: `Ask ${firm} to set it up once.`,
          group: 'Help',
          keywords: ['owner pay', 'owner draw', 'repeat', 'repeating', 'recurring', 'same amount', 'every time', 'automatic', 'set up once'],
          icon: <MessageSquare className="h-4 w-4" />,
          kind: 'navigation',
          message: REPEAT_PAY_MESSAGE,
        });
      }
      add({
        id: 'missing-check',
        label: "A check didn't arrive?",
        description: 'See how someone was paid on a payday, and tell your payroll firm.',
        group: 'Help',
        keywords: ['check', 'paycheck', 'missing', 'lost', 'never came', 'not paid', 'deposit', 'direct deposit', 'bank'],
        icon: <Search className="h-4 w-4" />,
        kind: 'navigation',
        href: '/missing-check',
      });
      add({
        id: 'staff-w2s',
        label: "Where are my staff's W-2s?",
        description: 'Who prepares them, when they’re due, and where your staff see theirs.',
        group: 'Help',
        keywords: ['w-2', 'w2', 'w-2gu', 'w2gu', 'w-2s', 'w2s', 'year-end', 'year end', 'tax forms', 'wage statement', 'wage and tax statement'],
        icon: <FileSpreadsheet className="h-4 w-4" />,
        kind: 'navigation',
        href: `/reports#${STAFF_W2_ANCHOR}`,
      });
    }

    if (!navContext.isClient) {
      add({
        id: 'new-employee',
        label: 'Add Employee',
        description: 'Create a new employee or contractor record.',
        group: 'Quick actions',
        keywords: ['new employee', 'hire', 'contractor'],
        icon: <Users className="h-4 w-4" />,
        kind: 'navigation',
        href: navContext.activeCompanyId ? newEmployeePath(navContext.activeCompanyId) : '/employees/new',
      });

      add({
        id: 'quarterly-compliance',
        label: 'Quarterly Compliance Packet',
        description: 'Open Form 500, W-1, SWICA, 941, and Schedule B workflow.',
        group: 'Reports',
        keywords: ['quarterly', 'form 500', 'w1', 'swica', '941', 'schedule b'],
        icon: <ClipboardCheck className="h-4 w-4" />,
        kind: 'navigation',
        href: '/reports?report=quarterly-compliance-packet',
      });

      add({
        id: 'form-941',
        label: 'Federal Form 941 Report',
        description: 'Open the Guam-aware Federal Form 941 worksheet.',
        group: 'Reports',
        keywords: ['941', 'federal', 'tax'],
        icon: <FileSpreadsheet className="h-4 w-4" />,
        kind: 'navigation',
        href: '/reports?report=941-gu',
      });

      add({
        id: 'tax-summary',
        label: 'Tax Summary',
        description: 'Review quarterly or annual payroll tax totals.',
        group: 'Reports',
        keywords: ['tax', 'withholding', 'fica'],
        icon: <Calculator className="h-4 w-4" />,
        kind: 'navigation',
        href: '/reports?report=tax-withholding-summary',
      });
    }

    if (isAdmin && !isClient) {
      add({
        id: 'add-client',
        label: 'Add a client',
        description: 'Set up a new payroll client.',
        group: 'Quick actions',
        keywords: ['add client', 'new client', 'create client'],
        icon: <Building2 className="h-4 w-4" />,
        kind: 'navigation',
        href: addClientPath,
      });
    }

    // Same rules as the sidebar switcher: the active organization's clients, duplicate
    // names with their client number, and no test workspaces that aren't ready.
    const switchableClients = organizationClients(companies, activeOrganizationId);
    if (canSwitchCompany && switchableClients.length > 1) {
      const { clientLabel } = clientLabels(switchableClients);
      switchableClients.filter((company) => !isUnreadyTestWorkspace(company)).forEach((company) => {
        add({
          id: `company-${company.id}`,
          label: clientLabel(company),
          description: `${company.active_employees} active employees · ${company.pay_frequency}`,
          group: 'Switch client',
          keywords: ['client', 'company', 'switch', company.name],
          icon: company.id === navContext.activeCompanyId ? <Check className="h-4 w-4" /> : <Building2 className="h-4 w-4" />,
          kind: 'company',
          companyId: company.id,
        });
      });
    }

    return {
      commands: items,
      lockedHoursNeedAsking: usesTimekeeping(navContext) && !locksTime,
    };
  }, [user, isAdmin, isSuperAdmin, isAccountant, isClient, hasCapability, canManageClientConfiguration, canManageClientAdministration, canViewClientManagement, activeCompany, activeCompanyId, activeOrganizationId, companies, staffEntitlements, permitsCompanyModule, permitsOrganizationModule, entitlesCompanyModule, w2cCorrectionsAvailable, accountingHandoffAvailable, remittanceQueueAvailable, supportSession, canSwitchCompany, taxContext, taxOnly, locksTimeByRole, firm, messageBlocked]);

  const visibleCommands = useMemo(
    () => mode === 'companies' ? commands.filter((command) => command.id === 'add-client' || command.kind === 'company') : commands,
    [commands, mode]
  );

  const matchingCommands = useMemo(() => {
    const normalizedQuery = normalize(query);
    if (!normalizedQuery) {
      if (mode === 'companies') {
        return visibleCommands.slice(0, MAX_COMMAND_RESULTS);
      }
      return visibleCommands
        .map((command, index) => ({
          command,
          index,
          priority: EMPTY_QUERY_RANK.get(command.id) ?? EMPTY_QUERY_PRIORITY.length + index,
        }))
        .sort((left, right) => left.priority - right.priority || left.index - right.index)
        .map((row) => row.command)
        .slice(0, MAX_COMMAND_RESULTS);
    }

    const matched = visibleCommands
      .map((command, index) => ({ command, index, score: scoreCommand(command, normalizedQuery) }))
      .filter((row) => row.score > 0)
      .sort((left, right) => right.score - left.score || left.index - right.index);

    if (mode === 'companies') {
      return matched.map((row) => row.command).slice(0, MAX_COMMAND_RESULTS);
    }

    const companyMatches = matched.filter((row) => row.command.kind === 'company');
    if (companyMatches.length === 0) {
      return matched.map((row) => row.command).slice(0, MAX_COMMAND_RESULTS);
    }

    const navMatches = matched.filter((row) => row.command.kind !== 'company');
    const reservedCount = Math.min(RESERVED_CLIENT_SLOTS, companyMatches.length);
    const selectedNav = navMatches.slice(0, Math.max(0, MAX_COMMAND_RESULTS - reservedCount));
    const remainingSlots = Math.max(0, MAX_COMMAND_RESULTS - selectedNav.length);
    const selectedCompanies = companyMatches.slice(0, remainingSlots);
    const queryMentionsClient = normalizedQuery.includes('client') || normalizedQuery.includes('company');

    return [...selectedNav, ...selectedCompanies]
      .sort((left, right) => {
        if (right.score !== left.score) return right.score - left.score;
        if (queryMentionsClient && left.command.kind !== right.command.kind) {
          return left.command.kind === 'company' ? -1 : 1;
        }
        return left.index - right.index;
      })
      .map((row) => row.command);
  }, [mode, query, visibleCommands]);

  const filteredCommands = useMemo(
    () => (taxItems.length ? [...matchingCommands, ...taxItems] : matchingCommands),
    [matchingCommands, taxItems],
  );

  const safeSelectedIndex = filteredCommands.length === 0
    ? -1
    : Math.max(0, filteredCommands.findIndex((command) => command.id === selectedId));
  const selectedCommand = filteredCommands[safeSelectedIndex];

  useEffect(() => {
    if (!open || safeSelectedIndex < 0) return;
    commandButtonRefs.current[safeSelectedIndex]?.scrollIntoView({ block: 'nearest' });
  }, [open, safeSelectedIndex, filteredCommands]);

  // A fresh search each time it opens or changes mode. Cleared while rendering,
  // not in a timer: a timer wiped what someone typed right after Ctrl+K.
  const resetKey = open ? `${mode}:${user?.id}:${searchOrganization}` : null;
  const [lastResetKey, setLastResetKey] = useState(resetKey);
  if (resetKey !== lastResetKey) {
    setLastResetKey(resetKey);
    if (open) {
      setQuery('');
      setSelectedId(null);
    }
  } else if (open && selectedId !== (selectedCommand?.id ?? null)) {
    setSelectedId(selectedCommand?.id ?? null);
  }

  useEffect(() => {
    if (!open) return;
    const focusTimer = window.setTimeout(() => inputRef.current?.focus(), 0);
    return () => window.clearTimeout(focusTimer);
  }, [mode, open]);

  const runCommand = (command: CommandItem) => {
    onOpenChange(false);

    if (command.kind === 'company' && command.companyId) {
      if (command.companyId === activeCompanyId) return;

      const redirect = getCompanySwitchRedirect(location.pathname, command.companyId, location.search);
      if (switchCompany(command.companyId) === false) return;

      if (redirect) {
        navigate(redirect.to, {
          state: { companySwitchNotice: redirect.notice },
        });
      }
      return;
    }

    if (command.message) {
      const scope = messageDraftScope(user?.id, activeCompanyId);
      navigate('/messages?compose=1', { state: offerDraft(`${scope}:new`, command.message) });
      return;
    }
    if (command.href) navigate(command.href);
  };

  if (!open || typeof document === 'undefined') return null;

  const isCompanyMode = mode === 'companies';
  const findLabel = isClient || taxOnly && !taxSearchAllowed ? 'Find a page' : 'Find a page or client';
  // For everyone, with Tax access or not: a tax number never goes in a web address.
  const taxNumber = !isCompanyMode && hasTaxNumber(typed);
  const emptyTitle = isCompanyMode ? 'No matching clients' : taxNumber ? NO_TAX_NUMBERS : 'Nothing matches';
  const emptyDescription = isCompanyMode
    ? 'Try searching by client or company name.'
    : taxNumber ? ''
    : taxSearchAllowed ? 'Try a page, a client name, a phone number, or a letter number.'
      : taxOnly ? 'Try a different page name.'
        : isClient ? 'Try another word, like payroll, W-2, or deadline.'
          : 'Find looks for pages and clients, not people. Try another word, like payroll, printer, W-2, or a client name.';
  // Find never searches people. Staff looking for one go to the client's Employees list, searched for what they typed.
  const employeeSearchPath = !isCompanyMode && !isClient && !taxOnly && activeCompanyId && typed && !taxNumber
    ? employeesPath(activeCompanyId, new URLSearchParams({ search: typed }).toString())
    : null;
  const normalizedQuery = normalize(query);
  // Time lock leaves search for someone without the right, so say who to ask instead of finding nothing.
  const lockedHoursAnswer = !isCompanyMode && lockedHoursNeedAsking && ASKS_ABOUT_LOCKED_HOURS.test(normalizedQuery);

  return createPortal(
    <div className="fixed inset-0 z-[140] overflow-hidden" role="dialog" aria-modal="true" aria-label={isCompanyMode ? 'Switch client' : findLabel}>
      <button
        type="button"
        aria-label="Close search"
        className="absolute inset-0 bg-neutral-950/35 backdrop-blur-[2px]"
        onClick={() => onOpenChange(false)}
      />
      <div className="pointer-events-none absolute inset-x-3 top-12 mx-auto max-w-2xl sm:top-20">
        <div className="pointer-events-auto overflow-hidden rounded-3xl border border-white/80 bg-white shadow-2xl shadow-neutral-950/20 ring-1 ring-neutral-950/5">
          <div className="border-b border-neutral-200/80 bg-gradient-to-r from-neutral-50 to-white px-4 py-3">
            <div className="flex items-center gap-3">
              <Search className="h-5 w-5 shrink-0 text-neutral-400" />
              <input
                ref={inputRef}
                value={query}
                onChange={(event) => {
                  setQuery(event.target.value);
                  setSelectedId(null);
                }}
                onKeyDown={(event) => {
                  if ((event.metaKey || event.ctrlKey) && (event.key.toLowerCase() === 'k' || event.code === 'KeyK')) {
                    event.preventDefault();
                    if (!event.altKey || !taxOnly) onModeChange?.(event.altKey ? 'companies' : 'all');
                    return;
                  }
                  if (event.key === 'Escape') {
                    event.preventDefault();
                    onOpenChange(false);
                    return;
                  }
                  if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
                    event.preventDefault();
                    const nextIndex = safeSelectedIndex + (event.key === 'ArrowDown' ? 1 : -1);
                    const nextCommand = filteredCommands[nextIndex];
                    if (nextCommand) setSelectedId(nextCommand.id);
                    return;
                  }
                  if (event.key === 'Enter' && selectedCommand) {
                    event.preventDefault();
                    runCommand(selectedCommand);
                  }
                }}
                aria-label={isCompanyMode ? 'Search clients' : findLabel}
                placeholder={isCompanyMode ? 'Search clients…' : taxSearchAllowed ? 'Page, name, phone, or letter number' : isClient || taxOnly ? 'Find a page…' : 'Type a page, a client, or a word like “printer”'}
                className="h-10 min-w-0 flex-1 bg-transparent text-base font-medium text-neutral-950 outline-none placeholder:text-neutral-400"
              />
              <div className="hidden items-center gap-1 rounded-lg border border-neutral-200 bg-white px-2 py-1 text-xs font-semibold text-neutral-600 sm:flex">
                {platformShortcut(isCompanyMode ? 'Option K' : 'K')}
              </div>
              <button
                type="button"
                className="inline-flex size-11 shrink-0 items-center justify-center rounded-full text-neutral-400 transition hover:bg-neutral-100 hover:text-neutral-700"
                onClick={() => onOpenChange(false)}
                aria-label="Close search"
              >
                <X className="h-4 w-4" />
              </button>
            </div>
          </div>

          <div className="max-h-[min(68dvh,34rem)] overflow-y-auto p-2">
            {lockedHoursAnswer && (
              <p role="status" className="px-3 py-3 text-sm text-neutral-800">
                Only people with time-lock rights can open locked hours. Ask an organization admin.
              </p>
            )}
            {filteredCommands.length === 0 && lockedHoursAnswer ? null : filteredCommands.length === 0 && !taxFind.searching ? (
              <div className="px-5 py-12 text-center">
                <p className="text-sm font-semibold text-neutral-900">{emptyTitle}</p>
                {emptyDescription && <p className="mt-1 text-sm text-neutral-500">{emptyDescription}</p>}
                {employeeSearchPath && (
                  <button
                    type="button"
                    onClick={() => { onOpenChange(false); navigate(employeeSearchPath); }}
                    className="mt-4 inline-flex min-h-11 max-w-full items-center justify-center rounded-full border border-neutral-300 bg-white px-4 py-2 text-sm font-semibold text-neutral-800 transition hover:border-primary-300 hover:text-primary-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300"
                  >
                    <span className="truncate">Search Employees for “{typed}”</span>
                  </button>
                )}
              </div>
            ) : (
              <div className="space-y-1">
                {filteredCommands.map((command, index) => (
                  <button
                    type="button"
                    key={command.id}
                    ref={(element) => {
                      commandButtonRefs.current[index] = element;
                    }}
                    onClick={() => runCommand(command)}
                    onMouseEnter={() => setSelectedId(command.id)}
                    className={cn(
                      'flex w-full items-center gap-3 rounded-2xl px-3 py-3 text-left transition',
                      index === safeSelectedIndex ? 'bg-primary-50 text-primary-950 ring-1 ring-primary-100' : 'text-neutral-800 hover:bg-neutral-50'
                    )}
                  >
                    <span className={cn(
                      'flex h-9 w-9 shrink-0 items-center justify-center rounded-xl border',
                      index === safeSelectedIndex ? 'border-primary-200 bg-white text-primary-700' : 'border-neutral-200 bg-neutral-50 text-neutral-500'
                    )}>
                      {command.icon}
                    </span>
                    <span className="min-w-0 flex-1">
                      <span className="flex items-center gap-2">
                        <span className="truncate text-sm font-semibold">{command.label}</span>{' '}
                        <span className="shrink-0 rounded-full bg-white/80 px-2 py-0.5 text-xs font-bold text-neutral-600 ring-1 ring-neutral-200/80">
                          {command.group}
                        </span>
                      </span>{' '}
                      <span className="mt-0.5 block truncate text-xs text-neutral-600">
                        {showsFormerLabel(command, normalizedQuery) ? `Used to be called “${command.formerLabel}”. ` : ''}{command.description}
                      </span>
                    </span>
                  </button>
                ))}
              </div>
            )}
            {taxFind.searching && (
              <p role="status" className="px-3 py-2 text-sm text-neutral-600">Searching Tax Practice…</p>
            )}
            {taxNumber && !taxFind.searching && filteredCommands.length > 0 && (
              <p role="status" className="px-3 py-2 text-sm text-neutral-600">{NO_TAX_NUMBERS}</p>
            )}
            {taxAnswer?.failed && (
              <p role="status" className="px-3 py-2 text-sm text-neutral-600">Tax search couldn’t load.</p>
            )}
          </div>
        </div>
      </div>
    </div>,
    document.body
  );
}
