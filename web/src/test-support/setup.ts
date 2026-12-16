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
