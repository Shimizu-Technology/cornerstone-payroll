/**
 * Prints a downloaded file (a PDF) through a hidden frame, so no token-bearing
 * URL ever reaches the page. Where the browser can't print from a frame, the
 * file opens in a new tab to print from there. The blob URL is revoked once
 * printing has had time to start. Returns a cleanup that removes the frame.
 */
export function printBlob(blob: Blob): () => void {
  const url = URL.createObjectURL(blob);
  const frame = document.createElement('iframe');
  frame.setAttribute('aria-hidden', 'true');
  frame.title = 'Print';
  frame.style.position = 'fixed';
  frame.style.right = '0';
  frame.style.bottom = '0';
  frame.style.width = '0';
  frame.style.height = '0';
  frame.style.border = '0';
  let timer: ReturnType<typeof setTimeout> | undefined;
  const cleanup = (): void => {
    if (timer) clearTimeout(timer);
    frame.remove();
    URL.revokeObjectURL(url);
  };
  frame.onload = () => {
    try {
      frame.contentWindow?.focus();
      frame.contentWindow?.print();
    } catch {
      window.open(url, '_blank', 'noopener');
    }
    // Leave the frame long enough for the print dialog to read the file.
    timer = setTimeout(cleanup, 60_000);
  };
  frame.src = url;
  document.body.appendChild(frame);
  return cleanup;
}
