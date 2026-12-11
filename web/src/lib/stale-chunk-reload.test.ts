import { afterEach, describe, expect, it, vi } from 'vitest';
import { isStaleChunkError, reloadForStaleChunk, resetStaleChunkReloadForTests, STALE_CHUNK_RELOAD_KEY } from './stale-chunk-reload';

const chromeError = new TypeError('Failed to fetch dynamically imported module: https://payroll.example.test/assets/Reports-abc123.js');

function memoryStorage(): Storage {
  const values = new Map<string, string>();
  return {
    get length() { return values.size; },
    clear: () => values.clear(),
    getItem: (key) => values.get(key) ?? null,
    key: (index) => [...values.keys()][index] ?? null,
    removeItem: (key) => { values.delete(key); },
    setItem: (key, value) => { values.set(key, value); },
  };
}

afterEach(() => resetStaleChunkReloadForTests());

describe('isStaleChunkError', () => {
  it.each([
    chromeError,
    new TypeError('error loading dynamically imported module: https://payroll.example.test/assets/Reports-abc123.js'),
    new TypeError('Importing a module script failed.'),
    new Error('Unable to preload CSS for /assets/Reports-abc123.css'),
  ])('recognizes %s', (error) => {
    expect(isStaleChunkError(error)).toBe(true);
  });

  it('ignores other errors', () => {
    expect(isStaleChunkError(new TypeError("Cannot read properties of undefined (reading 'name')"))).toBe(false);
    expect(isStaleChunkError('Failed to fetch dynamically imported module')).toBe(false);
    expect(isStaleChunkError(undefined)).toBe(false);
  });
});

describe('reloadForStaleChunk', () => {
  it('reloads once for a stale chunk and records the build', () => {
    const storage = memoryStorage();
    const reload = vi.fn();
    expect(reloadForStaleChunk(chromeError, { buildId: 'build-1', storage, reload })).toBe(true);
    expect(reload).toHaveBeenCalledTimes(1);
    expect(storage.getItem(STALE_CHUNK_RELOAD_KEY)).toBe('build-1');
  });

  it('does not reload again when the same build fails after its reload', () => {
    const storage = memoryStorage();
    const reload = vi.fn();
    reloadForStaleChunk(chromeError, { buildId: 'build-1', storage, reload });
    // The reload runs the page again: fresh module state, same tab storage.
    resetStaleChunkReloadForTests();
    expect(reloadForStaleChunk(chromeError, { buildId: 'build-1', storage, reload })).toBe(false);
    expect(reload).toHaveBeenCalledTimes(1);
  });

  it('allows one reload for a later build in the same tab', () => {
    const storage = memoryStorage();
    storage.setItem(STALE_CHUNK_RELOAD_KEY, 'build-1');
    const reload = vi.fn();
    expect(reloadForStaleChunk(chromeError, { buildId: 'build-2', storage, reload })).toBe(true);
    expect(reload).toHaveBeenCalledTimes(1);
  });

  it('reports a reload already under way without reloading twice', () => {
    const storage = memoryStorage();
    const reload = vi.fn();
    reloadForStaleChunk(chromeError, { buildId: 'build-1', storage, reload });
    expect(reloadForStaleChunk(new Error('render failed while unloading'), { buildId: 'build-1', storage, reload })).toBe(true);
    expect(reload).toHaveBeenCalledTimes(1);
  });

  it('leaves other errors to the error screen', () => {
    const reload = vi.fn();
    expect(reloadForStaleChunk(new Error('boom'), { buildId: 'build-1', storage: memoryStorage(), reload })).toBe(false);
    expect(reload).not.toHaveBeenCalled();
  });

  it('does not reload without a working guard', () => {
    const reload = vi.fn();
    const broken = { ...memoryStorage(), setItem: () => { throw new DOMException('QuotaExceededError'); } } as Storage;
    expect(reloadForStaleChunk(chromeError, { buildId: 'build-1', storage: null, reload })).toBe(false);
    expect(reloadForStaleChunk(chromeError, { buildId: 'build-1', storage: broken, reload })).toBe(false);
    expect(reload).not.toHaveBeenCalled();
  });
});
