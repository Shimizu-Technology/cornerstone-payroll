// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import { ClientMessages } from './ClientMessages';

const state = vi.hoisted(() => ({ viewOnly: false }));
vi.mock('@/hooks/useClientViewOnly', () => ({ useClientViewOnly: () => state.viewOnly }));
vi.mock('@/hooks/useFirmName', () => ({ useFirmName: () => 'Tasa Practice' }));
vi.mock('@/components/layout/Header', () => ({ Header: ({ title }: { title: string }) => <header><h1>{title}</h1></header> }));
vi.mock('@/components/client-portal/PortalMessagesPanel', () => ({ PortalMessagesPanel: () => <section aria-label="Conversations" /> }));

afterEach(() => { cleanup(); state.viewOnly = false; });

it.each([false, true])('links to Change requests for a change’s progress (view-only: %s), without merging the pages', (viewOnly) => {
  state.viewOnly = viewOnly;
  render(<MemoryRouter><ClientMessages /></MemoryRouter>);
  expect(screen.getByText(/Asked for a change to an employee/).textContent).toContain('See where it stands in Change requests.');
  expect(screen.getByRole('link', { name: 'Change requests' }).getAttribute('href')).toBe('/change-requests');
  expect(screen.getByRole('region', { name: 'Conversations' })).toBeTruthy();
});
