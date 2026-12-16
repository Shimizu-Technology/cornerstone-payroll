// Wide tables on the firm defaults and checklist screens scroll inside their
// own box both ways (UI-01); the header row and first column stay put (UI-03).
// Opaque backgrounds, and the corner (30) over the header (20) over the first
// column (10), so nothing shows through while scrolling.

export const STICKY_COLUMN_EDGE = 'border-r border-neutral-200 shadow-[12px_0_18px_-14px_rgba(15,23,42,0.45)]';
export const STICKY_HEADER_CELL = 'sticky top-0 z-20 whitespace-nowrap bg-neutral-50 px-4 py-3 text-left text-xs font-medium text-neutral-600';
export const STICKY_CORNER_CELL = `sticky left-0 top-0 z-30 whitespace-nowrap bg-neutral-50 px-4 py-3 text-left text-xs font-medium text-neutral-600 ${STICKY_COLUMN_EDGE}`;
export const STICKY_ROW_HEADER = `sticky left-0 z-10 bg-white px-4 py-3 text-left align-top text-sm font-medium text-neutral-900 ${STICKY_COLUMN_EDGE}`;
export const BODY_CELL = 'px-4 py-3 align-top text-sm text-neutral-800';
