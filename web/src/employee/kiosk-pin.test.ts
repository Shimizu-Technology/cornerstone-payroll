import { describe, expect, it } from 'vitest';
import { guamTime, kioskPinProblems, parseKioskPin, weakPin } from './kiosk-pin';

describe('parseKioskPin', () => {
  it('reads the worker’s own number and who set the PIN, and treats null as "no number yet"', () => {
    expect(parseKioskPin({
      kiosk_pin: { worker_code: '1101', set_by: 'you', configured_at: '2026-12-08T09:00:00+10:00', locked_until: null, can_change: true },
    })).toEqual({ workerCode: '1101', setBy: 'you', configuredAt: '2026-12-08T09:00:00+10:00', lockedUntil: null, canChange: true, canGenerate: false, identificationMode: 'worker_code_and_pin', pinLength: 4, pinMax: 8, pinSelfSetPending: false });
    expect(parseKioskPin({ kiosk_pin: null })).toBeNull();
    expect(parseKioskPin({ kiosk_pin: { worker_code: '', configured_at: 'x' } })).toBeNull();
    expect(parseKioskPin({ kiosk_pin: { worker_code: '1101', configured_at: 'x', set_by: 'someone' } })?.setBy).toBe('staff');
    expect(parseKioskPin({ kiosk_pin: { worker_code: '1101', configured_at: 'x', identification_mode: 'worker_code_and_pin', pin_length: 8, can_generate: false, pin_self_set_pending: true } })).toMatchObject({ identificationMode: 'worker_code_and_pin', pinLength: 8, canGenerate: false, pinSelfSetPending: true });
  });
});

describe('kioskPinProblems', () => {
  it('checks format, the worker number, then the confirmation, and allows simple PINs with a worker number', () => {
    expect(kioskPinProblems('12a', '12a', '1101')).toEqual({ pin: 'Enter 4 to 8 digits.' });
    expect(kioskPinProblems('1234', '1234', '1101')).toEqual({});
    expect(kioskPinProblems('582039', '582039', '1101', true)).toEqual({});
    expect(kioskPinProblems('58203917', '58203917', '1101', true)).toEqual({});
    expect(kioskPinProblems('1101', '1101', '1101')).toEqual({ pin: "Your PIN can't be the same as your worker number." });
    expect(kioskPinProblems('5821', '5822', '1101')).toEqual({ confirmation: "The two PINs don't match." });
    expect(kioskPinProblems('5821', '5821', '1101')).toEqual({});
    expect(kioskPinProblems('582190', '582190', '582190', true)).toEqual({});
    expect(kioskPinProblems('58211', '58211', '1101', true)).toEqual({ pin: 'Enter 6 to 8 digits.' });
    expect(kioskPinProblems('5821', '5821', '1101', true, { min: 4, max: 8 })).toEqual({});
    expect(kioskPinProblems('582', '582', '1101', true, { min: 4, max: 8 })).toEqual({ pin: 'Enter 4 to 8 digits.' });
    expect(kioskPinProblems('582039175', '582039175', '1101', true, { min: 4, max: 8 })).toEqual({ pin: 'Enter 4 to 8 digits.' });
  });

  it('refuses weak PINs in PIN only, as the server does', () => {
    expect(kioskPinProblems('123456', '123456', '1101', true).pin).toMatch(/^That PIN is too easy to guess\./);
    for (const pin of ['0000', '1111', '99999999', '1234', '4321', '8901', '123456', '654321', '1212', '121212', '123123', '12341234']) {
      expect(weakPin(pin), pin).toBe(true);
    }
    for (const pin of ['5821', '2580', '1122', '58203', '902451', '1231', '58203917']) {
      expect(weakPin(pin), pin).toBe(false);
    }
  });
});

describe('guamTime', () => {
  it('shows the lock end in Guam time', () => {
    expect(guamTime('2026-12-07T23:15:00Z')).toBe('9:15 AM');
    expect(guamTime('not a time')).toBe('');
  });
});
