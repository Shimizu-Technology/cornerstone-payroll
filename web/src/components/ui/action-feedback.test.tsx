// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { useState, type ReactElement } from 'react';
import { MemoryRouter, Route, Routes, useNavigate } from 'react-router';
import { ActionFeedback, FeedbackProvider, pageHeaderClearance, useFeedback, useFeedbackState } from './action-feedback';
import { Dialog, DialogContent, DialogTitle } from './dialog';

afterEach(() => { cleanup(); vi.useRealTimers(); vi.restoreAllMocks(); });

function NotifyButton({ tone = 'error' }: { tone?: 'error' | 'success' }) {
  const { notify } = useFeedback();
  return <button onClick={() => notify({ tone, message: 'Saved action result' })}>Notify</button>;
}

describe('shared action feedback', () => {
  it('adds no general advice under an error that brings its own body', () => {
    let notify: ReturnType<typeof useFeedback>['notify'] = () => {};
    function Capture() { notify = useFeedback().notify; return null; }
    render(<FeedbackProvider><Capture /></FeedbackProvider>);
    act(() => notify({ tone: 'error', message: 'The server refused this.', children: <p>Payment is on hold. Ask an administrator.</p> }));
    expect(screen.getByText('Payment is on hold. Ask an administrator.')).toBeTruthy();
    expect(screen.queryByText('What to do:')).toBeNull();
    act(() => notify({ tone: 'error', message: 'Something else went wrong.' }));
    expect(screen.getByText('What to do:')).toBeTruthy();
  });

  it('dismisses only the caller\'s own copy of a shared error message', () => {
    function Source({ label }: { label: string }): ReactElement {
      const { notify, dismiss } = useFeedback();
      return <>
        <button onClick={() => notify({ tone: 'error', message: 'Could not reach the server.' })}>Fail {label}</button>
        <button onClick={() => dismiss({ tone: 'error', message: 'Could not reach the server.' })}>Recover {label}</button>
      </>;
    }
    render(<FeedbackProvider><Source label="A" /><Source label="B" /></FeedbackProvider>);
    fireEvent.click(screen.getByRole('button', { name: 'Fail A' }));
    fireEvent.click(screen.getByRole('button', { name: 'Fail B' }));
    expect(screen.getAllByText('Could not reach the server.')).toHaveLength(1);
    fireEvent.click(screen.getByRole('button', { name: 'Recover A' }));
    expect(screen.getByText('Could not reach the server.')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Recover B' }));
    expect(screen.queryByText('Could not reach the server.')).toBeNull();
  });

  it.each(['component', 'imperative'])('shows one maintenance notice and retains the form (%s feedback)', async (style) => {
    const { departmentsApi } = await import('@/services/api');
    const message = 'Payroll is in a short maintenance window. Changes are paused.';
    vi.spyOn(globalThis, 'fetch').mockImplementation(async () => new Response(
      JSON.stringify({ code: 'write_maintenance', error: message }),
      { status: 503 },
    ));
    function Form() {
      const [error, setError] = useState('');
      const { notify } = useFeedback();
      return <form onSubmit={(event) => {
        event.preventDefault();
        const form = event.currentTarget;
        const name = String(new FormData(form).get('department'));
        void departmentsApi.create({ name, company_id: 1 }).then(() => form.reset()).catch((error: Error) => {
          if (style === 'imperative') notify({ tone: 'error', message: error.message });
          else setError(error.message);
        });
      }}>
        <label>Department<input name="department" /></label>
        <button type="submit">Save</button>
        {error && <ActionFeedback tone="error" message={error}><p>{error}</p></ActionFeedback>}
      </form>;
    }
    render(<FeedbackProvider><Form /></FeedbackProvider>);

    const name = screen.getByRole<HTMLInputElement>('textbox', { name: 'Department' });
    fireEvent.change(name, { target: { value: 'Operations' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save' }));

    expect((await screen.findByRole('status')).textContent).toContain(message);
    expect(screen.getAllByText(message)).toHaveLength(1);
    expect(screen.queryByRole('alert')).toBeNull();
    expect(name.value).toBe('Operations');
  });

  it('keeps all passive read receipts silent', async () => {
    const { adminClientDocumentsApi, adminPortalThreadsApi, clientDocumentsApi, clientPortalThreadsApi } = await import('@/services/api');
    const { adminPayrollSubmissionsApi } = await import('@/services/payrollSubmissions');
    const fetch = vi.spyOn(globalThis, 'fetch').mockImplementation(async () => new Response(
      JSON.stringify({ code: 'write_maintenance', error: 'Maintenance' }),
      { status: 503, headers: { 'Retry-After': '75' } },
    ));
    render(<FeedbackProvider>{null}</FeedbackProvider>);
    const display = { foreground: true as const, displayed_message_ids: [6], display_token: 'display' };

    await act(async () => {
      for (const operation of [
        () => adminClientDocumentsApi.opened(4),
        () => clientDocumentsApi.opened(4),
        () => adminPortalThreadsApi.markRead(4, display),
        () => clientPortalThreadsApi.markRead(4, display),
        () => adminPayrollSubmissionsApi.seen('4', 6),
      ]) {
        await expect(operation()).rejects.toMatchObject({ isWriteMaintenance: true, retryAfterMs: 75_000 });
      }
    });

    expect(fetch).toHaveBeenCalledTimes(5);
    expect(screen.queryByRole('status')).toBeNull();
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('keeps background ticket failures quiet and passes along the retry interval', async () => {
    const { authApi } = await import('@/services/api');
    vi.spyOn(globalThis, 'fetch').mockResolvedValue(new Response(
      JSON.stringify({ code: 'write_maintenance', error: 'Maintenance' }),
      { status: 503, headers: { 'Retry-After': '75' } },
    ));
    render(<FeedbackProvider>{null}</FeedbackProvider>);

    await expect(authApi.createCableTicket(1)).rejects.toMatchObject({ status: 503, retryAfterMs: 75_000 });
    expect(screen.queryByRole('status')).toBeNull();
  });

  it('keeps a failed legacy check action above its still-open overlay', async () => {
    const { checksApi } = await import('@/services/api');
    const { VoidCheckModal } = await import('@/components/payroll/VoidCheckModal');
    vi.spyOn(checksApi, 'void').mockRejectedValue(new Error('Synthetic check action failed'));
    render(<FeedbackProvider><VoidCheckModal item={{ id: 4, check_number: '1001', employee_name: 'Synthetic Example', net_pay: 10 } as import('@/types').CheckItem} onClose={() => undefined} onComplete={async () => undefined} /></FeedbackProvider>);
    fireEvent.change(screen.getByRole('textbox'), { target: { value: 'Synthetic damaged check' } });
    fireEvent.click(screen.getByRole('button', { name: 'Void Check' }));
    await waitFor(() => expect(screen.getByRole('alert').textContent).toContain('Synthetic check action failed'));
    const layer = (element: Element) => Number(element.className.match(/z-\[(\d+)\]/)?.[1]);
    const modal = screen.getByRole('heading', { name: 'Void Check #1001' }).closest('.fixed')!;
    expect(layer(document.querySelector('[data-feedback-portal]')!)).toBeGreaterThan(layer(modal));
    expect(screen.getByRole('button', { name: 'Cancel' })).toBeTruthy();
  });

  it('reannounces an identical failed attempt without clearing the source validation state', () => {
    function RepeatedValidation() {
      const [error, setError, attempt] = useFeedbackState<string | null>(null);
      return <><p data-testid="validation-state">{error ? 'blocked' : 'clear'}</p><button onClick={() => setError('Choose a pay date')}>Save</button><button onClick={() => setError(null)}>Resolve</button>{error && <ActionFeedback tone="error" message={error} retryKey={attempt}><p>{error}</p><a href="/settings">Review settings</a></ActionFeedback>}</>;
    }
    render(<FeedbackProvider><RepeatedValidation /></FeedbackProvider>);
    fireEvent.click(screen.getByRole('button', { name: 'Save' }));
    fireEvent.click(screen.getByRole('button', { name: 'Dismiss notification', description: /Choose a pay date/ }));
    expect(screen.queryByRole('alert')).toBeNull();
    expect(screen.getByTestId('validation-state').textContent).toBe('blocked');
    fireEvent.click(screen.getByRole('button', { name: 'Save' }));
    expect(screen.getAllByRole('alert')).toHaveLength(1);
    expect(screen.getByRole('link', { name: 'Review settings' })).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Resolve' }));
    expect(screen.queryByRole('alert')).toBeNull();
    expect(screen.getByTestId('validation-state').textContent).toBe('clear');
  });

  it('deduplicates simple sources without republishing dismissed errors on rerender', () => {
    const view = () => <FeedbackProvider><ActionFeedback tone="error" message="Could not save" /><ActionFeedback tone="error" message="Could not save" /></FeedbackProvider>;
    const { rerender } = render(view());
    expect(screen.getAllByRole('alert')).toHaveLength(1);
    fireEvent.click(screen.getByRole('button', { name: 'Dismiss notification', description: 'Could not save' }));
    rerender(view());
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('preserves separate forms rich recovery content and ignores changing child identity', () => {
    const view = (detail: string) => <FeedbackProvider><ActionFeedback tone="error" message="Could not save"><button>{detail}</button></ActionFeedback><ActionFeedback tone="error" message="Could not save"><a href="/review">Review the other form</a></ActionFeedback></FeedbackProvider>;
    const { rerender } = render(view('Retry first form'));
    expect(screen.getAllByRole('alert')).toHaveLength(2);
    rerender(view('Retry updated first form'));
    expect(screen.getAllByRole('alert')).toHaveLength(2);
    expect(screen.getByRole('button', { name: 'Retry updated first form' })).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Review the other form' })).toBeTruthy();
  });

  it('replaces a previous imperative failure with the successful retry result', () => {
    function Retry() {
      const { notify } = useFeedback();
      return <><button onClick={() => notify({ tone: 'error', message: 'Could not save' })}>Fail</button><button onClick={() => notify({ tone: 'success', message: 'Saved successfully' })}>Retry</button></>;
    }
    render(<FeedbackProvider><Retry /></FeedbackProvider>);
    fireEvent.click(screen.getByRole('button', { name: 'Fail' }));
    expect(screen.getByRole('alert')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Retry' }));
    expect(screen.queryByRole('alert')).toBeNull();
    expect(screen.getByRole('status').textContent).toContain('Saved successfully');
  });

  it('ignores a stale notification callback after company switch without discarding new-company feedback', () => {
    let latestNotify: ReturnType<typeof useFeedback>['notify'] | undefined;
    function Capture() { latestNotify = useFeedback().notify; return null; }
    const view = (scope: string) => <FeedbackProvider scopeKey={scope}><Capture /></FeedbackProvider>;
    const { rerender } = render(view('company6'));
    const staleNotify = latestNotify;
    rerender(view('company7'));
    act(() => latestNotify?.({ tone: 'success', message: 'New company saved' }));
    act(() => staleNotify?.({ tone: 'error', message: 'Old company failed late' }));
    expect(screen.getByRole('status').textContent).toContain('New company saved');
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('keeps errors until dismissal or resolution, and permits the same error on a subsequent retry', () => {
    vi.useFakeTimers();
    const view = (message: string) => <FeedbackProvider>{message && <ActionFeedback tone="error" message={message} />}</FeedbackProvider>;
    const { rerender } = render(view('Could not save'));
    act(() => vi.advanceTimersByTime(60_000));
    expect(screen.getByRole('alert').textContent).toContain('Could not save');
    fireEvent.click(screen.getByRole('button', { name: 'Dismiss notification', description: 'Could not save' }));
    rerender(view(''));
    rerender(view('Could not save'));
    expect(screen.getByRole('alert').textContent).toContain('Could not save');
    rerender(view(''));
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('preserves a successful save across navigation and expires it after ten readable seconds', () => {
    vi.useFakeTimers();
    function SavePage() {
      const { notify } = useFeedback();
      const navigate = useNavigate();
      return <button onClick={() => { notify({ tone: 'success', message: 'Employee updated.' }); navigate('/employee'); }}>Save employee</button>;
    }
    render(<MemoryRouter><FeedbackProvider><Routes><Route path="/" element={<SavePage />} /><Route path="/employee" element={<p>Employee record</p>} /></Routes></FeedbackProvider></MemoryRouter>);
    fireEvent.click(screen.getByRole('button', { name: 'Save employee' }));
    expect(screen.getByText('Employee record')).toBeTruthy();
    const toast = screen.getByRole('status');
    act(() => vi.advanceTimersByTime(4_000));
    fireEvent.mouseEnter(toast);
    act(() => vi.advanceTimersByTime(20_000));
    expect(screen.getByRole('status').textContent).toContain('Employee updated.');
    fireEvent.mouseLeave(toast);
    const close = screen.getByRole('button', { name: 'Dismiss notification', description: 'Employee updated.' });
    fireEvent.focus(close);
    act(() => vi.advanceTimersByTime(20_000));
    expect(screen.getByRole('status')).toBeTruthy();
    fireEvent.blur(close);
    act(() => vi.advanceTimersByTime(5_999));
    expect(screen.getByRole('status')).toBeTruthy();
    act(() => vi.advanceTimersByTime(1));
    expect(screen.queryByRole('status')).toBeNull();
  });

  it('restarts the lifetime of a repeated success without showing a second toast', () => {
    vi.useFakeTimers();
    render(<FeedbackProvider><NotifyButton tone="success" /></FeedbackProvider>);
    fireEvent.click(screen.getByRole('button', { name: 'Notify' }));
    act(() => vi.advanceTimersByTime(9_000));
    fireEvent.click(screen.getByRole('button', { name: 'Notify' }));
    expect(screen.getAllByRole('status')).toHaveLength(1);
    act(() => vi.advanceTimersByTime(9_999));
    expect(screen.getByRole('status').textContent).toContain('Saved action result');
    act(() => vi.advanceTimersByTime(1));
    expect(screen.queryByRole('status')).toBeNull();
  });

  it('retains a declarative success when its source unmounts', () => {
    const view = (visible: boolean) => <FeedbackProvider>{visible && <ActionFeedback tone="success" message="Settings saved." />}</FeedbackProvider>;
    const { rerender } = render(view(true));
    rerender(view(false));
    expect(screen.getByRole('status').textContent).toContain('Settings saved.');
  });

  it('clears feedback when changing company or signing out', () => {
    const view = (scope: string) => <FeedbackProvider key={scope} scopeKey={scope}><NotifyButton /></FeedbackProvider>;
    const { rerender } = render(view('leon:company6'));
    fireEvent.click(screen.getByRole('button', { name: 'Notify' }));
    expect(screen.getByRole('alert')).toBeTruthy();
    rerender(view('leon:company7'));
    expect(screen.queryByRole('alert')).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Notify' }));
    rerender(view('signed-out'));
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('keeps modal errors outside inert background, announces them, and includes dismiss in the modal keyboard cycle', () => {
    vi.useFakeTimers();
    vi.spyOn(HTMLElement.prototype, 'offsetParent', 'get').mockImplementation(function (this: HTMLElement) { return this.parentElement; });
    render(<FeedbackProvider><Dialog open onOpenChange={() => undefined}><DialogContent><DialogTitle>Save profile</DialogTitle><NotifyButton /><button>Cancel</button></DialogContent></Dialog></FeedbackProvider>);
    act(() => vi.advanceTimersByTime(20));
    const notify = screen.getByRole('button', { name: 'Notify' });
    notify.focus();
    fireEvent.click(notify);
    expect(document.activeElement).toBe(notify);
    expect(document.querySelector('[data-feedback-portal]')?.hasAttribute('inert')).toBe(false);
    expect(screen.getByRole('alert').textContent).toContain('Saved action result');
    const cancel = screen.getByRole('button', { name: 'Cancel' });
    cancel.focus();
    fireEvent.keyDown(cancel, { key: 'Tab' });
    const dismiss = screen.getByRole('button', { name: 'Dismiss notification', description: 'Saved action result' });
    expect(document.activeElement).toBe(dismiss);
    fireEvent.keyDown(dismiss, { key: 'Tab' });
    expect(document.activeElement).toBe(notify);
    dismiss.focus();
    fireEvent.click(dismiss);
    expect(document.activeElement).toBe(screen.getByRole('dialog'));
  });

  it('preserves the original message and adds recovery steps; standalone components have an inline fallback', () => {
    const { unmount } = render(<FeedbackProvider><ActionFeedback tone="error" message="New-hire documents are missing" /></FeedbackProvider>);
    expect(screen.getByRole('alert').textContent).toContain('New-hire documents are missing');
    expect(screen.getByRole('alert').textContent).toContain('Manage documents');
    unmount();
    render(<ActionFeedback tone="error" message="Could not save">Source detail</ActionFeedback>);
    expect(screen.getByRole('alert').textContent).toBe('Source detail');
  });

  describe('placement below the page header', () => {
    const headerAt = (header: HTMLElement, bottom: number, height = 120) => {
      vi.spyOn(header, 'getBoundingClientRect').mockReturnValue({ top: bottom - height, bottom, height, left: 0, right: 1280, width: 1280, x: 0, y: bottom - height, toJSON: () => ({}) });
    };
    const clearance = () => (document.querySelector('[data-feedback-portal]') as HTMLElement).style.getPropertyValue('--feedback-header-clearance');

    it('opens toasts below the header that is on screen, and follows it as it scrolls away', () => {
      vi.useFakeTimers();
      render(<FeedbackProvider><div data-page-header><h1>Saved payees &amp; templates</h1><button>Add payee</button></div><NotifyButton tone="success" /></FeedbackProvider>);
      const header = document.querySelector<HTMLElement>('[data-page-header]')!;
      headerAt(header, 164);
      fireEvent.click(screen.getByRole('button', { name: 'Notify' }));
      expect(clearance()).toBe('164px');
      // Scrolled partly off screen.
      headerAt(header, 40);
      fireEvent.scroll(window);
      // Measured once per frame.
      act(() => { vi.advanceTimersToNextFrame(); });
      expect(clearance()).toBe('40px');
      // A new page's header, which no event announces.
      headerAt(header, 210);
      act(() => { vi.advanceTimersByTime(300); });
      expect(clearance()).toBe('210px');
    });

    it('keeps the usual place with no header, or one reaching past half the screen', () => {
      expect(pageHeaderClearance()).toBe(0);
      const header = document.createElement('div');
      header.setAttribute('data-page-header', '');
      document.body.append(header);
      headerAt(header, window.innerHeight * 0.75);
      expect(pageHeaderClearance()).toBe(0);
      headerAt(header, 0);
      expect(pageHeaderClearance()).toBe(0);
      headerAt(header, 99.2);
      expect(pageHeaderClearance()).toBe(100);
      header.remove();
    });

    it('stops checking once no toast is showing', () => {
      vi.useFakeTimers();
      const clear = vi.spyOn(window, 'clearInterval');
      render(<FeedbackProvider><NotifyButton tone="success" /></FeedbackProvider>);
      fireEvent.click(screen.getByRole('button', { name: 'Notify' }));
      fireEvent.click(screen.getByRole('button', { name: 'Dismiss notification' }));
      expect(clear).toHaveBeenCalled();
    });
  });
});
