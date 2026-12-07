import { createPortal } from 'react-dom';
import { useEffect, useMemo, useRef, useState, type ReactNode } from 'react';
import { useLocation, useNavigate } from 'react-router';
import {
  Activity,
  ArchiveRestore,
  Bell,
  Building2,
  Calculator,
  CalendarDays,
  Check,
  ClipboardCheck,
  ClipboardList,
  FileBarChart2,
  FileSpreadsheet,
  FolderOpen,
  HandCoins,
  LayoutDashboard,
  Link2,
  ListChecks,
  Mail,
  Package,
  Printer,
  ReceiptText,
  Route,
  ScanLine,
  Search,
  ShieldCheck,
  SlidersHorizontal,
  UserCog,
  MailCheck,
  Users,
  WalletCards,
  X,
} from 'lucide-react';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useEntitlements } from '@/hooks/useEntitlements';
import { getCompanySwitchRedirect } from '@/lib/company-switching';
import { platformShortcut } from '@/lib/keyboard-shortcuts';
import { FIRM_CHECKLISTS_TAB, FIRM_DEFAULTS_TAB, ORGANIZATION_PACKAGE_PATH, companyCloseoutChecklistPath, companyPackagePath, organizationPackagePath, employeeAppRolloutPath, employeeAppSettingsPath, employeeAppStatusPath, employeeAppSwitchPath, employeeContactDetailsPath, employeesPath, newEmployeePath, payrollGoLivePath, payRunsPath } from '@/lib/routes';
import { cn } from '@/lib/utils';

type CommandPaletteMode = 'all' | 'companies';

interface CommandPaletteProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  mode?: CommandPaletteMode;
  onModeChange?: (mode: CommandPaletteMode) => void;
}

type CommandKind = 'navigation' | 'company';

interface CommandItem {
  id: string;
  label: string;
  description: string;
  group: string;
  keywords: string[];
  icon: ReactNode;
  kind: CommandKind;
  href?: string;
  companyId?: number;
}

function normalize(value: string) {
  return value.trim().toLowerCase();
}

function scoreCommand(command: CommandItem, query: string) {
  if (!query) return 1;

  const haystack = [command.label, command.description, command.group, ...command.keywords]
    .join(' ')
    .toLowerCase();
  const label = command.label.toLowerCase();

  if (label === query) return 100;
  if (label.startsWith(query)) return 80;
  if (haystack.includes(query)) return 50;

  const terms = query.split(/\s+/).filter(Boolean);
  return terms.every((term) => haystack.includes(term)) ? 25 : 0;
}

export function CommandPalette({ open, onOpenChange, mode = 'all', onModeChange }: CommandPaletteProps) {
  const navigate = useNavigate();
  const location = useLocation();
  const canManageClientAdministration = useSelectedCompanyCapability('manage_client_administration');
  const canManageClientConfiguration = useSelectedCompanyCapability('manage_client_configuration');
  const { isAdmin, isSuperAdmin, isAccountant, isClient, hasCapability } = useAuth();
  const { companies, activeCompany, activeOrganizationId, canSwitchCompany, switchCompany } = useCompany();
  const activeCompanyId = activeCompany?.id;
  // Same /auth/me rules as the sidebar: shortcuts leave only when an enforced plan lacks the module.
  const { staff: staffEntitlements, permitsCompanyModule, permitsOrganizationModule } = useEntitlements();
  const portalsAllowed = permitsCompanyModule('company.portals_and_hr', activeCompanyId);
  const firmOperationsAllowed = permitsOrganizationModule('org.firm_ops', activeOrganizationId);
  const showCompanyPackage = !isClient && Boolean(staffEntitlements) && Boolean(activeCompanyId);
  const [query, setQuery] = useState('');
  const [selectedIndex, setSelectedIndex] = useState(0);
  const inputRef = useRef<HTMLInputElement>(null);
  const commandButtonRefs = useRef<Array<HTMLButtonElement | null>>([]);

  const commands = useMemo<CommandItem[]>(() => {
    const items: CommandItem[] = [];
    const add = (command: CommandItem) => items.push(command);

    add({
      id: 'go-dashboard',
      label: isClient ? 'Dashboard' : 'Home',
      description: 'Open the main workspace overview.',
      group: 'Sidebar',
      keywords: ['home', 'overview', 'app'],
      icon: <LayoutDashboard className="h-4 w-4" />,
      kind: 'navigation',
      href: '/app',
    });

    add({
      id: 'go-employees',
      label: 'Employees',
      description: 'Manage employee profiles, rates, and payroll setup.',
      group: 'Sidebar',
      keywords: ['workers', 'staff', 'employee list'],
      icon: <Users className="h-4 w-4" />,
      kind: 'navigation',
      href: activeCompanyId ? employeesPath(activeCompanyId) : '/employees',
    });

    add({
      id: 'go-contact-details',
      label: 'Contact Details',
      description: 'Update employee emails, mobile numbers, and mailing addresses in one place.',
      group: 'Sidebar',
      keywords: ['email', 'phone', 'mobile', 'address', 'contacts', 'shared inbox'],
      icon: <Mail className="h-4 w-4" />,
      kind: 'navigation',
      href: activeCompanyId ? employeeContactDetailsPath(activeCompanyId) : '/contact-details',
    });

    add({
      id: 'go-departments',
      label: 'Departments',
      description: 'Manage department lists for payroll grouping.',
      group: 'Sidebar',
      keywords: ['teams', 'groups'],
      icon: <Building2 className="h-4 w-4" />,
      kind: 'navigation',
      href: '/departments',
    });

    add({
      id: 'go-pay-periods',
      label: 'Pay Periods',
      description: 'Review, calculate, approve, and commit payroll runs.',
      group: 'Sidebar',
      keywords: ['payroll', 'run payroll', 'periods'],
      icon: <CalendarDays className="h-4 w-4" />,
      kind: 'navigation',
      href: activeCompanyId ? payRunsPath(activeCompanyId) : '/pay-periods',
    });

    if (!isClient) {
      const staffShortcuts = [
        ['Client Inbox', '/app/client-inbox'],
        ['Year-End Filing', '/year-end'],
      ];
      if (activeCompanyId && portalsAllowed) {
        staffShortcuts.push(
          ['Employee app rollout', employeeAppRolloutPath(activeCompanyId)],
          ['Employee app status', employeeAppStatusPath(activeCompanyId)],
        );
        if (canManageClientAdministration) {
          staffShortcuts.push(['Employee app branding & help', employeeAppSettingsPath(activeCompanyId)]);
        }
        if (hasCapability('manage_employee_app_switch')) {
          staffShortcuts.push(['Employee app switch', employeeAppSwitchPath(activeCompanyId)]);
        }
      }
      for (const [label, href] of staffShortcuts) {
        add({ id: href, label, href, group: 'Sidebar', kind: 'navigation',
          description: '', keywords: [], icon: <ClipboardList className="h-4 w-4" /> });
      }

      add({
        id: 'go-checks-payments',
        label: 'Checks & Payments',
        description: 'Manage standalone checks, tax deposits, and payment records.',
        group: 'Sidebar',
        keywords: ['checks', 'payments', 'deposits'],
        icon: <WalletCards className="h-4 w-4" />,
        kind: 'navigation',
        href: '/checks-payments',
      });
    }

    add({
      id: 'go-reports',
      label: 'Reports',
      description: 'Open the reports center.',
      group: 'Sidebar',
      keywords: ['reports', 'exports', 'reports center'],
      icon: <FileBarChart2 className="h-4 w-4" />,
      kind: 'navigation',
      href: '/reports',
    });

    if (!isClient) {
      add({
        id: 'employee-loans',
        label: 'Employee Loans',
        description: 'Manage employee installment loan balances and payments.',
        group: 'Sidebar',
        keywords: ['loans', 'deductions'],
        icon: <HandCoins className="h-4 w-4" />,
        kind: 'navigation',
        href: '/employee-loans',
      });

      add({
        id: 'timecard-ocr',
        label: 'Timecard OCR',
        description: 'Import and review scanned timecards.',
        group: 'Tools',
        keywords: ['timecards', 'ocr', 'scan'],
        icon: <ScanLine className="h-4 w-4" />,
        kind: 'navigation',
        href: '/tools/timecard-ocr',
      });

      if (firmOperationsAllowed) add({
        id: 'transmittals',
        label: 'Transmittal Builder',
        description: 'Build pay-period or standalone transmittals with preserved versions.',
        group: 'Tools',
        keywords: ['transmittal', 'documents'],
        icon: <ClipboardCheck className="h-4 w-4" />,
        kind: 'navigation',
        href: '/tools/transmittals',
      });

      if (activeCompany?.historical_payroll_enabled) {
        add({
          id: 'data-migration',
          label: 'Data Migration',
          description: 'Import, reconcile, and lock source payroll records.',
          group: 'Tools',
          keywords: ['quickbooks', 'historical payroll', 'migration', 'import'],
          icon: <ArchiveRestore className="h-4 w-4" />,
          kind: 'navigation',
          href: '/historical-payroll',
        });
        if (activeCompanyId) {
          add({
            id: 'payroll-go-live',
            label: 'Payroll Go-live',
            description: 'Transfer reviewed setup, reconcile parallel runs, and approve launch.',
            group: 'Tools',
            keywords: ['quickbooks', 'parallel payroll', 'cutover', 'migration'],
            icon: <Route className="h-4 w-4" />,
            kind: 'navigation',
            href: payrollGoLivePath(activeCompanyId),
          });
        }
      }

      if (isAdmin && firmOperationsAllowed) {
        add({
          id: 'invoice-center',
          label: 'Invoice Center',
          description: 'Create, import, and track customer invoices and receivables.',
          group: 'Tools',
          keywords: ['invoice', 'billing', 'receivables', 'payments'],
          icon: <ReceiptText className="h-4 w-4" />,
          kind: 'navigation',
          href: '/tools/invoices',
        });
      }

      if (hasCapability('use_printer_profiles')) {
        add({
          id: 'check-settings',
          label: 'My Printer & Checks',
          description: 'Choose your printer profile and calibrate check alignment.',
          group: 'Settings',
          keywords: ['printer', 'checks', 'layout', 'calibration'],
          icon: <Printer className="h-4 w-4" />,
          kind: 'navigation',
          href: '/check-settings',
        });
      }

      if (canManageClientConfiguration) {
        add({
          id: 'pay-schedule-settings',
          label: 'Pay Schedule',
          description: 'Confirm payroll cadence and the legal overtime workweek.',
          group: 'Settings',
          keywords: ['pay schedule', 'workweek', 'frequency', 'pay date'],
          icon: <CalendarDays className="h-4 w-4" />,
          kind: 'navigation',
          href: '/pay-schedule-settings',
        });

        add({
          id: 'payroll-reminders',
          label: 'Payroll Reminders',
          description: 'Configure payroll reminder recipients and timing.',
          group: 'Settings',
          keywords: ['reminders', 'notifications', 'email'],
          icon: <Bell className="h-4 w-4" />,
          kind: 'navigation',
          href: '/payroll-reminders',
        });
      }

      if (showCompanyPackage && activeCompanyId) {
        add({
          id: 'company-package',
          label: 'Company package',
          description: 'See the plan, add-ons, who pays, and whether the plan is enforced.',
          group: 'Settings',
          keywords: ['plan', 'package', 'add-ons', 'modules', 'tier', 'entitlements'],
          icon: <Package className="h-4 w-4" />,
          kind: 'navigation',
          href: companyPackagePath(activeCompanyId),
        });
      }

      if (canManageClientConfiguration && activeCompanyId) {
        add({
          id: 'company-closeout-checklist',
          label: 'Close-out checklist',
          description: 'This client’s pay-run close-out items: firm items, its changes to them, and its own.',
          group: 'Settings',
          keywords: ['close-out checklist', 'closeout', 'checklist', 'custom checklist', 'checklist overrides', 'fulfillment', 'eftps', 'remittance'],
          icon: <ListChecks className="h-4 w-4" />,
          kind: 'navigation',
          href: companyCloseoutChecklistPath(activeCompanyId),
        });
      }

      if (hasCapability('manage_payroll_fields')) {
        add({
          id: 'payroll-fields',
          label: 'Payroll Fields',
          description: 'Manage reusable client-wide additions, deductions, and employer contributions.',
          group: 'Settings',
          keywords: ['payroll fields', 'deductions', 'additions', 'employer contributions', '401k', 'rent', 'benefits'],
          icon: <SlidersHorizontal className="h-4 w-4" />,
          kind: 'navigation',
          href: '/payroll-fields',
        });
      }

      if (isAdmin) {
        add({
          id: 'time-tracking-sources',
          label: 'Time Tracking Sources',
          description: 'Configure external time tracking import sources.',
          group: 'Settings',
          keywords: ['time tracking', 'integrations'],
          icon: <Link2 className="h-4 w-4" />,
          kind: 'navigation',
          href: '/time-tracking-sources',
        });
      }

      add({
        id: 'client-messages-admin',
        label: 'Client Messages',
        description: 'Conversations and file requests with the selected client.',
        group: 'Client Portal',
        keywords: ['messages', 'portal', 'file request', 'missing file'],
        icon: <FolderOpen className="h-4 w-4" />,
        kind: 'navigation',
        href: '/settings/client-messages',
      });
      add({
        id: 'client-documents-admin',
        label: 'Client Documents',
        description: 'Review documents uploaded through the client portal.',
        group: 'Client Portal',
        keywords: ['documents', 'portal', 'uploads'],
        icon: <FolderOpen className="h-4 w-4" />,
        kind: 'navigation',
        href: '/settings/client-documents',
      });

      if (activeCompanyId && hasCapability('start_view_as')) {
        add({
          id: 'sign-in-as',
          label: 'Sign in as',
          description: 'View the client portal as a client user without signing out.',
          group: 'Client Portal',
          keywords: ['view as', 'sign in as', 'impersonate', 'client portal', 'preview client', 'portal'],
          icon: <ShieldCheck className="h-4 w-4" />,
          kind: 'navigation',
          href: '/app/sign-in-as',
        });
      }
    } else {
      add({
        id: 'client-documents',
        label: 'Documents',
        description: 'View and upload payroll documents.',
        group: 'Client Portal',
        keywords: ['client documents', 'uploads'],
        icon: <FolderOpen className="h-4 w-4" />,
        kind: 'navigation',
        href: '/documents',
      });
    }

    if (isSuperAdmin) {
      add({
        id: 'organizations',
        label: 'Organizations',
        description: 'Manage organization-level settings and accounts.',
        group: 'Administration',
        keywords: ['orgs', 'platform'],
        icon: <Building2 className="h-4 w-4" />,
        kind: 'navigation',
        href: '/settings/organizations',
      });
    }

    if (hasCapability('manage_organization_modules')) {
      add({
        id: 'organization-package',
        label: 'Organization package',
        description: 'Firm modules, client and staff limits, managed companies, and organization switches.',
        group: 'Administration',
        keywords: ['organization', 'firm', 'package', 'limits', 'seats', 'seasonal', 'switches', 'firm operations', 'tax practice', 'firm defaults'],
        icon: <Package className="h-4 w-4" />,
        kind: 'navigation',
        href: ORGANIZATION_PACKAGE_PATH,
      });
      add({
        id: 'firm-configuration-defaults',
        label: 'Firm configuration defaults',
        description: 'Tip, overtime and portal defaults every inheriting client follows, with Guam effective dates.',
        group: 'Administration',
        keywords: ['firm configuration defaults', 'firm defaults', 'organization defaults', 'tips default', 'overtime', 'workweek alignment', 'former employee access', 'sensitive documents'],
        icon: <SlidersHorizontal className="h-4 w-4" />,
        kind: 'navigation',
        href: organizationPackagePath(FIRM_DEFAULTS_TAB),
      });
      add({
        id: 'firm-closeout-checklists',
        label: 'Firm close-out checklists',
        description: 'Core close-out steps and the firm’s custom checklist items for every committed pay run.',
        group: 'Administration',
        keywords: ['close-out checklists', 'closeout checklist', 'checklist defaults', 'fulfillment steps', 'firm checklist', 'eftps'],
        icon: <ListChecks className="h-4 w-4" />,
        kind: 'navigation',
        href: organizationPackagePath(FIRM_CHECKLISTS_TAB),
      });
    }

    if (isAdmin) {
      add({
        id: 'clients',
        label: 'Client Management',
        description: 'Manage company/client records.',
        group: 'Administration',
        keywords: ['clients', 'companies'],
        icon: <Building2 className="h-4 w-4" />,
        kind: 'navigation',
        href: '/settings/clients',
      });

      add({
        id: 'tax-config',
        label: 'Tax Configuration',
        description: 'Review tax tables and payroll tax configuration.',
        group: 'Administration',
        keywords: ['tax config', 'rates'],
        icon: <SlidersHorizontal className="h-4 w-4" />,
        kind: 'navigation',
        href: '/settings/tax-config',
      });

      add({
        id: 'users',
        label: 'User Management',
        description: 'Invite and manage staff and client users.',
        group: 'Administration',
        keywords: ['users', 'permissions', 'invites'],
        icon: <UserCog className="h-4 w-4" />,
        kind: 'navigation',
        href: '/settings/users',
      });

      if (companies.some((company) => company.demo)) add({
        id: 'demo-access',
        label: 'Demo access',
        description: 'Choose who can sign in to a demo company and get its emails.',
        group: 'Administration',
        keywords: ['demo', 'allow list', 'approved emails', 'invites'],
        icon: <MailCheck className="h-4 w-4" />,
        kind: 'navigation',
        href: '/settings/demo-access',
      });

      add({
        id: 'live-activity',
        label: 'Live Activity',
        description: 'See who is online, work in progress, and whether it is safe to deploy.',
        group: 'Administration',
        keywords: ['online', 'presence', 'deploy', 'safe', 'activity', 'jobs', 'analytics'],
        icon: <Activity className="h-4 w-4" />,
        kind: 'navigation',
        href: '/settings/activity',
      });
    }

    if (isAdmin || isAccountant) {
      add({
        id: 'audit-logs',
        label: 'Activity History',
        description: isAdmin
          ? 'Review organization activity and security events.'
          : 'Review activity for the selected client.',
        group: 'Administration',
        keywords: ['audit', 'logs', 'history', 'activity'],
        icon: <ClipboardList className="h-4 w-4" />,
        kind: 'navigation',
        href: '/settings/audit-logs',
      });
    }

    if (!isClient) {
      add({
        id: 'new-employee',
        label: 'Add Employee',
        description: 'Create a new employee or contractor record.',
        group: 'Quick actions',
        keywords: ['new employee', 'hire', 'contractor'],
        icon: <Users className="h-4 w-4" />,
        kind: 'navigation',
        href: activeCompanyId ? newEmployeePath(activeCompanyId) : '/employees/new',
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

    if (canSwitchCompany && companies.length > 1) {
      companies.forEach((company) => {
        add({
          id: `company-${company.id}`,
          label: company.name,
          description: `${company.active_employees} active employees · ${company.pay_frequency}`,
          group: 'Switch client',
          keywords: ['client', 'company', 'switch', company.name],
          icon: company.id === activeCompanyId ? <Check className="h-4 w-4" /> : <Building2 className="h-4 w-4" />,
          kind: 'company',
          companyId: company.id,
        });
      });
    }

    return items;
  }, [activeCompany, activeCompanyId, canSwitchCompany, companies, hasCapability, isAccountant, isAdmin, isClient, canManageClientAdministration, canManageClientConfiguration, isSuperAdmin, portalsAllowed, firmOperationsAllowed, showCompanyPackage]);

  const visibleCommands = useMemo(
    () => mode === 'companies' ? commands.filter((command) => command.kind === 'company') : commands,
    [commands, mode]
  );

  const filteredCommands = useMemo(() => {
    const normalizedQuery = normalize(query);
    return visibleCommands
      .map((command, index) => ({ command, index, score: scoreCommand(command, normalizedQuery) }))
      .filter((row) => row.score > 0)
      .sort((left, right) => right.score - left.score || left.index - right.index)
      .map((row) => row.command)
      .slice(0, 12);
  }, [query, visibleCommands]);

  const safeSelectedIndex = filteredCommands.length === 0
    ? -1
    : Math.min(selectedIndex, filteredCommands.length - 1);

  useEffect(() => {
    if (!open || safeSelectedIndex < 0) return;
    commandButtonRefs.current[safeSelectedIndex]?.scrollIntoView({ block: 'nearest' });
  }, [open, safeSelectedIndex, filteredCommands]);

  useEffect(() => {
    if (!open) return;
    const focusTimer = window.setTimeout(() => {
      setQuery('');
      setSelectedIndex(0);
      inputRef.current?.focus();
    }, 0);
    return () => window.clearTimeout(focusTimer);
  }, [mode, open]);

  useEffect(() => {
    if (!open) return;
    const previous = document.body.style.overflow;
    document.body.style.overflow = 'hidden';
    return () => {
      document.body.style.overflow = previous;
    };
  }, [open]);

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

    if (command.href) navigate(command.href);
  };

  if (!open || typeof document === 'undefined') return null;

  const isCompanyMode = mode === 'companies';
  const emptyTitle = isCompanyMode ? 'No matching clients' : 'No matching commands';
  const emptyDescription = isCompanyMode
    ? 'Try searching by client or company name.'
    : 'Try searching for payroll, reports, employees, or a client name.';

  return createPortal(
    <div className="fixed inset-0 z-[140] overflow-hidden" role="dialog" aria-modal="true" aria-label={isCompanyMode ? 'Switch client' : 'Command palette'}>
      <button
        type="button"
        aria-label="Close command palette"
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
                  setSelectedIndex(0);
                }}
                onKeyDown={(event) => {
                  if ((event.metaKey || event.ctrlKey) && (event.key.toLowerCase() === 'k' || event.code === 'KeyK')) {
                    event.preventDefault();
                    onModeChange?.(event.altKey ? 'companies' : 'all');
                    return;
                  }
                  if (event.key === 'Escape') {
                    event.preventDefault();
                    onOpenChange(false);
                    return;
                  }
                  if (event.key === 'ArrowDown') {
                    event.preventDefault();
                    setSelectedIndex((index) => Math.min(index + 1, Math.max(filteredCommands.length - 1, 0)));
                    return;
                  }
                  if (event.key === 'ArrowUp') {
                    event.preventDefault();
                    setSelectedIndex((index) => Math.max(index - 1, 0));
                    return;
                  }
                  if (event.key === 'Enter' && safeSelectedIndex >= 0) {
                    event.preventDefault();
                    runCommand(filteredCommands[safeSelectedIndex]);
                  }
                }}
                placeholder={isCompanyMode ? 'Search clients...' : 'Search sidebar pages, reports, actions, or clients...'}
                className="h-10 flex-1 bg-transparent text-base font-medium text-neutral-950 outline-none placeholder:text-neutral-400"
              />
              <div className="hidden items-center gap-1 rounded-lg border border-neutral-200 bg-white px-2 py-1 text-xs font-semibold text-neutral-600 sm:flex">
                {platformShortcut(isCompanyMode ? 'Option K' : 'K')}
              </div>
              <button
                type="button"
                className="rounded-full p-2 text-neutral-400 transition hover:bg-neutral-100 hover:text-neutral-700"
                onClick={() => onOpenChange(false)}
                aria-label="Close command palette"
              >
                <X className="h-4 w-4" />
              </button>
            </div>
          </div>

          <div className="max-h-[min(68vh,34rem)] overflow-y-auto p-2">
            {filteredCommands.length === 0 ? (
              <div className="px-5 py-12 text-center">
                <p className="text-sm font-semibold text-neutral-900">{emptyTitle}</p>
                <p className="mt-1 text-sm text-neutral-500">{emptyDescription}</p>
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
                    onMouseEnter={() => setSelectedIndex(index)}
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
                        <span className="truncate text-sm font-semibold">{command.label}</span>
                        <span className="rounded-full bg-white/80 px-2 py-0.5 text-xs font-bold text-neutral-600 ring-1 ring-neutral-200/80">
                          {command.group}
                        </span>
                      </span>
                      <span className="mt-0.5 block truncate text-xs text-neutral-600">{command.description}</span>
                    </span>
                  </button>
                ))}
              </div>
            )}
          </div>
        </div>
      </div>
    </div>,
    document.body
  );
}
