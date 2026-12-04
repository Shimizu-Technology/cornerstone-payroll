import {
  createPath,
  resolvePath,
  type DataRouter,
  type RouterNavigateOptions,
  type To,
} from 'react-router';
import { isAssistedW4Path, stopAnalyticsForAssistedW4 } from '@/lib/analytics';
import { assistedW4Navigation } from '@/services/w4-assisted';

export interface ResolveAssistedW4HrefOptions {
  relative?: 'route' | 'path';
  routePathnameBase?: string;
}

/**
 * Resolves a React Router `To` target against the active location/route base
 * and returns its full relative href when it targets `/assisted-w4` (or a
 * sub-path), or `null` otherwise.
 */
export function resolveAssistedW4Href(
  to: To,
  currentPathname: string,
  options: ResolveAssistedW4HrefOptions = {},
): string | null {
  if (typeof to === 'string') {
    const trimmed = to.trim();
    if (/^https?:\/\//i.test(trimmed)) {
      try {
        const parsed = new URL(trimmed);
        const currentOrigin = typeof window !== 'undefined' ? window.location?.origin : '';
        if (currentOrigin && parsed.origin === currentOrigin && isAssistedW4Path(parsed.pathname)) {
          return `${parsed.pathname}${parsed.search}${parsed.hash}`;
        }
      } catch {
        return null;
      }
      return null;
    }
  }

  const hasExplicitPathname =
    typeof to === 'string'
      ? Boolean(to.split(/[?#]/, 1)[0])
      : Boolean(to.pathname);

  const basePathname = !hasExplicitPathname
    ? (currentPathname || '/')
    : options.relative === 'path'
      ? (currentPathname || '/')
      : (options.routePathnameBase || '/');

  const resolved = resolvePath(to, basePathname);
  if (!isAssistedW4Path(resolved.pathname)) {
    return null;
  }

  return createPath(resolved);
}

/**
 * Defense-in-depth guard attached to the staff React Router instance:
 * 1. Synchronously stops PostHog and wipes all PostHog storage/cookies on any
 *    route transition into `/assisted-w4` (including `popstate`), before the
 *    lazy `AssistedW4SignPage` chunk resolves or mounts.
 * 2. Intercepts every in-app `router.navigate` call (including `useNavigate()`,
 *    `<Link>`, `<NavLink>`, and `<Navigate>`) targeting `/assisted-w4` and
 *    forces a full-document `window.location.assign`/`replace` transition.
 */
export function guardAssistedW4Router<T extends DataRouter>(router: T): T {
  const stopIfAssisted = (pathname: string | undefined): void => {
    if (pathname && isAssistedW4Path(pathname)) {
      stopAnalyticsForAssistedW4();
    }
  };

  stopIfAssisted(router.state.location.pathname);

  router.subscribe((state) => {
    stopIfAssisted(state.navigation.location?.pathname);
    stopIfAssisted(state.location.pathname);
  });

  const originalNavigate = router.navigate.bind(router);
  const guardedNavigate = ((to: To | number | null, opts?: RouterNavigateOptions) => {
    if (to !== null && typeof to !== 'number') {
      const matchedRoute = opts?.fromRouteId
        ? router.state.matches.find((match) => match.route.id === opts.fromRouteId)
        : router.state.matches[router.state.matches.length - 1];
      const assistedHref = resolveAssistedW4Href(to, router.state.location.pathname, {
        relative: opts?.relative,
        routePathnameBase: matchedRoute?.pathnameBase || '/',
      });
      if (assistedHref) {
        stopAnalyticsForAssistedW4();
        if (opts?.replace) {
          assistedW4Navigation.replace(assistedHref);
        } else {
          assistedW4Navigation.assign(assistedHref);
        }
        return Promise.resolve();
      }
    }
    return originalNavigate(to as never, opts as never);
  }) as T['navigate'];

  router.navigate = guardedNavigate;
  return router;
}
