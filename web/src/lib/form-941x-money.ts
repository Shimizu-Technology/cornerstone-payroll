/** Formats the server's Form 941-X decimal strings exactly, without float rounding. */
export function formatForm941xMoney(value: string | undefined | null) {
  const match = /^(-?)(\d+)(?:\.(\d{1,2}))?$/.exec((value ?? '0').trim());
  if (!match) return '—';
  const [, sign, whole, fraction = ''] = match;
  const digits = whole.replace(/^0+(?=\d)/, '');
  const cents = fraction.padEnd(2, '0');
  const negative = sign === '-' && !(/^0+$/.test(digits) && cents === '00');
  return `${negative ? '-' : ''}$${digits.replace(/\B(?=(\d{3})+(?!\d))/g, ',')}.${cents}`;
}
