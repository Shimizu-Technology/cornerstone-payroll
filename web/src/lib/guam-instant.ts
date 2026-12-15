// Instants from the timekeeping API are ISO-8601; people read them as Guam time.

/** An ISO-8601 instant as Guam time, such as "Dec 5, 9:00 AM". */
export function formatGuamInstant(iso: string | null): string {
  if (!iso) return '';
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return iso;
  return new Intl.DateTimeFormat('en-US', {
    timeZone: 'Pacific/Guam', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit',
  }).format(date);
}

const ISO_INSTANT = /\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})/g;

/** History summaries carry ISO-8601 instants; show them as Guam time a person can read. */
export function readableSummary(text: string): string {
  return text.replace(ISO_INSTANT, (instant) => formatGuamInstant(instant));
}
