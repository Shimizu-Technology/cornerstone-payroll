// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const pass = `practice_${'p'.repeat(43)}`;
const load = async () => {
  vi.resetModules();
  return import('./practice');
};

beforeEach(() => { sessionStorage.clear(); localStorage.clear(); window.history.replaceState(null, '', '/app'); });
afterEach(() => { vi.restoreAllMocks(); });

describe('the practice pass in a tab', () => {
  it('comes from the fragment, leaves the address, and lives only in this tab', async () => {
    window.history.replaceState(null, '', `/app?x=1#practice=${pass}`);
    const { practicePass } = await load();
    expect(practicePass).toBe(pass);
    expect(window.location.href).toMatch(/\/app\?x=1$/);
    expect(JSON.stringify(sessionStorage)).toContain(pass);
    expect(JSON.stringify(localStorage)).not.toContain(pass);

    // A refresh keeps practicing.
    expect((await load()).practicePass).toBe(pass);
  });

  it('starts with nothing of the opener’s tab storage', async () => {
    sessionStorage.setItem('payroll-support-view', 'v'.repeat(43));
    sessionStorage.setItem('draft', 'the super admin’s');
    window.history.replaceState(null, '', `/app#practice=${pass}`);
    await load();
    expect(sessionStorage.getItem('draft')).toBeNull();
    expect((await import('./grant')).supportToken).toBeNull();
  });

  it('never falls back to an ordinary sign-in when the handoff is malformed', async () => {
    window.history.replaceState(null, '', '/app#practice=nope');
    expect((await load()).practicePass).toBe('invalid');
    // The address no longer says so, but a refresh still does.
    expect(window.location.href).not.toContain('practice');
    expect((await load()).practicePass).toBe('invalid');
  });

  it('is null in an ordinary tab, and a support view opened later takes over', async () => {
    expect((await load()).practicePass).toBeNull();
    window.history.replaceState(null, '', `/app#practice=${pass}`);
    await load();
    window.history.replaceState(null, '', `/app#support-view=${'v'.repeat(43)}`);
    expect((await load()).practicePass).toBeNull();
    expect((await import('./grant')).supportToken).toBe('v'.repeat(43));
  });

  it('returns only to a web address', async () => {
    const { practiceReturnUrl, rememberStaffSite } = await load();
    expect(practiceReturnUrl(null)).toBeNull();
    expect(practiceReturnUrl('javascript:alert(1)')).toBeNull();
    expect(practiceReturnUrl('https://payroll.example.com')).toBe('https://payroll.example.com/settings/demo-access');
    rememberStaffSite('https://payroll.example.com');
    expect(practiceReturnUrl(null)).toBe('https://payroll.example.com/settings/demo-access');
  });
});

describe('a practice tab', () => {
  beforeEach(() => { window.history.replaceState(null, '', `/app#practice=${pass}`); });
  afterEach(() => { vi.unstubAllEnvs(); });

  it('sends the pass through a step-up change without asking Clerk', async () => {
    vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_test_x');
    await load();
    const { renderHook } = await import('@testing-library/react');
    const { useOptionalStepUpRequest } = await import('@/lib/useOptionalStepUpRequest');
    const request = vi.fn(async () => new Response('{}'));
    // Clerk's hooks throw outside ClerkProvider, so this would fail if it used them.
    const { result } = renderHook(() => useOptionalStepUpRequest(request));
    await result.current();
    expect(request).toHaveBeenCalledWith(pass);
  });

  it('neither reads nor changes the company the other tabs have open', async () => {
    localStorage.setItem('activeCompanyId', '75');
    await load();
    const { companiesApi } = await import('@/services/api');
    expect(companiesApi.getActiveCompanyId()).toBeNull();
    companiesApi.switchCompany(9);
    expect(companiesApi.getActiveCompanyId()).toBe(9);
    companiesApi.clearActiveCompanyId();
    expect(localStorage.getItem('activeCompanyId')).toBe('75');
  });

  it('is never tracked', async () => {
    await load();
    const { isSupportSession } = await import('@/lib/analytics');
    expect(isSupportSession()).toBe(true);
  });
});
