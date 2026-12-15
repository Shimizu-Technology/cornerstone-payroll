import type { MouseEvent, ReactNode } from 'react';
import { Link, useInRouterContext, useLocation } from 'react-router';
import { Printer } from 'lucide-react';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { checkPrintingSetupPath } from '@/lib/routes';

interface CheckPrintingSetupLinkProps {
  className?: string;
  /** Return false to stay on the page (for example, to keep unsaved check numbers). */
  onBeforeNavigate?: () => boolean;
  /** Offer a way back to this page from Check printing setup. */
  returnHere?: boolean;
}

interface SetupAnchorProps {
  className: string;
  returnHere: boolean;
  onClick: (event: MouseEvent<HTMLAnchorElement>) => void;
  children: ReactNode;
}

function RouterSetupAnchor({ className, returnHere, onClick, children }: SetupAnchorProps) {
  const location = useLocation();
  const to = checkPrintingSetupPath(returnHere ? `${location.pathname}${location.search}${location.hash}` : undefined);
  return <Link to={to} onClick={onClick} className={className}>{children}</Link>;
}

function PlainSetupAnchor({ className, returnHere, onClick, children }: SetupAnchorProps) {
  const href = checkPrintingSetupPath(returnHere ? `${window.location.pathname}${window.location.search}${window.location.hash}` : undefined);
  return <a href={href} onClick={onClick} className={className}>{children}</a>;
}

/**
 * A plain, full-size way to reach Check printing setup from wherever checks
 * are printed. Hidden for people the page itself would turn away.
 */
export function CheckPrintingSetupLink({ className = '', onBeforeNavigate, returnHere = false }: CheckPrintingSetupLinkProps) {
  const auth = useOptionalAuth();
  const inRouter = useInRouterContext();
  if (auth && !auth.hasCapability('use_printer_profiles')) return null;

  const handleClick = (event: MouseEvent<HTMLAnchorElement>) => {
    if (onBeforeNavigate && !onBeforeNavigate()) event.preventDefault();
  };

  const linkClassName = `inline-flex min-h-11 shrink-0 items-center gap-3 rounded-xl border border-neutral-300 bg-white px-4 py-2 text-left text-sm text-neutral-900 shadow-sm hover:border-primary-300 hover:bg-primary-50/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 ${className}`;
  const content = (
    <>
      <Printer aria-hidden="true" className="h-5 w-5 shrink-0 text-primary-700" />
      <span>
        <span className="block font-semibold">Check printing setup</span>
        <span className="block text-xs text-neutral-600">Printer alignment, printer profiles, test print</span>
      </span>
    </>
  );

  return inRouter
    ? <RouterSetupAnchor className={linkClassName} returnHere={returnHere} onClick={handleClick}>{content}</RouterSetupAnchor>
    : <PlainSetupAnchor className={linkClassName} returnHere={returnHere} onClick={handleClick}>{content}</PlainSetupAnchor>;
}
