import { useEffect, useRef, useState, useSyncExternalStore, type MouseEvent } from 'react';
import { useUser, UserProfile } from '@clerk/react';
import { isPhoneLogin, PHONE_LOGIN_HIDDEN_SECTIONS } from '@/lib/phoneLoginSections';
import { TwoStepSignInStatus, type SignInSetting } from './TwoStepSignInStatus';

const SECURITY_HASH = '#/security';
const PROFILE_HASH = '#/';

function subscribeToHash(onChange: () => void) {
  window.addEventListener('hashchange', onChange);
  return () => window.removeEventListener('hashchange', onChange);
}

export function AccountSecurityProfile({ recovery }: { recovery: string }) {
  const hash = useSyncExternalStore(subscribeToHash, () => window.location.hash, () => '');
  const { isLoaded, user } = useUser();
  const securityOpen = hash === SECURITY_HASH;
  const initialHashHandled = useRef(false);
  const settingsSection = useRef<HTMLElement>(null);
  const settingsHeading = useRef<HTMLHeadingElement>(null);
  const [focusRequest, setFocusRequest] = useState<{ hash: string; setting?: SignInSetting } | null>(null);

  useEffect(() => {
    if (initialHashHandled.current) return;
    if (hash) initialHashHandled.current = true;
    if (!isLoaded || initialHashHandled.current) return;

    initialHashHandled.current = true;
    if (user && !user.twoFactorEnabled) window.location.replace(SECURITY_HASH);
  }, [hash, isLoaded, user]);

  useEffect(() => {
    const section = settingsSection.current;
    if (!section || !focusRequest || hash !== focusRequest.hash) return;

    const focus = (element: HTMLElement | null) => {
      if (element) {
        element.tabIndex = -1;
        element.focus({ preventScroll: true });
        element.scrollIntoView({ block: 'center' });
      }
      setFocusRequest(null);
    };

    if (!focusRequest.setting) {
      focus(settingsHeading.current);
      return;
    }

    const focusClerkSection = () => {
      if (!section.querySelector('.cl-profilePage__security')) return false;
      const row = section.querySelector<HTMLElement>(`.cl-profileSection__${focusRequest.setting}`);
      focus(row ?? settingsHeading.current);
      return true;
    };

    if (focusClerkSection()) return;

    const observer = new MutationObserver(() => {
      if (focusClerkSection()) observer.disconnect();
    });
    observer.observe(section, { childList: true, subtree: true });
    const timeout = window.setTimeout(() => focus(settingsHeading.current), 2000);
    return () => {
      observer.disconnect();
      window.clearTimeout(timeout);
    };
  }, [hash, focusRequest]);

  function requestFocus(event: MouseEvent<HTMLAnchorElement>, destination: string, setting?: SignInSetting) {
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    setFocusRequest({ hash: destination, setting });
  }

  return (
    <div className="min-w-0 space-y-5">
      <TwoStepSignInStatus
        recovery={recovery}
        securityHref={SECURITY_HASH}
        onOpenSettings={(event, setting) => requestFocus(event, SECURITY_HASH, setting)}
      />
      <section ref={settingsSection} aria-labelledby="account-settings-heading" className="space-y-3">
        <div className="flex flex-wrap items-center justify-between gap-x-4 gap-y-1">
          <h2 id="account-settings-heading" tabIndex={-1} ref={settingsHeading} className="text-xl font-semibold text-neutral-950">
            {securityOpen ? 'Sign-in settings' : 'Your details'}
          </h2>
          <a
            href={securityOpen ? PROFILE_HASH : SECURITY_HASH}
            onClick={event => requestFocus(event, securityOpen ? PROFILE_HASH : SECURITY_HASH)}
            className="inline-flex min-h-11 items-center font-semibold text-primary-700 underline underline-offset-4 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary-700"
          >
            {securityOpen ? 'Edit your name and email' : 'Sign-in settings'}
          </a>
        </div>
        {securityOpen && (
          <p className="text-sm text-neutral-700">
            To add text codes or an authenticator app, look for Two-step verification. If you sign in by email code or Google, setting a password is optional.
          </p>
        )}
        <UserProfile
          routing="hash"
          appearance={{
            elements: {
              navbar: { display: 'none' },
              // With phone sign-in on, a phone added here would become a text-code
              // sign-in, not a second step. Text codes for two-step sign-in are set
              // up under Two-step verification instead (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md).
              profileSection__phoneNumbers: { display: 'none' },
              ...(isPhoneLogin(user) ? PHONE_LOGIN_HIDDEN_SECTIONS : {}),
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
