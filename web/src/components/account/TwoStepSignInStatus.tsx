import type { MouseEvent } from 'react';
import { useUser } from '@clerk/react';

export type SignInSetting = 'mfa' | 'passkeys';

export function TwoStepSignInStatus({ recovery, securityHref, onOpenSettings }: {
  recovery: string;
  securityHref: string;
  onOpenSettings: (event: MouseEvent<HTMLAnchorElement>, setting?: SignInSetting) => void;
}) {
  const { isLoaded, user } = useUser();
  const phones = user?.phoneNumbers.filter(
    phone => phone.reservedForSecondFactor && phone.verification?.status === 'verified',
  ) ?? [];
  const phone = phones.find(number => number.defaultSecondFactor) ?? phones[0];
  const phoneEnding = phone?.phoneNumber.replace(/\D/g, '').slice(-4);
  const hasPasskey = Boolean(user?.passkeys.length);
  const hasBackupCodes = Boolean(user?.backupCodeEnabled);
  const hasAuthenticator = Boolean(user?.totpEnabled);
  const hasMainMethod = Boolean(phone) || hasAuthenticator;
  const target = !hasMainMethod || !hasBackupCodes ? 'mfa' : !hasPasskey ? 'passkeys' : undefined;
  const nextStep = !hasMainMethod ? 'Set up text codes'
    : !hasBackupCodes ? 'Save backup codes'
    : !hasPasskey ? 'Add a passkey (optional)'
    : 'Manage sign-in methods';

  return (
    <section aria-labelledby="two-step-sign-in-heading" className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-6">
      <div className="flex flex-wrap items-center gap-x-3 gap-y-1">
        <h2 id="two-step-sign-in-heading" className="text-xl font-semibold text-neutral-950">Two-step sign-in</h2>
        {user && (
          <span className={user.twoFactorEnabled
            ? 'rounded-md bg-green-50 px-2 py-1 text-sm font-semibold text-green-800'
            : 'rounded-md bg-amber-50 px-2 py-1 text-sm font-semibold text-amber-900'}>
            {user.twoFactorEnabled ? 'On' : 'Not set up yet'}
          </span>
        )}
      </div>
      {user ? (
        <>
          <dl className="divide-y divide-neutral-200 text-base">
            {(!hasAuthenticator || phone) && (
              <div className="flex flex-wrap justify-between gap-x-4 gap-y-1 py-2.5">
                <dt className="font-medium text-neutral-950">Text codes</dt>
                <dd className="text-neutral-700">{phoneEnding ? `Phone ending in ${phoneEnding}` : 'Not set up'}</dd>
              </div>
            )}
            {hasAuthenticator && (
              <div className="flex flex-wrap justify-between gap-x-4 gap-y-1 py-2.5">
                <dt className="font-medium text-neutral-950">Authenticator app</dt>
                <dd className="text-neutral-700">Set up</dd>
              </div>
            )}
            <div className="flex flex-wrap justify-between gap-x-4 gap-y-1 py-2.5">
              <dt className="font-medium text-neutral-950">Passkey <span className="font-normal text-neutral-600">(optional)</span></dt>
              <dd className="text-neutral-700">{hasPasskey ? 'Added' : 'Not added'}</dd>
            </div>
            <div className="flex flex-wrap justify-between gap-x-4 gap-y-1 py-2.5">
              <dt className="font-medium text-neutral-950">Backup codes</dt>
              <dd className="text-neutral-700">{hasBackupCodes ? 'Created' : 'Not created'}</dd>
            </div>
          </dl>
          <div className="space-y-2">
            <a href={securityHref} onClick={event => onOpenSettings(event, target)} className="inline-flex min-h-11 w-full items-center justify-center rounded-lg bg-primary-700 px-4 py-2 text-center font-semibold text-white hover:bg-primary-800 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary-700 sm:w-auto">
              {nextStep}
            </a>
            {!hasMainMethod && <p className="text-sm text-neutral-700">Open your sign-in settings to add your mobile number and enter the code we text you.</p>}
            {hasMainMethod && !hasBackupCodes && <p className="text-sm text-neutral-700">Open your sign-in settings to create backup codes. Keep them somewhere other than your phone.</p>}
            {hasMainMethod && hasBackupCodes && !hasPasskey && <p className="text-sm text-neutral-700">Open your sign-in settings to add a passkey, such as Face ID or a fingerprint.</p>}
          </div>
          <p className="text-sm text-neutral-700">{recovery}</p>
        </>
      ) : (
        <p role="status" className="text-neutral-700">
          {isLoaded ? 'Sign in to see your setup.' : 'Loading your sign-in settings…'}
        </p>
      )}
    </section>
  );
}
