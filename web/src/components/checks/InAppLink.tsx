import type { ReactNode } from 'react';
import { Link, useInRouterContext } from 'react-router';

interface InAppLinkProps {
  to: string;
  className?: string;
  onClick?: () => void;
  children: ReactNode;
}

/** A link within the app that also works where no router is mounted (some panels render outside one in tests). */
export function InAppLink({ to, className, onClick, children }: InAppLinkProps) {
  return useInRouterContext()
    ? <Link to={to} className={className} onClick={onClick}>{children}</Link>
    : <a href={to} className={className} onClick={onClick}>{children}</a>;
}
