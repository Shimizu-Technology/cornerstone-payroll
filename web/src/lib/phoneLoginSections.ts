// Account sections a phone sign-in login never uses: an email, social or
// username login added there would bring a password reset that skips the
// phone, and the API refuses such an account anyway (PhoneSecondFactor,
// docs/EMPLOYEE_APP_PHONE_SIGN_IN.md §4).
export const PHONE_LOGIN_HIDDEN_SECTIONS = {
  profileSection__emailAddresses: { display: 'none' },
  profileSection__connectedAccounts: { display: 'none' },
  profileSection__username: { display: 'none' },
  profileSection__web3Wallets: { display: 'none' },
} as const;

/** A Clerk account that signs in with a phone and has no email. */
export function isPhoneLogin(user: { primaryEmailAddress?: unknown; primaryPhoneNumber?: unknown } | null | undefined): boolean {
  return Boolean(user && !user.primaryEmailAddress && user.primaryPhoneNumber);
}
