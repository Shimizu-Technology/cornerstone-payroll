import { fireEvent, screen, waitFor, within } from '@testing-library/react';

const byRole = (scope: HTMLElement, role: string, name?: string | RegExp) => within(scope).queryAllByRole(role, name ? { name } : undefined);

function openMenu(scope: HTMLElement) {
  const more = within(scope).getByRole('button', { name: /^More actions for/ });
  if (more.getAttribute('aria-expanded') !== 'true') fireEvent.click(more);
}

/**
 * A payment row's action, wherever the row keeps it: its main button, or the
 * item under More (which this opens). Waits for the row to load. Pass the row
 * when more than one is listed.
 */
export async function rowAction(name: string | RegExp, scope: HTMLElement = document.body): Promise<HTMLElement> {
  await waitFor(() => { within(scope).getAllByRole('button', { name: /^More actions for/ }); });
  const [main] = byRole(scope, 'button', name);
  if (main) return main;
  openMenu(scope);
  return screen.getByRole('menuitem', { name });
}

/** Everything a payment row offers, in order: the main button, then what More lists. */
export function rowActionNames(scope: HTMLElement): string[] {
  const more = within(scope).queryByRole('button', { name: /^More actions for/ });
  const main = more?.parentElement?.parentElement?.querySelector<HTMLButtonElement>(':scope > button')?.textContent?.trim();
  if (more) openMenu(scope);
  const menu = screen.queryByRole('menu');
  const listed = menu ? within(menu).getAllByRole('menuitem').map((item) => item.textContent?.trim() ?? '') : [];
  if (more && menu) fireEvent.click(more);
  return [...(main ? [main] : []), ...listed];
}
