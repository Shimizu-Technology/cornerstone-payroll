// Marks this device as one that finished a phone sign-in before, so other
// people's wrong guesses at the number can't stop it. It opens nothing. The
// API gives it to a signed-in phone login with its links, never for the
// password alone.
const DEVICE_KEY = 'employee-phone-sign-in-device';

export function readPhoneDeviceToken(): string | null {
  try {
    return localStorage.getItem(DEVICE_KEY);
  } catch {
    return null;
  }
}

export function keepPhoneDeviceToken(token: unknown): void {
  if (typeof token !== 'string' || !token) return;
  try {
    localStorage.setItem(DEVICE_KEY, token);
  } catch {
    // Storage blocked: the shared limits apply to the next sign-in.
  }
}
