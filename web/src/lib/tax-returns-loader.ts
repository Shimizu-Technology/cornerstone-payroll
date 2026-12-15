import { taxPracticeApi, type TaxReturnFilters, type TaxReturnSummary } from '@/services/tax-practice';

export const TAX_RETURNS_MAX_CLIENT_SCAN_PAGES = 10;
export const TAX_RETURNS_CLIENT_SCAN_PER_PAGE = 100;

export interface TaxReturnsBatchResult {
  items: TaxReturnSummary[];
  total: number;
  capped: boolean;
  pagesLoaded: number;
}

/**
 * Fetches up to `maxPages` pages of Tax returns (default 10 × 100 = 1,000)
 * when a browser-side filter or summary count needs visibility across older
 * tax years (server sorts by tax_year DESC, id DESC). Reports `capped: true`
 * whenever more records exist beyond the cap so the UI never claims "all clear"
 * over an incomplete slice.
 */
export async function fetchTaxReturnsUpToCap(
  filters: Omit<TaxReturnFilters, 'page' | 'per_page'>,
  options: { maxPages?: number; perPage?: number; signal?: AbortSignal } = {},
): Promise<TaxReturnsBatchResult> {
  const maxPages = options.maxPages ?? TAX_RETURNS_MAX_CLIENT_SCAN_PAGES;
  const perPage = options.perPage ?? TAX_RETURNS_CLIENT_SCAN_PER_PAGE;
  const items: TaxReturnSummary[] = [];
  let total = 0;
  let pagesLoaded = 0;

  for (let currentPage = 1; currentPage <= maxPages; currentPage += 1) {
    if (options.signal?.aborted) break;
    const response = await taxPracticeApi.listReturns(
      { ...filters, page: currentPage, per_page: perPage },
      options.signal,
    );
    pagesLoaded += 1;
    total = response.total;
    items.push(...response.items);
    if (response.items.length === 0 || items.length >= total || response.items.length < perPage) {
      break;
    }
  }

  return {
    items,
    total,
    capped: items.length < total,
    pagesLoaded,
  };
}
