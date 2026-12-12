// @vitest-environment jsdom

import { useState } from 'react';
import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { TaxPanelErrorBoundary } from './TaxPanelErrorBoundary';

function ExplodingPanel({ shouldThrow }: { shouldThrow: boolean }) {
  if (shouldThrow) throw new Error('Simulated render crash');
  return <p>Healthy panel content</p>;
}

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe('TaxPanelErrorBoundary', () => {
  it('renders children normally when no error occurs', () => {
    render(
      <TaxPanelErrorBoundary>
        <ExplodingPanel shouldThrow={false} />
      </TaxPanelErrorBoundary>,
    );
    expect(screen.getByText('Healthy panel content')).toBeTruthy();
  });

  it('shows a calm recovery card on render error and recovers when Try again is clicked', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => undefined);
    const onRetry = vi.fn();
    const onError = vi.fn();

    function Harness() {
      const [shouldThrow, setShouldThrow] = useState(true);
      return (
        <div>
          <nav aria-label="Tax navigation">Navigation stays visible</nav>
          <TaxPanelErrorBoundary
            onRetry={() => {
              onRetry();
              setShouldThrow(false);
            }}
            onError={onError}
          >
            <ExplodingPanel shouldThrow={shouldThrow} />
          </TaxPanelErrorBoundary>
        </div>
      );
    }

    render(<Harness />);
    expect(screen.getByText('Navigation stays visible')).toBeTruthy();
    expect(screen.getByRole('alert')).toBeTruthy();
    expect(screen.getByRole('heading', { name: 'This section ran into a problem. Nothing was lost.' })).toBeTruthy();
    expect(onError).toHaveBeenCalledTimes(1);

    await userEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(onRetry).toHaveBeenCalledTimes(1);
    expect(screen.getByText('Healthy panel content')).toBeTruthy();
  });

  it('clears the error state automatically when resetKey changes', () => {
    vi.spyOn(console, 'error').mockImplementation(() => undefined);
    const { rerender } = render(
      <TaxPanelErrorBoundary resetKey="2026-12-08">
        <ExplodingPanel shouldThrow />
      </TaxPanelErrorBoundary>,
    );
    expect(screen.getByRole('alert')).toBeTruthy();

    rerender(
      <TaxPanelErrorBoundary resetKey="2026-12-09">
        <ExplodingPanel shouldThrow={false} />
      </TaxPanelErrorBoundary>,
    );
    expect(screen.getByText('Healthy panel content')).toBeTruthy();
  });
});
