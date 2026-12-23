// @vitest-environment node
import { afterEach, describe, expect, it, vi } from 'vitest';
import { DEFAULT_UPLOAD_LIMITS, submitTaxIntake, uploadIntakeDocument, UPLOAD_TOKEN_HEADER } from './submit-tax-intake';

const API = 'https://api.example.test/api/v1';
const SUBMISSION_ID = '5f0c2a52-8e0f-4a4e-9a51-0d8b1d7f6c11';
const limits = { ...DEFAULT_UPLOAD_LIMITS, files_remaining: 14, bytes_remaining: 90 * 1024 * 1024 };

describe('submitTaxIntake (#991)', () => {
  afterEach(() => vi.restoreAllMocks());

  it('posts the questionnaire without cookies and keeps the receipt only in the result', async () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockResolvedValue(Response.json({
      submission: { id: SUBMISSION_ID, status: 'received', upload_token: 'signed-token', upload_token_expires_at: '2026-12-13T00:00:00Z', upload_limits: DEFAULT_UPLOAD_LIMITS },
    }, { status: 201 }));

    await expect(submitTaxIntake({ first_name: 'Dana' }, undefined, API)).resolves.toEqual({
      kind: 'received', receipt: { submissionId: SUBMISSION_ID, uploadToken: 'signed-token', uploadLimits: DEFAULT_UPLOAD_LIMITS },
    });
    const [url, init] = fetchMock.mock.calls[0];
    expect(url).toBe(`${API}/public/tax_intake/submissions`);
    expect(init).toMatchObject({ method: 'POST', credentials: 'omit' });
    expect(new Headers(init?.headers).get('Authorization')).toBeNull();
    expect(JSON.parse(String(init?.body))).toEqual({ submission: { first_name: 'Dana' } });
  });

  it('sends the front-desk tablet code only when one is given (#1531)', async () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockResolvedValue(Response.json({}, { status: 503 }));

    await submitTaxIntake({}, undefined, API, 'tablet-code--sig');
    await submitTaxIntake({}, undefined, API);
    expect(new Headers(fetchMock.mock.calls[0][1]?.headers).get('X-Tax-Intake-Office-Token')).toBe('tablet-code--sig');
    expect(new Headers(fetchMock.mock.calls[1][1]?.headers).get('X-Tax-Intake-Office-Token')).toBeNull();
  });

  it('returns the invalid field names from a 422', async () => {
    vi.spyOn(globalThis, 'fetch').mockResolvedValue(Response.json({ code: 'tax_intake_invalid', fields: ['email', 7] }, { status: 422 }));
    await expect(submitTaxIntake({}, undefined, API)).resolves.toEqual({ kind: 'invalid', fields: ['email'] });
  });

  it('reports a 413 as answers too long, and anything else as unavailable', async () => {
    vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce(Response.json({}, { status: 413 }));
    await expect(submitTaxIntake({}, undefined, API)).resolves.toEqual({ kind: 'too_large' });
    for (const status of [403, 404, 429, 503]) {
      vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce(Response.json({ code: 'x' }, { status }));
      await expect(submitTaxIntake({}, undefined, API)).resolves.toEqual({ kind: 'unavailable' });
    }
    vi.spyOn(globalThis, 'fetch').mockRejectedValueOnce(new TypeError('offline'));
    await expect(submitTaxIntake({}, undefined, API)).resolves.toEqual({ kind: 'unavailable' });
  });
});

describe('uploadIntakeDocument (#991)', () => {
  afterEach(() => vi.restoreAllMocks());
  const receipt = { submissionId: SUBMISSION_ID, uploadToken: 'signed-token' };
  const file = new File(['%PDF-1.4'], 'w2.pdf', { type: 'application/pdf' });

  it('sends the file with the submission-bound token header and no cookies', async () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockResolvedValue(Response.json({
      document: { id: 4, filename: 'w2.pdf', byte_size: 8, category: 'w2', scan_status: 'pending' }, upload_limits: limits,
    }, { status: 201 }));

    await expect(uploadIntakeDocument(receipt, file, 'w2', undefined, API)).resolves.toEqual({
      kind: 'uploaded', document: { id: 4, filename: 'w2.pdf', byte_size: 8, category: 'w2', scan_status: 'pending' }, limits,
    });
    const [url, init] = fetchMock.mock.calls[0];
    expect(url).toBe(`${API}/public/tax_intake/submissions/${SUBMISSION_ID}/documents`);
    expect(init).toMatchObject({ method: 'POST', credentials: 'omit' });
    expect(new Headers(init?.headers).get(UPLOAD_TOKEN_HEADER)).toBe('signed-token');
    const body = init?.body as FormData;
    expect(body.get('category')).toBe('w2');
    expect((body.get('file') as File).name).toBe('w2.pdf');
  });

  it('tells a full intake, a refused file, a closed token, and an outage apart', async () => {
    vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce(Response.json({ code: 'tax_intake_upload_limit', upload_limits: { ...limits, files_remaining: 0 } }, { status: 422 }));
    await expect(uploadIntakeDocument(receipt, file, 'w2', undefined, API)).resolves.toEqual({ kind: 'limit', limits: { ...limits, files_remaining: 0 } });

    vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce(Response.json({ code: 'tax_intake_invalid', error: 'The file must be a PDF, PNG or JPEG' }, { status: 422 }));
    await expect(uploadIntakeDocument(receipt, file, 'w2', undefined, API)).resolves.toEqual({ kind: 'rejected', message: 'The file must be a PDF, PNG or JPEG.' });

    vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce(Response.json({ code: 'tax_intake_upload_closed' }, { status: 403 }));
    await expect(uploadIntakeDocument(receipt, file, 'w2', undefined, API)).resolves.toEqual({ kind: 'closed' });

    vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce(Response.json({ code: 'tax_intake_uploads_unavailable' }, { status: 503 }));
    await expect(uploadIntakeDocument(receipt, file, 'w2', undefined, API)).resolves.toEqual({ kind: 'unavailable' });
  });
});
