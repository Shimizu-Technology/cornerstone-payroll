import { printerProfilesApi, type PrinterProfile } from '@/services/api';
import type { CheckStockType } from '@/types';

/** Standard alignment: no nudge either way, the stock's own layout. */
function isStandardAlignment(profile: PrinterProfile): boolean {
  return Number(profile.check_offset_x) === 0
    && Number(profile.check_offset_y) === 0
    && Object.keys(profile.check_layout_config ?? {}).length === 0;
}

const SAVE_LIMIT_MS = 20_000;

class StoppedWaiting extends Error {}

/** Stops waiting for an answer, so a stalled request can't hold the print window. */
function withinLimit<T>(request: Promise<T>): Promise<T> {
  let timer: ReturnType<typeof setTimeout>;
  const limit = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new StoppedWaiting('The request took too long.')), SAVE_LIMIT_MS);
  });
  return Promise.race([request, limit]).finally(() => clearTimeout(timer));
}

export async function saveQuickPrinter(stockType: CheckStockType, name: string): Promise<PrinterProfile> {
  try {
    const { printer_profile } = await withinLimit(printerProfilesApi.create({
      name,
      check_stock_type: stockType,
      check_offset_x: 0,
      check_offset_y: 0,
      check_layout_config: {},
    }));
    return printer_profile;
  } catch (err) {
    const status = (err as { status?: unknown } | null)?.status;
    const message = err instanceof Error ? err.message : '';
    const nameTaken = /already been taken/i.test(message);
    if (typeof status === 'number' && status > 0 && status < 500 && !nameTaken) {
      throw new Error(message || 'The printer was not saved.');
    }

    // A lost response or a duplicate name can mean the printer is already
    // saved. Check once and use it if it matches the requested setup.
    let saved: PrinterProfile[] | null = null;
    try {
      saved = (await withinLimit(printerProfilesApi.list())).printer_profiles;
    } catch {
      // Report the uncertainty so the operator can check before trying again.
    }
    const sameName = saved?.find((profile) => profile.name.trim().toLowerCase() === name.toLowerCase());
    if (sameName && sameName.check_stock_type === stockType && isStandardAlignment(sameName)) return sameName;
    if (nameTaken || sameName) throw new Error(`A printer called “${name}” already exists. Give this one another name.`);
    if (saved && err instanceof StoppedWaiting) {
      // The server may still be saving it.
      throw new Error(`Saving “${name}” is taking too long, and it may still finish. Wait a minute, then close this window and open it again before you try again.`);
    }
    if (saved) throw new Error(`We didn't get an answer, and “${name}” isn't saved. Check your connection, then choose Set up this printer again.`);
    throw new Error(`We didn't get an answer and couldn't check your printers. Close this window and open it again to see whether “${name}” was saved before you try again.`);
  }
}
