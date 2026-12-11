// @vitest-environment jsdom
import { afterEach, describe, expect, it } from 'vitest';
import { act, cleanup, render, screen } from '@testing-library/react';
import type { ReactElement } from 'react';
import { lazyPage } from './PageLoader';

afterEach(cleanup);

describe('lazyPage', () => {
  it('shows the page shell while the page code loads, then the page', async () => {
    type Module = { default: () => ReactElement };
    let resolve!: (module: Module) => void;
    const Page = lazyPage(() => new Promise<Module>((done) => { resolve = done; }));
    render(<Page />);
    expect(screen.getByRole('status').textContent).toBe('Loading workspace');
    await act(async () => resolve({ default: () => <h1>Employees</h1> }));
    expect(screen.getByRole('heading', { name: 'Employees' })).toBeTruthy();
    expect(screen.queryByRole('status')).toBeNull();
  });
});
