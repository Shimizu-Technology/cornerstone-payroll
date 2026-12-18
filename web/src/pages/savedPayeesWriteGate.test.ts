import { describe, expect, it } from 'vitest';
import { createWriteGate } from './savedPayeesWriteGate';

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (reason: unknown) => void;
  const promise = new Promise<T>((done, fail) => { resolve = done; reject = fail; });
  return { promise, resolve, reject };
}

describe('savedPayeesWriteGate', () => {
  it('counts each request until it settles, so a rejected one never releases another', async () => {
    const gate = createWriteGate();
    const failing = deferred<{ can_manage: boolean }>();
    const slow = deferred<{ can_manage: boolean }>();
    const tracked = Promise.allSettled([gate.track(failing.promise), gate.track(slow.promise)]);
    failing.reject(new Error('down'));
    await Promise.resolve(); await Promise.resolve();
    expect(gate.get().pending).toBe(1);
    expect(gate.canWrite()).toBe(false);
    slow.resolve({ can_manage: false });
    await tracked;
    expect(gate.get()).toEqual({ pending: 0, revoked: true });
    expect(gate.canWrite()).toBe(false);
  });

  it('lifts the latch only for a later allowed refresh that settled with nothing else out and no form open', async () => {
    const gate = createWriteGate();
    const before = gate.mark();
    await gate.track(Promise.resolve({ can_manage: false }));
    // Started before the denial.
    gate.restore(before, false);
    expect(gate.get().revoked).toBe(true);

    const after = gate.mark();
    gate.restore(after, true);
    expect(gate.get().revoked).toBe(true);

    const other = deferred<{ can_manage: boolean }>();
    const pending = gate.track(other.promise);
    gate.restore(after, false);
    expect(gate.get().revoked).toBe(true);
    other.resolve({ can_manage: true });
    await pending;

    gate.restore(after, false);
    expect(gate.get().revoked).toBe(false);
    expect(gate.canWrite()).toBe(true);
  });
});
