import type { ComponentType } from 'react';

// The time clock (kiosk) is its own download: a phone opening the employee app
// never needs it. employee-main loads it before React renders /kiosk, so the
// screen is ready on the first render and never suspends: React reveals a
// suspended screen on a timer, which a kiosk with a frozen clock never fires.
let kioskScreen: ComponentType | null = null;

export function isKioskPath(pathname: string): boolean {
  return (pathname.replace(/\/+$/, '') || '/') === '/kiosk';
}

export function loadKioskScreen(): Promise<ComponentType> {
  return import('./kiosk').then((module) => {
    kioskScreen = module.KioskScreen;
    return module.KioskScreen;
  });
}

/** The kiosk screen if it has loaded, else null (EmployeeApp then loads it on demand). */
export function loadedKioskScreen(): ComponentType | null {
  return kioskScreen;
}
