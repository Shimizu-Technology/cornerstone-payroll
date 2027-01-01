import { useState, useRef, useEffect, useId, useLayoutEffect } from 'react';
import { Link, useLocation, useNavigate } from 'react-router';
import { useCompany } from '@/contexts/CompanyContext';
import { DemoBadge } from '@/components/ui/demo-badge';
import { canWriteCompany } from '@/lib/company-write-access';
import { getCompanySwitchRedirect } from '@/lib/company-switching';
import { addClientPath } from '@/lib/routes';
import { platformShortcut } from '@/lib/keyboard-shortcuts';
import { clientLabels, isTestWorkspace, isUnreadyTestWorkspace, organizationClients } from '@/lib/client-switch-labels';

const TALLEST_PANEL = 364;
/** Room for the search box and about two clients. */
const COMFORTABLE_PANEL = 264;

interface CompanySwitcherProps {
  isClient?: boolean;
  canAddClient?: boolean;
  compact?: boolean;
  /** Closes the phone menu when a link in here opens a page. */
  onNavigate?: () => void;
}

export function CompanySwitcher({ isClient = false, canAddClient = false, compact = false, onNavigate }: CompanySwitcherProps) {
  const { companies, activeCompany, activeOrganizationId, canSwitchCompany, switchCompany } = useCompany();
  const location = useLocation();
  const navigate = useNavigate();
  const [isOpen, setIsOpen] = useState(false);
  const [query, setQuery] = useState('');
  const dropdownRef = useRef<HTMLDivElement>(null);
  const triggerRef = useRef<HTMLButtonElement>(null);
  const panelRef = useRef<HTMLDivElement>(null);
  const dropdownId = useId();
  const searchId = useId();
  const organizationCompanies = organizationClients(companies, activeOrganizationId);
  const showSearch = !isClient || organizationCompanies.length >= 8;
  const searchLabel = isClient ? 'Search your companies' : 'Search clients';
  const listLabel = isClient ? 'Your companies' : 'Payroll clients';
  const switchLabel = compact ? 'Payroll client' : isClient ? `Your companies (${organizationCompanies.length})` : 'Working on';
  const normalizedQuery = query.trim().toLowerCase();
  const matchingCompanies = normalizedQuery
    ? organizationCompanies.filter(company => company.name.toLowerCase().includes(normalizedQuery))
    : organizationCompanies;
  const productionCompanies = matchingCompanies.filter(company => !isTestWorkspace(company));
  const testWorkspaces = matchingCompanies.filter(isTestWorkspace);
  const { hasDuplicateName, clientLabel } = clientLabels(organizationCompanies);
  const activeLabel = activeCompany ? clientLabel(activeCompany) : null;

  useEffect(() => {
    function handleClickOutside(event: MouseEvent) {
      if (dropdownRef.current && !dropdownRef.current.contains(event.target as Node)) {
        setIsOpen(false);
      }
    }
    document.addEventListener('click', handleClickOutside);
    return () => document.removeEventListener('click', handleClickOutside);
  }, []);

  // The open panel lives inside the scrolling menu, which cuts off whatever runs
  // past its bottom edge. Fit the panel to the room there so the last client can
  // always be reached, moving the switcher to the top of the menu when it's tight.
  // A search that empties the list can shrink the menu and move it back, so fit
  // again as the search changes; while the menu scrolls, only the height follows.
  useLayoutEffect(() => {
    const panel = panelRef.current;
    const menu = panel?.closest('nav');
    if (!isOpen || !panel || !menu) return;
    const roomBelow = (): number => menu.getBoundingClientRect().bottom - panel.getBoundingClientRect().top - 8;
    const setHeight = (): void => { panel.style.maxHeight = `${Math.min(TALLEST_PANEL, Math.max(96, roomBelow()))}px`; };
    const fitPanel = (): void => {
      panel.style.maxHeight = `${TALLEST_PANEL}px`;
      const switcher = dropdownRef.current;
      if (switcher && roomBelow() < Math.min(COMFORTABLE_PANEL, panel.scrollHeight)) {
        menu.scrollTop += Math.max(0, switcher.getBoundingClientRect().top - menu.getBoundingClientRect().top);
      }
      setHeight();
    };
    fitPanel();
    window.addEventListener('resize', fitPanel);
    menu.addEventListener('scroll', setHeight, { passive: true });
    return () => {
      window.removeEventListener('resize', fitPanel);
      menu.removeEventListener('scroll', setHeight);
    };
  }, [isOpen, normalizedQuery]);

  useLayoutEffect(() => {
    if (!isOpen || showSearch) return;
    const firstCompany = panelRef.current?.querySelector<HTMLButtonElement>('button:not(:disabled)');
    (firstCompany ?? panelRef.current)?.focus({ preventScroll: true });
  }, [isOpen, showSearch]);

  const toggleOpen = (): void => {
    setQuery('');
    setIsOpen(!isOpen);
  };

  const handleCompanySelect = (companyId: number): void => {
    setIsOpen(false);
    if (isClient) triggerRef.current?.focus({ preventScroll: true });

    if (companyId === activeCompany?.id) {
      return;
    }

    const redirect = getCompanySwitchRedirect(location.pathname, companyId, location.search);

    if (switchCompany(companyId) === false) return;

    if (redirect) {
      navigate(redirect.to, {
        state: { companySwitchNotice: redirect.notice },
      });
    }
  };

  const closeFromKeyboard = (event: React.KeyboardEvent): void => {
    if (event.key !== 'Escape') return;
    event.preventDefault();
    event.stopPropagation();
    setIsOpen(false);
    triggerRef.current?.focus();
  };

  const compactLabel = (
    <span className="flex min-w-0 items-baseline gap-1.5 text-sm">
      <span className="shrink-0 text-xs font-semibold text-amber-800">Payroll client</span>
      <span className="truncate font-semibold text-neutral-950">{activeLabel || 'Choose a client'}</span>
    </span>
  );

  if (!canSwitchCompany || organizationCompanies.length <= 1) {
    if (compact) return <div className="px-3 py-2.5">{compactLabel}</div>;
    return (
      <div className="sticky top-0 z-20 rounded-t-2xl bg-amber-50 px-2.5 pb-2 pt-2.5">
        <p className="text-xs font-bold uppercase tracking-wide text-amber-800">{isClient ? 'Your company' : 'Working on'}</p>
        <div className="mt-0.5 flex items-center gap-1.5">
          <p className={`min-w-0 text-[15px] font-bold text-neutral-950 ${activeCompany && hasDuplicateName(activeCompany) ? 'break-words' : 'truncate'}`}>
            {activeLabel || 'Loading...'}
          </p>
          {activeCompany?.demo && <DemoBadge />}
        </div>
        {activeCompany && isTestWorkspace(activeCompany) && (
          <p className="mt-0.5 text-xs font-semibold text-amber-700">{activeCompany.practice_portal ? 'Practice copy · Client portal' : activeCompany.test_workspace_purpose_label || 'Test workspace'}{!activeCompany.practice_portal && !canWriteCompany(activeCompany) ? ' · Read-only' : ''}</p>
        )}
        {canAddClient && <Link to={addClientPath} onClick={onNavigate} className="mt-1 inline-flex min-h-11 items-center text-sm font-semibold text-primary-700">Add a client</Link>}
      </div>
    );
  }

  return (
    <div className="sticky top-0 z-20 rounded-t-2xl bg-amber-50 px-1 pb-1.5 pt-2" ref={dropdownRef}>
      <button
        type="button"
        ref={triggerRef}
        aria-label={activeCompany && hasDuplicateName(activeCompany) ? `${switchLabel}: ${activeLabel}${isClient ? '. Switch' : ''}` : undefined}
        aria-expanded={isOpen}
        aria-controls={isOpen ? dropdownId : undefined}
        onClick={toggleOpen}
        onKeyDown={isClient && isOpen ? closeFromKeyboard : undefined}
        className={`flex w-full items-center justify-between gap-2 rounded-xl border border-amber-300 bg-white px-3 py-2 text-left shadow-xs transition-colors hover:bg-amber-50/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 ${compact ? 'min-h-11' : ''}`}
      >
        {compact ? compactLabel : <div className="min-w-0 flex-1">
          <div className="flex items-center justify-between gap-2">
            <p className="text-xs font-bold uppercase tracking-wide text-amber-800">{switchLabel}</p>
            {!isClient && <span className="hidden rounded-md border border-neutral-200 bg-white px-1.5 py-0.5 text-xs font-semibold text-neutral-600 lg:inline-flex" aria-hidden="true">
              {platformShortcut('Option K')}
            </span>}
          </div>
          <div className="flex items-center gap-1.5">
            <p className={`min-w-0 text-[15px] font-bold text-neutral-950 ${activeCompany && hasDuplicateName(activeCompany) ? 'break-words' : 'truncate'}`}>
              {activeLabel || 'Choose a client'}
            </p>
            {activeCompany?.demo && <DemoBadge />}
          </div>
          {activeCompany && isTestWorkspace(activeCompany) && (
            <p className="text-xs font-semibold text-amber-700">{activeCompany.practice_portal ? 'Practice copy · Client portal' : activeCompany.test_workspace_purpose_label || 'Test workspace'}{!activeCompany.practice_portal && !canWriteCompany(activeCompany) ? ' · Read-only' : ''}</p>
          )}
          <p className="text-[13px] text-neutral-700">
            {activeCompany?.active_employees || 0} employees
          </p>
        </div>}
        <span className="flex shrink-0 items-center gap-1">
          {isClient && <span className="text-xs font-semibold text-neutral-700">Switch</span>}
          <svg
            aria-hidden="true"
            className={`h-4 w-4 shrink-0 text-neutral-600 transition-transform duration-200 ${isOpen ? 'rotate-180' : ''}`}
            fill="none" stroke="currentColor" viewBox="0 0 24 24"
          >
            <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M19 9l-7 7-7-7" />
          </svg>
        </span>
      </button>

      {isOpen && (
        <div id={dropdownId} ref={panelRef} role="group" aria-label={listLabel} tabIndex={showSearch ? undefined : -1} onKeyDown={closeFromKeyboard}
          className="absolute left-1 right-1 z-50 mt-1 max-h-[364px] overflow-y-auto overscroll-contain rounded-xl border border-neutral-200 bg-white shadow-lg">
          {showSearch && <div className="border-b border-neutral-100 p-2">
            <label htmlFor={searchId} className="sr-only">{searchLabel}</label>
            <input
              id={searchId}
              type="search"
              autoFocus
              autoComplete="off"
              value={query}
              onChange={event => setQuery(event.target.value)}
              onKeyDown={event => {
                if (event.key !== 'Enter') return;
                const firstMatch = [...productionCompanies, ...testWorkspaces].find(company => !isUnreadyTestWorkspace(company));
                if (!firstMatch) return;
                event.preventDefault();
                handleCompanySelect(firstMatch.id);
              }}
              placeholder={`${searchLabel}…`}
              className="min-h-11 w-full rounded-lg border border-neutral-300 bg-white px-3 text-base text-neutral-950 placeholder:text-neutral-500 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 lg:text-[15px]"
            />
          </div>}
          {canAddClient && <Link to={addClientPath} onClick={() => { setIsOpen(false); onNavigate?.(); }}
            className="flex min-h-11 items-center border-b border-neutral-100 px-4 text-sm font-semibold text-primary-700">Add a client</Link>}
          <div>
          {productionCompanies.length === 0 && testWorkspaces.length === 0 && (
            <p className="px-4 py-4 text-sm text-neutral-700">No {isClient ? 'companies' : 'clients'} match “{query.trim()}”.</p>
          )}
          {[
            { label: productionCompanies.every(company => company.demo) ? 'Companies' : 'Production clients', items: productionCompanies, showHeading: !isClient || testWorkspaces.length > 0 },
            { label: 'Test workspaces', items: testWorkspaces, showHeading: true },
          ].filter(group => group.items.length > 0).map(group => (
            <div key={group.label}>
              {group.showHeading && <div className="sticky top-0 z-10 border-y border-neutral-100 bg-neutral-50 px-4 py-2 text-xs font-bold text-neutral-600 first:border-t-0">
                {group.label}
              </div>}
              {group.items.map(company => {
                const workspaceUnavailable = isUnreadyTestWorkspace(company);
                return (
                  <button
                    type="button"
                    key={company.id}
                    aria-label={clientLabel(company)}
                    aria-current={company.id === activeCompany?.id ? 'true' : undefined}
                    onClick={() => handleCompanySelect(company.id)}
                    disabled={workspaceUnavailable}
                    className={`flex w-full items-center justify-between border-b border-neutral-100 px-4 py-4 text-left transition-colors last:border-0 disabled:cursor-not-allowed disabled:bg-neutral-50 disabled:opacity-65 ${
                      workspaceUnavailable ? '' : 'hover:bg-primary-50'
                    } ${company.id === activeCompany?.id ? 'border-l-2 border-l-primary-600 bg-primary-50' : ''}`}
                  >
                    <div className="min-w-0 flex-1">
                      <div className="flex items-center gap-1.5">
                        <p className={`min-w-0 text-sm ${hasDuplicateName(company) ? 'break-words' : 'truncate'} ${company.id === activeCompany?.id ? 'font-bold text-primary-700' : 'font-medium text-neutral-900'}`}>
                          {clientLabel(company)}
                        </p>
                        {company.demo && <DemoBadge />}
                      </div>
                      {isTestWorkspace(company) && (
                        <p className="text-xs font-semibold text-amber-700">{company.test_workspace_purpose_label || 'Test workspace'} · {company.migration_rehearsal_status}{!canWriteCompany(company) ? ' · Read-only' : ''}</p>
                      )}
                      <p className="text-xs text-neutral-600">
                        {company.active_employees} active employees &middot; {company.pay_frequency}
                      </p>
                    </div>
                    {company.id === activeCompany?.id && (
                      <svg className="ml-2 h-4 w-4 shrink-0 text-primary-600" fill="currentColor" viewBox="0 0 20 20">
                        <path fillRule="evenodd" d="M16.707 5.293a1 1 0 010 1.414l-8 8a1 1 0 01-1.414 0l-4-4a1 1 0 011.414-1.414L8 12.586l7.293-7.293a1 1 0 011.414 0z" clipRule="evenodd" />
                      </svg>
                    )}
                  </button>
                );
              })}
            </div>
          ))}
          </div>
        </div>
      )}
    </div>
  );
}
