// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import type { ReactNode } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { LegalTextIndex, LegalTextVersion } from '@/services/employee-legal-text-api';
import { EmployeeLegalText } from './EmployeeLegalText';

const api = vi.hoisted(() => ({
  index: vi.fn(), createDraft: vi.fn(), updateDraft: vi.fn(), deleteDraft: vi.fn(), publish: vi.fn(),
}));

vi.mock('@/services/employee-legal-text-api', () => ({ employeeLegalTextApi: api }));
vi.mock('@/components/layout/Header', () => ({
  Header: ({ title, description }: { title: string; description?: ReactNode }) => <header><h1>{title}</h1><p>{description}</p></header>,
}));

const version = (overrides: Partial<LegalTextVersion> = {}): LegalTextVersion => ({
  id: 1, kind: 'terms', status: 'published', version_number: 1, label: 'v1', title: 'Employee App Terms',
  body: '## Using the app\n\nBe kind.', review_status: 'approved', review_notes: 'Reviewed by outside counsel on Dec 10',
  effective_at: '2026-12-01T00:00:00Z', published_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z',
  public_path: '/legal/terms/1', created_by: 'Avery Admin', updated_by: 'Avery Admin', published_by: 'Avery Admin',
  ...overrides,
});

const draft = version({
  id: 2, status: 'draft', version_number: null, label: 'Draft', body: '## Using the app\n\nBe kind.',
  review_status: 'pending', review_notes: null, effective_at: null, published_at: null, public_path: null, published_by: null,
});

const index = (overrides: Partial<LegalTextIndex> = {}, versions: LegalTextVersion[] = [version()]): LegalTextIndex => ({
  can_manage: true,
  documents: [
    { kind: 'terms', name: 'Employee App Terms', current_text_id: versions.find((v) => v.status === 'published')?.id ?? null, fallback: null, versions },
    { kind: 'privacy', name: 'Privacy Notice', current_text_id: null, fallback: { source: 'static_page', version: '2026-12-01-draft', status: 'draft', url: '/privacy' }, versions: [] },
    { kind: 'pay_statements', name: 'Pay statement consent', current_text_id: null, fallback: { source: 'disclosure', version: '2026-11-25-draft-1', status: 'draft', title: 'Pay', body: 'Text' }, versions: [] },
    { kind: 'w2gu', name: 'W-2GU consent', current_text_id: null, fallback: null, versions: [] },
  ],
  ...overrides,
});

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

beforeEach(() => {
  vi.resetAllMocks();
});

describe('Employee app legal text page', () => {
  it('shows the version in effect with its review notes, and the fallback for a document never published', async () => {
    api.index.mockResolvedValue(index());
    render(<EmployeeLegalText />);

    const current = await screen.findByRole('region', { name: 'In effect now' });
    expect(within(current).getByText('Employee App Terms v1')).toBeTruthy();
    expect(within(current).getByText('Review complete')).toBeTruthy();
    expect(within(current).getByText(/Reviewed by outside counsel on Dec 10/)).toBeTruthy();

    await userEvent.click(screen.getByRole('tab', { name: 'Privacy Notice' }));
    expect(screen.getByRole('tab', { name: 'Privacy Notice' }).getAttribute('aria-selected')).toBe('true');
    expect(screen.getByText(/Employees see the current page at/).textContent).toContain('/privacy');
  });

  it('starts a draft, saves edits and review notes, and previews the wording', async () => {
    api.index.mockResolvedValueOnce(index()).mockResolvedValue(index({}, [draft, version()]));
    api.createDraft.mockResolvedValue({ text: draft });
    api.updateDraft.mockResolvedValue({ text: draft });
    render(<EmployeeLegalText />);

    await userEvent.click(await screen.findByRole('button', { name: 'Start a new draft' }));
    expect(api.createDraft).toHaveBeenCalledWith('terms');
    const editor = await screen.findByRole('region', { name: 'Draft' });

    const wording = within(editor).getByLabelText('Wording');
    await userEvent.clear(wording);
    await userEvent.type(wording, '## Pay{enter}{enter}- Stubs online');
    await userEvent.type(within(editor).getByLabelText('Reviewed by / review notes (optional)'), 'Sent to counsel');
    expect((within(editor).getByRole('button', { name: 'Publish…' }) as HTMLButtonElement).disabled).toBe(true);

    await userEvent.click(within(editor).getByRole('button', { name: 'Preview' }));
    const preview = within(editor).getByTestId('legal-text-preview');
    expect(within(preview).getByRole('heading', { name: 'Pay' })).toBeTruthy();
    expect(within(preview).getByRole('listitem').textContent).toBe('Stubs online');

    await userEvent.click(within(editor).getByRole('button', { name: 'Save draft' }));
    expect(api.updateDraft).toHaveBeenCalledWith(2, { title: 'Employee App Terms', body: '## Pay\n\n- Stubs online', review_notes: 'Sent to counsel' });
    expect(await screen.findByText('Draft saved.')).toBeTruthy();
  });

  it('takes the server’s tidied wording after a save, so the draft can be published', async () => {
    const tidied = { ...draft, title: 'Employee App Terms', body: '## Pay', updated_at: '2026-12-11T01:00:00Z' };
    api.index.mockResolvedValueOnce(index({}, [draft, version()])).mockResolvedValue(index({}, [tidied, version()]));
    api.updateDraft.mockResolvedValue({ text: tidied });
    render(<EmployeeLegalText />);

    const editor = await screen.findByRole('region', { name: 'Draft' });
    const title = within(editor).getByLabelText('Title');
    await userEvent.clear(title);
    await userEvent.type(title, '  Employee   App Terms  ');
    const wording = within(editor).getByLabelText('Wording');
    await userEvent.clear(wording);
    await userEvent.type(wording, '## Pay{enter}{enter}');
    await userEvent.click(within(editor).getByRole('button', { name: 'Save draft' }));

    await screen.findByText('Draft saved.');
    const saved = screen.getByRole('region', { name: 'Draft' });
    expect((within(saved).getByLabelText('Title') as HTMLInputElement).value).toBe('Employee App Terms');
    expect((within(saved).getByLabelText('Wording') as HTMLTextAreaElement).value).toBe('## Pay');
    expect((within(saved).getByRole('button', { name: 'Publish…' }) as HTMLButtonElement).disabled).toBe(false);
  });

  it('publishes a saved draft with an effective date and review status', async () => {
    api.index.mockResolvedValue(index({}, [draft, version()]));
    api.publish.mockResolvedValue({ text: version({ id: 2, version_number: 2, label: 'v2' }) });
    render(<EmployeeLegalText />);

    const editor = await screen.findByRole('region', { name: 'Draft' });
    await userEvent.click(within(editor).getByRole('button', { name: 'Publish…' }));
    const dialog = await screen.findByRole('dialog', { name: 'Publish Employee App Terms' });
    expect(within(dialog).getByText(/asked to agree at their next sign-in/)).toBeTruthy();
    const date = within(dialog).getByLabelText('Effective date (Guam)') as HTMLInputElement;
    await userEvent.clear(date);
    await userEvent.type(date, '2099-01-15');
    await userEvent.click(within(dialog).getByRole('radio', { name: 'Review is complete' }));
    await userEvent.type(within(dialog).getByLabelText('Reviewed by / review notes (optional)'), 'Reviewed by counsel on Jan 2');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Publish' }));

    expect(api.publish).toHaveBeenCalledWith(2, { effective_on: '2099-01-15', review_status: 'approved', review_notes: 'Reviewed by counsel on Jan 2' });
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(screen.getByText('Employee App Terms published.')).toBeTruthy();
  });

  it('keeps the publish dialog open with the server’s reason when publishing fails', async () => {
    api.index.mockResolvedValue(index({}, [draft, version()]));
    api.publish.mockRejectedValue(new Error('The effective date must be on or after 2099-02-01, when the latest published version takes effect.'));
    render(<EmployeeLegalText />);

    await userEvent.click(within(await screen.findByRole('region', { name: 'Draft' })).getByRole('button', { name: 'Publish…' }));
    const dialog = await screen.findByRole('dialog');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Publish' }));
    expect((await within(dialog).findByRole('alert')).textContent).toContain('on or after 2099-02-01');
    expect(screen.getByRole('dialog')).toBeTruthy();
  });

  it('is read-only for an organization admin', async () => {
    api.index.mockResolvedValue(index({ can_manage: false }, [draft, version()]));
    render(<EmployeeLegalText />);

    expect(await screen.findByText(/Only a platform administrator can change it/)).toBeTruthy();
    const editor = screen.getByRole('region', { name: 'Draft' });
    expect((within(editor).getByLabelText('Wording') as HTMLTextAreaElement).disabled).toBe(true);
    expect(within(editor).queryByRole('button', { name: 'Publish…' })).toBeNull();
    expect(within(editor).queryByRole('button', { name: 'Save draft' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Start a new draft' })).toBeNull();
  });
});
