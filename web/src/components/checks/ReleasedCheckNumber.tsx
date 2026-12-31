import type { ReactElement } from 'react';
import { Link } from 'react-router';
import type { CheckNumberRelease } from '@/types';

export function ReleasedCheckNumber({ history }: { history: CheckNumberRelease }): ReactElement {
  return (
    <span className="text-sm text-neutral-700">
      Check #{history.number} · {history.reused_path
        ? <Link className="font-medium text-primary-700 underline" to={history.reused_path}>Reused by another check</Link>
        : 'Given up for reuse'}
    </span>
  );
}
