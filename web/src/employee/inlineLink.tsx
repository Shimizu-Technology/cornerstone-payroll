import type { ReactElement, ReactNode } from 'react';
import { Link } from 'react-router';
import { focusHeadingOnNextScreen } from './focus';

/** A link inside a sentence that moves focus to the next screen's heading. */
export function InlineLink({ to, children }: { to: string; children: ReactNode }): ReactElement {
  return <Link to={to} className="emp-link-inline" onClick={focusHeadingOnNextScreen}>{children}</Link>;
}
