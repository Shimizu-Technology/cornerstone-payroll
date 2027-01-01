// findBy* and waitFor give up after 1s by default. That is sized for an idle machine:
// the Form 941-X page tests render a page with a few hundred nodes and wait on mocked
// requests, and at load average ~60 they missed the 1s window although the page was
// rendering correctly. A query that succeeds still returns on the first DOM change,
// so this only lengthens how long a genuinely missing element takes to fail. Tests
// that pass their own `timeout` keep it.
//
// Tests marked `@vitest-environment node` have no DOM and never use these queries, so
// they skip loading Testing Library.
if (typeof document !== 'undefined') {
  const { configure } = await import('@testing-library/react');
  configure({ asyncUtilTimeout: 5_000 });
}

// Review shifts remembers its filters for the tab (sessionStorage), and jsdom keeps sessionStorage
// across the tests in one file. Forget them after each test so no test starts on another's filters.
if (typeof window !== 'undefined') {
  const { afterEach } = await import('vitest');
  afterEach(() => {
    try {
      Object.keys(window.sessionStorage)
        .filter((key) => key.startsWith('timekeeping-review-filters:'))
        .forEach((key) => window.sessionStorage.removeItem(key));
    } catch {
      // No storage in this environment.
    }
  });
}

// jsdom hides a closed `popover`, as browsers do, but has no way to open one, so every
// "More" menu would stay invisible to role queries. Show it the way showPopover() does.
if (typeof HTMLElement !== 'undefined' && typeof HTMLElement.prototype.showPopover !== 'function') {
  HTMLElement.prototype.showPopover = function showPopover(this: HTMLElement) { this.style.display = 'block'; };
  HTMLElement.prototype.hidePopover = function hidePopover(this: HTMLElement) { this.style.display = ''; };
}
