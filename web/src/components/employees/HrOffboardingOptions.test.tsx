// @vitest-environment jsdom
import { cleanup, render as rtlRender, screen, waitFor, type RenderOptions } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import api, { ApiError } from '@/services/api';
import HrOffboardingOptions from './HrOffboardingOptions';
import { FeedbackProvider } from '@/components/ui/action-feedback';
const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) => rtlRender(ui, { wrapper: FeedbackProvider, ...options });

vi.mock('@/services/api', async importOriginal => ({
  ...await importOriginal<typeof import('@/services/api')>(),
  default: { get: vi.fn(), patch: vi.fn() },
}));

const options = { can_manage_offboarding: true, property_items: ['Laptop'], support_order_owner: 'client' };
const path = '/admin/companies/7/hr_offboarding_options';
const propertyField = () => screen.getByLabelText<HTMLTextAreaElement>(/Company property to collect/);

describe('HrOffboardingOptions', () => {
  beforeEach(() => vi.resetAllMocks());
  afterEach(cleanup);

  it('uses route company settings and replaces the draft with the server-normalized response', async () => {
    vi.mocked(api.get).mockResolvedValue(options);
    vi.mocked(api.patch).mockResolvedValue({ ...options, property_items: ['Badge'], support_order_owner: 'cornerstone' });
    const user = userEvent.setup();
    render(<HrOffboardingOptions companyId={7} />);

    const form = await screen.findByRole('form', { name: 'Offboarding settings' });
    expect(form).toBeTruthy();
    expect(api.get).toHaveBeenCalledWith(path, undefined, { companyId: 7, signal: expect.any(AbortSignal) });
    expect(propertyField().value).toBe('Laptop');
    await user.clear(propertyField());
    await user.type(propertyField(), ' Badge {enter}Badge');
    await user.selectOptions(screen.getByLabelText(/Support order/), 'cornerstone');
    await user.click(screen.getByRole('button', { name: 'Save offboarding settings' }));

    expect(api.patch).toHaveBeenCalledWith(path,
      { property_items: [' Badge ', 'Badge'], support_order_owner: 'cornerstone' }, { companyId: 7 });
    expect((await screen.findByRole('status')).textContent).toContain('Offboarding settings saved.');
    expect(propertyField().value).toBe('Badge');
    expect(screen.getByLabelText<HTMLSelectElement>(/Support order/).value).toBe('cornerstone');
  });

  it('hides settings when the route company response denies access', async () => {
    vi.mocked(api.get).mockResolvedValue({ ...options, can_manage_offboarding: false });
    const { container } = render(<HrOffboardingOptions companyId={7} />);
    await waitFor(() => expect(api.get).toHaveBeenCalled());
    expect(container.innerHTML).toBe('');
  });

  it('preserves the draft when the save fails and allows a retry', async () => {
    vi.mocked(api.get).mockResolvedValue(options);
    vi.mocked(api.patch)
      .mockRejectedValueOnce(new ApiError('Could not save fixture', 422))
      .mockResolvedValueOnce({ ...options, property_items: ['Badge'] });
    const user = userEvent.setup();
    render(<HrOffboardingOptions companyId={7} />);
    const save = await screen.findByRole('button', { name: 'Save offboarding settings' });
    await user.clear(propertyField());
    await user.type(propertyField(), 'Badge');
    await user.click(save);
    expect((await screen.findByRole('alert')).textContent).toContain('Could not save fixture');
    expect(propertyField().value).toBe('Badge');
    await user.click(save);
    expect(await screen.findByRole('status')).toBeTruthy();
    expect(screen.queryByRole('alert')).toBeNull();
  });
});
