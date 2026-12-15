/** @vitest-environment node */
import { describe, expect, it } from 'vitest';
import type { ConfigEnv, UserConfig } from 'vite';
import viteConfig from '../../vite.config';

const resolveConfig = viteConfig as (input: ConfigEnv) => UserConfig;

function buildId(): string {
  return JSON.parse(String(resolveConfig({ mode: 'test', command: 'serve' }).define?.__APP_BUILD_ID__));
}

describe('__APP_BUILD_ID__', () => {
  it('is defined for the app code', () => {
    expect(typeof __APP_BUILD_ID__).toBe('string');
    expect(Number.isNaN(Date.parse(__APP_BUILD_ID__))).toBe(false);
  });

  it('changes from one build to the next, so each deploy gets its own reload', async () => {
    const first = buildId();
    await new Promise((resolve) => setTimeout(resolve, 5));
    expect(buildId()).not.toBe(first);
  });
});
