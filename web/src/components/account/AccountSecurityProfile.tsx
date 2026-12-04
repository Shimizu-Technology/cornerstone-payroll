import { useRef, useSyncExternalStore } from 'react';
import { UserProfile } from '@clerk/react';
import { TwoStepSignInStatus } from './TwoStepSignInStatus';

const SECURITY_HASH = '#/security';
const PROFILE_HASH = '#/';

function subscribeToHash(onChange: () => void) {
  window.addEventListener('hashchange', onChange);
  return () => window.removeEventListener('hashchange', onChange);
}

export function AccountSecurityProfile({ recovery }: { recovery: string }) {
  const hash = useSyncExternalStore(subscribeToHash, () => window.location.hash, () => '');
  const securityOpen = hash === SECURITY_HASH;
  const settingsHeading = useRef<HTMLHeadingElement>(null);
  const focusSettings = () => settingsHeading.current?.focus();

  return (
    <div className="min-w-0 space-y-5">
      <TwoStepSignInStatus recovery={recovery} securityLink={{ href: SECURITY_HASH, onClick: focusSettings }} />
      <section aria-labelledby="account-settings-heading" className="space-y-3">
        <div className="flex flex-wrap items-center justify-between gap-x-4 gap-y-1">
          <h2 id="account-settings-heading" tabIndex={-1} ref={settingsHeading} className="text-xl font-semibold text-neutral-950">
            {securityOpen ? 'Sign-in settings' : 'Your details'}
          </h2>
          {securityOpen && (
            <a
              href={PROFILE_HASH}
              onClick={focusSettings}
              className="inline-flex min-h-11 items-center font-semibold text-primary-700 underline underline-offset-4 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary-700"
            >
              Edit your name and email
            </a>
          )}
        </div>
        {securityOpen && (
          <p className="text-sm text-neutral-700">
            To add text codes, look for Two-step verification. If you sign in by email code or Google, setting a password is optional.
          </p>
        )}
        <UserProfile
          routing="hash"
          appearance={{
            elements: {
              navbar: { display: 'none' },
              // Override Clerk's mobile breakpoint, which sets this row to flex.
              navbarMobileMenuRow: { display: 'none !important' },
              profileSectionPrimaryButton: { minHeight: '44px' },
              menuButton: { minHeight: '44px', minWidth: '44px' },
              rootBox: { width: '100%', minWidth: 0 },
              // Let the app page scroll with the full Clerk card.
              cardBox: {
                width: '100%',
                maxWidth: '100%',
                minWidth: 0,
                height: 'auto',
                borderWidth: '1px',
                borderRadius: '1rem',
                boxShadow: 'none',
              },
              scrollBox: { flex: '1 1 auto', minWidth: 0, margin: 0 },
              pageScrollBox: {
                height: 'auto',
                flex: '1 1 auto',
                overflow: 'visible',
                scrollbarGutter: 'auto',
              },
            },
          }}
        />
      </section>
    </div>
  );
}
