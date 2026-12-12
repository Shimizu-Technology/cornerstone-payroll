import { describe, expect, it } from 'vitest';
import { KioskScreen } from './kiosk';
import { isKioskPath, loadedKioskScreen, loadKioskScreen } from './kioskLoader';

describe('kiosk loader', () => {
  it('recognizes the kiosk path the way the app routes it', () => {
    expect(isKioskPath('/kiosk')).toBe(true);
    expect(isKioskPath('/kiosk/')).toBe(true);
    expect(isKioskPath('/')).toBe(false);
    expect(isKioskPath('/kiosks')).toBe(false);
    expect(isKioskPath('/clock')).toBe(false);
  });

  it('has the kiosk screen ready for the first render once it has loaded', async () => {
    expect(loadedKioskScreen()).toBeNull();
    await expect(loadKioskScreen()).resolves.toBe(KioskScreen);
    expect(loadedKioskScreen()).toBe(KioskScreen);
  });
});
