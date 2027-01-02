// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import api, { ApiError } from '@/services/api';
import { PracticeAs } from './PracticeAs';

const person = (id: string, type: 'client' | 'employee', name: string, extra = {}) => ({ id, type, name, detail: null, available: true, reason: null, ...extra });
const people = {
  company: { id: 14, name: 'Harbor Finch Kitchen' },
  managers: [person('2', 'client', 'Marisol Example', { detail: 'Manager' })],
  employees: [person('31', 'employee', 'Tomas Example'), person('32', 'employee', 'Ines Example', { available: false, reason: 'No login yet' })],
  contractors: [],
  employee_app_note: null,
};
const tab = { opener: {} as unknown, location: { replace: vi.fn() }, close: vi.fn() };

beforeEach(() => {
  tab.opener = {};
  vi.spyOn(api, 'get').mockResolvedValue(people);
  vi.spyOn(window, 'open').mockReturnValue(tab as unknown as Window);
});
afterEach(() => { cleanup(); vi.restoreAllMocks(); tab.location.replace.mockReset(); tab.close.mockReset(); });

const show = () => render(<PracticeAs companyId={14} companyName="Harbor Finch Kitchen" />);

describe('Practice as…', () => {
  it('opens a manager in a new tab with one click, the pass in the fragment only', async () => {
    const post = vi.spyOn(api, 'post').mockResolvedValue({ pass: 'practice_x', employee_url: null });
    show();
    await userEvent.click(await screen.findByRole('button', { name: /Marisol Example/ }));
    await waitFor(() => expect(tab.location.replace).toHaveBeenCalledWith(`${window.location.origin}/app#practice=practice_x`));
    expect(post).toHaveBeenCalledWith('/auth/practice_session', { target_type: 'client', target_id: '2' }, { companyId: 14 });
    expect(tab.opener).toBeNull();
  });

  it('opens an employee at their company’s own address', async () => {
    vi.spyOn(api, 'post').mockResolvedValue({ pass: 'practice_x', employee_url: 'https://harbor-finch.example.com' });
    show();
    await userEvent.click(await screen.findByRole('button', { name: /Tomas Example/ }));
    await waitFor(() => expect(tab.location.replace).toHaveBeenCalledWith('https://harbor-finch.example.com/#practice=practice_x'));
  });

  it('groups people, leaves out empty groups, and says why someone can’t be opened', async () => {
    show();
    const employees = await screen.findByRole('list', { name: 'Employees' });
    expect(within(employees).getByText('Ines Example').closest('li')?.textContent).toContain('No login yet');
    expect(screen.queryByRole('button', { name: /Ines Example/ })).toBeNull();
    expect(screen.queryByRole('heading', { name: 'Contractors' })).toBeNull();
  });

  it('searches one company by name', async () => {
    show();
    await userEvent.type(await screen.findByLabelText('Find a person'), 'mari');
    await waitFor(() => expect(api.get).toHaveBeenLastCalledWith('/auth/practice_session/targets', { q: 'mari' }, expect.objectContaining({ companyId: 14 })));
  });

  it('closes the tab and says what went wrong when the server refuses', async () => {
    vi.spyOn(api, 'post').mockRejectedValue(new ApiError('Forbidden', 403, undefined, {}));
    show();
    await userEvent.click(await screen.findByRole('button', { name: /Marisol Example/ }));
    expect((await screen.findByRole('alert')).textContent).toBe('Sign in with your two-step code first, then try again.');
    expect(tab.close).toHaveBeenCalledOnce();
  });

  it('starts nothing when the browser blocks the tab', async () => {
    vi.mocked(window.open).mockReturnValue(null);
    const post = vi.spyOn(api, 'post');
    show();
    await userEvent.click(await screen.findByRole('button', { name: /Marisol Example/ }));
    expect((await screen.findByRole('alert')).textContent).toMatch(/Allow pop-ups/);
    expect(post).not.toHaveBeenCalled();
  });
});
