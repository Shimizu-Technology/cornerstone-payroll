// @vitest-environment jsdom
import { act, cleanup, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { clearClientBrandLogoCache, useClientBrandLogo } from './useClientBrandLogo';

const getBlobMock = vi.hoisted(() => vi.fn());
vi.mock('@/services/api', () => ({ apiClient: { getBlobWithParams: getBlobMock } }));

interface Deferred<T> {
  promise: Promise<T>;
  resolve: (value: T) => void;
  reject: (reason?: unknown) => void;
}

function deferred<T>(): Deferred<T> {
  let resolve!: (value: T) => void;
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

interface CompanyStub {
  id: number;
  name: string;
  brand_logo_digest: string | null;
  brand_external_logo_url: string | null;
}

const renderLog: Array<{ companyId: number | null; name: string; logoUrl: string | null }> = [];

function BrandHarness({
  company,
  enabled = true,
  sessionKey,
}: {
  company: CompanyStub | null;
  enabled?: boolean;
  sessionKey?: string | number | null;
}) {
  const logoUrl = useClientBrandLogo(company, enabled, sessionKey);
  renderLog.push({ companyId: company?.id ?? null, name: company?.name ?? '', logoUrl });
  return (
    <div>
      <span data-testid="brand-name">{company?.name ?? 'Cornerstone'}</span>
      {logoUrl ? <img data-testid="brand-logo" src={logoUrl} alt={`${company?.name ?? ''} logo`} /> : null}
    </div>
  );
}

describe('useClientBrandLogo', () => {
  const companyA: CompanyStub = {
    id: 101,
    name: 'Company Alpha',
    brand_logo_digest: 'aaaaaaaaaaaaaaaa',
    brand_external_logo_url: null,
  };
  const companyB: CompanyStub = {
    id: 202,
    name: 'Company Beta',
    brand_logo_digest: 'bbbbbbbbbbbbbbbb',
    brand_external_logo_url: null,
  };

  let objectUrlCount = 0;
  let revokeSpy: ReturnType<typeof vi.spyOn>;

  beforeEach(() => {
    clearClientBrandLogoCache();
    getBlobMock.mockReset();
    renderLog.length = 0;
    objectUrlCount = 0;
    vi.spyOn(URL, 'createObjectURL').mockImplementation(() => `blob:logo-${++objectUrlCount}`);
    revokeSpy = vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => undefined);
  });

  afterEach(() => {
    cleanup();
    clearClientBrandLogoCache();
    vi.restoreAllMocks();
  });

  it('never renders company A logo alongside company B name on switch, ignores late A responses, and clears cache on session change', async () => {
    const reqA1 = deferred<{ blob: Blob }>();
    const reqB1 = deferred<{ blob: Blob }>();
    const reqA2 = deferred<{ blob: Blob }>();
    const reqB2 = deferred<{ blob: Blob }>();

    getBlobMock.mockImplementation((_url: string, _params: unknown, opts: { companyId: number }) => {
      if (opts.companyId === companyA.id) {
        return getBlobMock.mock.calls.filter((c) => c[2]?.companyId === companyA.id).length === 1
          ? reqA1.promise
          : reqA2.promise;
      }
      return getBlobMock.mock.calls.filter((c) => c[2]?.companyId === companyB.id).length === 1
        ? reqB1.promise
        : reqB2.promise;
    });

    // 1. Load company A completely first.
    const view = render(<BrandHarness company={companyA} sessionKey={1} />);
    await act(async () => {
      reqA1.resolve({ blob: new Blob(['a'], { type: 'image/png' }) });
      await reqA1.promise;
    });
    expect(screen.getByTestId('brand-logo').getAttribute('src')).toBe('blob:logo-1');

    // 2. Switch A -> B with B's request still deferred: EVERY render for B must
    //    NOT show A's logo URL (especially the very first render with B's props).
    renderLog.length = 0;
    view.rerender(<BrandHarness company={companyB} sessionKey={1} />);
    expect(renderLog.length).toBeGreaterThan(0);
    for (const entry of renderLog) {
      expect(entry.companyId).toBe(companyB.id);
      expect(entry.logoUrl).toBeNull();
    }
    expect(screen.getByTestId('brand-name').textContent).toBe('Company Beta');
    expect(screen.queryByTestId('brand-logo')).toBeNull();

    // Resolve B -> B's logo renders.
    await act(async () => {
      reqB1.resolve({ blob: new Blob(['b'], { type: 'image/png' }) });
      await reqB1.promise;
    });
    expect(screen.getByTestId('brand-logo').getAttribute('src')).toBe('blob:logo-2');

    // 3. Session change (sign-out / new user 2): clears cache, revokes old blobs,
    //    immediately returns null on first render, and re-fetches for the new session.
    renderLog.length = 0;
    view.rerender(<BrandHarness company={companyA} sessionKey={2} />);
    expect(renderLog[0]?.logoUrl).toBeNull();
    expect(revokeSpy).toHaveBeenCalledWith('blob:logo-1');
    expect(revokeSpy).toHaveBeenCalledWith('blob:logo-2');
    expect(screen.queryByTestId('brand-logo')).toBeNull();

    // 4. Late A response after switching to B while A is still in flight:
    //    start on A (reqA2 pending), switch to B (reqB2 pending), resolve A late -> ignored!
    view.rerender(<BrandHarness company={companyB} sessionKey={2} />);
    await act(async () => {
      reqA2.resolve({ blob: new Blob(['a-late'], { type: 'image/png' }) });
      await reqA2.promise;
    });
    expect(screen.getByTestId('brand-name').textContent).toBe('Company Beta');
    expect(screen.queryByTestId('brand-logo')).toBeNull();

    await act(async () => {
      reqB2.resolve({ blob: new Blob(['b-session-2'], { type: 'image/png' }) });
      await reqB2.promise;
    });
    expect(screen.getByTestId('brand-logo').getAttribute('src')).not.toBe('blob:logo-2');
    expect(screen.getByTestId('brand-logo').getAttribute('src')).toMatch(/^blob:logo-/);
  });

  it('discards an in-flight logo response that resolves after sign-out clears the cache', async () => {
    const req = deferred<{ blob: Blob }>();
    getBlobMock.mockReturnValueOnce(req.promise);

    const view = render(<BrandHarness company={companyA} sessionKey={1} />);
    clearClientBrandLogoCache();
    view.rerender(<BrandHarness company={companyA} enabled={false} sessionKey={null} />);

    const countBefore = objectUrlCount;
    await act(async () => {
      req.resolve({ blob: new Blob(['stale'], { type: 'image/png' }) });
      await req.promise;
    });
    expect(objectUrlCount).toBe(countBefore);
    expect(screen.queryByTestId('brand-logo')).toBeNull();
  });

  it('never lets a late response for an older digest of the same company revoke or evict the current logo URL', async () => {
    const reqOld = deferred<{ blob: Blob }>();
    const reqNew = deferred<{ blob: Blob }>();
    getBlobMock
      .mockReturnValueOnce(reqOld.promise)
      .mockReturnValueOnce(reqNew.promise);

    const companyOld: CompanyStub = { ...companyA, brand_logo_digest: '1111111111111111' };
    const companyNew: CompanyStub = { ...companyA, brand_logo_digest: '2222222222222222' };

    const view = render(<BrandHarness company={companyOld} sessionKey={1} />);
    view.rerender(<BrandHarness company={companyNew} sessionKey={1} />);

    // Newer digest resolves first and renders.
    await act(async () => {
      reqNew.resolve({ blob: new Blob(['new-logo'], { type: 'image/png' }) });
      await reqNew.promise;
    });
    const currentUrl = screen.getByTestId('brand-logo').getAttribute('src');
    expect(currentUrl).toBe('blob:logo-1');
    const urlsBeforeLate = objectUrlCount;

    // Older digest resolves late -> must NOT create an object URL, evict cache, or revoke currentUrl.
    await act(async () => {
      reqOld.resolve({ blob: new Blob(['old-logo'], { type: 'image/png' }) });
      await reqOld.promise;
    });
    expect(revokeSpy).not.toHaveBeenCalledWith(currentUrl);
    expect(objectUrlCount).toBe(urlsBeforeLate);
    expect(screen.getByTestId('brand-logo').getAttribute('src')).toBe(currentUrl);

    // A fresh consumer for the current digest still gets the cached live URL with no redundant fetch.
    const secondView = render(<BrandHarness company={companyNew} sessionKey={1} />);
    expect(secondView.getAllByTestId('brand-logo')[1].getAttribute('src')).toBe(currentUrl);
    expect(getBlobMock).toHaveBeenCalledTimes(2);
  });
});
