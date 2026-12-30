/**
 * Prints a file that still has to be fetched. The window opens on the click,
 * so browsers allow it however long the file takes, and the file is only
 * asked for (and recorded as sent to a print window) once that window is open.
 */
const LOAD_CHECK_MS = 100;
const STILL_BLANK_MS = 3_000;
const GIVE_UP_MS = 60_000;

export interface PrintWindow {
  print: (blob: Blob) => void;
  close: () => void;
}

/** null when the browser blocked the window. */
export function openPrintWindow(): PrintWindow | null {
  const target = window.open('about:blank', '_blank');
  if (!target) return null;
  target.opener = null;
  say(target, 'Getting your file ready to print…');
  return {
    close: () => target.close(),
    print: (blob) => {
      if (target.closed) return;
      const url = URL.createObjectURL(blob);
      window.setTimeout(() => URL.revokeObjectURL(url), GIVE_UP_MS);
      target.location.replace(url);
      const started = Date.now();
      let explained = false;
      const timer = window.setInterval(() => {
        if (target.closed || Date.now() - started > GIVE_UP_MS) {
          window.clearInterval(timer);
          return;
        }
        if (!showsFile(target, url)) {
          // A browser set to download PDFs leaves this window blank. The page can't tell that from a slow file.
          if (!explained && Date.now() - started >= STILL_BLANK_MS) {
            explained = true;
            say(target, 'If the file doesn’t open here, your browser may have downloaded it. Open it from your downloads to print it, then close this window.');
          }
          return;
        }
        window.clearInterval(timer);
        try {
          target.focus();
          target.print();
        } catch {
          // The file is on screen, so it can be printed from there.
        }
      }, LOAD_CHECK_MS);
    },
  };
}

/** Writes only on the window's own blank page, never over the file. */
function say(target: Window, message: string): void {
  try {
    if (target.location.href !== 'about:blank') return;
    target.document.title = 'Print';
    target.document.body.textContent = message;
  } catch {
    // The window works without the words.
  }
}

function showsFile(target: Window, url: string): boolean {
  try {
    return target.location.href === url && target.document.readyState === 'complete';
  } catch {
    // Some browsers hide their own PDF viewer from the page.
    return true;
  }
}
