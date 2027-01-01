// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { SavedTaxIdField } from './SavedTaxIdField';

const revealTaxId = vi.hoisted(() => vi.fn());
vi.mock('@/services/api', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/api')>(), employeesApi: { revealTaxId },
}));

const answer = { data: { field: 'ssn', tax_id: '900701234' } };
const box = (): HTMLInputElement => screen.getByRole('textbox') as HTMLInputElement;
const press = (name: string): void => { fireEvent.click(screen.getByRole('button', { name: `${name} Social Security number` })); };
const onChange = vi.fn();
const formatSSN = (digits: string): string => digits.replace(/(\d{3})(\d{2})(\d{4})/, '$1-$2-$3');
function open() {
  return render(<SavedTaxIdField id="saved" employeeId={7} companyId={3} field="ssn" name="Social Security number"
    lastFour="1234" format={formatSSN} onChange={onChange} />);
}

beforeEach(() => { vi.clearAllMocks(); revealTaxId.mockResolvedValue(answer); });
afterEach(cleanup);

it('shows the last four and asks for the number only when someone presses Show', async () => {
  open();
  expect(box().value).toBe('•••-••-1234');
  expect(box().readOnly).toBe(true);
  expect(revealTaxId).not.toHaveBeenCalled();
  press('Show');
  await waitFor(() => expect(box().value).toBe('900-70-1234'));
  expect(box().readOnly).toBe(true);
  expect(revealTaxId).toHaveBeenCalledExactlyOnceWith(7, 'ssn', 3, expect.any(AbortSignal));
});

it('forgets the number on Hide, so showing it again is another recorded view', async () => {
  open();
  press('Show');
  await waitFor(() => expect(box().value).toBe('900-70-1234'));
  press('Hide');
  expect(box().value).toBe('•••-••-1234');
  press('Show');
  await waitFor(() => expect(box().value).toBe('900-70-1234'));
  expect(revealTaxId).toHaveBeenCalledTimes(2);
});

it('keeps the number covered and says why when the view could not be recorded', async () => {
  const reason = "The number can't be shown because the view couldn't be recorded. Try again.";
  revealTaxId.mockRejectedValueOnce(new Error(reason));
  open();
  press('Show');
  expect(await screen.findByText(reason)).toBeTruthy();
  expect(box().value).toBe('•••-••-1234');
  press('Show');
  await waitFor(() => expect(box().value).toBe('900-70-1234'));
  expect(screen.queryByText(reason)).toBeNull();
});

it('asks once while an answer is on its way', () => {
  revealTaxId.mockReturnValue(new Promise(() => {}));
  open();
  press('Show');
  press('Show');
  expect(revealTaxId).toHaveBeenCalledOnce();
});

it('covers the number when the page is left, even if the browser keeps the page', async () => {
  open();
  press('Show');
  await waitFor(() => expect(box().value).toBe('900-70-1234'));
  act(() => { window.dispatchEvent(new Event('pagehide')); });
  expect(box().value).toBe('•••-••-1234');
});

it('drops an answer that arrives after the person left', async () => {
  let arrive: (value: unknown) => void = () => {};
  revealTaxId.mockReturnValue(new Promise((resolve) => { arrive = resolve; }));
  open();
  press('Show');
  const signal = revealTaxId.mock.calls[0][3] as AbortSignal;
  act(() => { window.dispatchEvent(new Event('pagehide')); });
  expect(signal.aborted).toBe(true);
  await act(async () => { arrive(answer); });
  expect(box().value).toBe('•••-••-1234');
});

it('stops asking when the field goes away', () => {
  revealTaxId.mockReturnValue(new Promise(() => {}));
  const { unmount } = open();
  press('Show');
  unmount();
  expect((revealTaxId.mock.calls[0][3] as AbortSignal).aborted).toBe(true);
});
