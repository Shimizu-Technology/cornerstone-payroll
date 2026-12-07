import type { ComponentProps } from 'react';
import type { ClerkProvider } from '@clerk/react';

type Localization = NonNullable<ComponentProps<typeof ClerkProvider>['localization']>;

/**
 * Plain words for Clerk's "verify it's you" prompt (finishing two-step
 * sign-in, and step-up before a sensitive change). Clerk's own defaults say
 * "Verification required" and "two-step authentication".
 */
export const reverificationCopy: Localization['reverification'] = {
  phoneCodeMfa: {
    title: 'Verify it’s you',
    subtitle: 'Enter the newest code we texted to your phone.',
    formTitle: 'Code',
    resendButton: 'Didn’t get a text? Send it again',
  },
  passkeyMfa: {
    title: 'Verify it’s you',
    subtitle: 'Use Face ID, your fingerprint or your screen lock.',
    blockButton__passkey: 'Use Face ID or passkey',
  },
  totpMfa: {
    title: 'Verify it’s you',
    subtitle: 'Enter the 6-digit code from your authenticator app.',
    formTitle: 'Code',
  },
  backupCodeMfa: {
    title: 'Enter a backup code',
    subtitle: 'Use one of the backup codes you saved when you set up your phone.',
  },
  alternativeMethods: {
    title: 'Use another method',
    subtitle: 'Pick another way to verify it’s you.',
    blockButton__phoneCode: 'Text a code to {{identifier}}',
    blockButton__passkey: 'Use Face ID or passkey',
    blockButton__totp: 'Use your authenticator app',
    blockButton__backupCode: 'Use a backup code',
  },
};
