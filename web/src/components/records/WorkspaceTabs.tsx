import { useEffect, useRef, type ReactElement } from 'react';
import type { LucideIcon } from 'lucide-react';
import { NavLink, useLocation } from 'react-router';

export interface WorkspaceTab {
  id: string;
  label: string;
  mobileLabel?: string;
  href: string;
  icon: LucideIcon;
  count?: number;
  /** Active only on this exact path, not on paths below it. */
  end?: boolean;
  /** Additional path prefixes that should also mark this tab active (e.g. grouped Settings sub-pages). */
  matchPaths?: string[];
  /** The page says this tab is the current one, when the address leaves it out. */
  current?: boolean;
}

interface WorkspaceTabsProps {
  label: string;
  tabs: WorkspaceTab[];
}

export function WorkspaceTabs({ label, tabs }: WorkspaceTabsProps): ReactElement {
  const navRef = useRef<HTMLElement>(null);
  const location = useLocation();

  useEffect(() => {
    const activeTab = navRef.current?.querySelector<HTMLElement>('[aria-current="page"]');
    if (typeof activeTab?.scrollIntoView === 'function') {
      activeTab.scrollIntoView({ block: 'nearest', inline: 'center' });
    }
  }, [location.pathname]);

  return (
    <nav ref={navRef} aria-label={label} data-scroll-row className="min-w-0 max-w-full overflow-x-auto border-b border-neutral-200 bg-white px-4 sm:px-6 lg:px-8">
      <div className="flex min-w-max gap-2">
        {tabs.map(({ id, label: tabLabel, mobileLabel, href, icon: Icon, count, end, matchPaths, current }): ReactElement => {
          const matchesExtra = Boolean(current) || Boolean(matchPaths?.some((prefix) => location.pathname === prefix || location.pathname.startsWith(`${prefix}/`)));
          return (
          <NavLink
            key={id}
            to={href}
            end={end}
            aria-label={mobileLabel ? `${tabLabel}${typeof count === 'number' && count > 0 ? ` ${count}` : ''}` : undefined}
            aria-current={matchesExtra ? 'page' : undefined}
            preventScrollReset
            className={({ isActive }) => [
              'inline-flex min-h-11 items-center gap-2 border-b-2 text-sm font-bold transition focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2',
              mobileLabel ? 'px-2 sm:px-4' : 'px-4',
              isActive || matchesExtra
                ? 'border-primary-700 text-primary-800'
                : 'border-transparent text-neutral-500 hover:border-neutral-300 hover:text-neutral-950',
            ].join(' ')}
          >
            <Icon aria-hidden="true" className={mobileLabel ? 'hidden h-4 w-4 sm:block' : 'h-4 w-4'} />
            {mobileLabel ? <><span className="sm:hidden">{mobileLabel}</span><span className="hidden sm:inline">{tabLabel}</span></> : tabLabel}
            {typeof count === 'number' && count > 0 && (
              <span className="inline-flex h-6 min-w-6 items-center justify-center rounded-full bg-primary-50 px-2 text-xs font-extrabold tabular-nums text-primary-800">
                {count}
              </span>
            )}
          </NavLink>
          );
        })}
      </div>
    </nav>
  );
}
