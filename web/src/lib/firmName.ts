/** Said when the firm's name isn't known yet; never another firm's name. */
export const UNNAMED_FIRM = 'your payroll firm';

/** A firm name (or any phrase) at the start of a sentence. */
export function sentenceStart(text: string): string {
  return text ? text[0].toUpperCase() + text.slice(1) : text;
}
