// @vitest-environment jsdom
import { afterEach, describe, expect, it } from 'vitest';
import { act, cleanup, render, screen } from '@testing-library/react';
import { lazyPage } from './PageLoader';

afterEach(cleanup);

describe('lazyPage', () => {
  it('shows the page shell while the page code loads, then the page', async () => {
    let resolve!: (module: { default: () => React.ReactElement }) => void;
    const Page = lazyPage(() => new Promise((done) => { resolve = done; }));
    render(<Page />);
    expect(screen.getByRole('status').textContent).toBe('Loading workspace');
    await act(async () => resolve({ default: () => <h1>Employees</h1> }));
    expect(screen.getByRole('heading', { name: 'Employees' })).toBeTruthy();
    expect(screen.queryByRole('status')).toBeNull();
  });
});
