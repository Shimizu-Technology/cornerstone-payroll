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

/**
 * Plain words for the first sign-in from an invitation: choosing a password
 * or Google (Clerk says "Fill in missing fields"), then adding the second step. Clerk
 * asks for one code to add the phone and another to finish signing in.
 */
export const firstSignInCopy: Pick<Localization, 'signUp' | 'taskSetupMfa'> = {
  signUp: {
    continue: {
      title: 'Set up your sign-in',
      subtitle: 'Choose how you’ll sign in.',
    },
  },
  taskSetupMfa: {
    start: {
      title: 'Add a code to your sign-in',
      subtitle: 'It keeps your account safe. This first time you’ll enter two codes. After that, it’s one each time you sign in.',
      methodSelection: {
        phoneCode: 'Text codes to my phone',
        totp: 'Use an authenticator app',
      },
    },
  },
};

/**
 * Plain-language replacement for Clerk's raw "This phone number is already
 * associated with an existing account..." error. Never reveals which sign-in
 * holds the number and points people straight to the authenticator app.
 */
export const DUPLICATE_PHONE_MESSAGE =
  'This number is already used by another sign-in. Choose the authenticator app instead, or use a different number.';

export const duplicatePhoneClerkErrors: NonNullable<Localization['unstable__errors']> = {
  form_identifier_exists__phone_number: DUPLICATE_PHONE_MESSAGE,
  phone_number_exists: DUPLICATE_PHONE_MESSAGE,
};
