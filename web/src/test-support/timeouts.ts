/**
 * Test budgets for work that is not an ordinary render-and-assert test.
 *
 * Measured on an idle 10-core Mac (Dec 2026): a full Vite build of the app takes
 * 3-4s and the two-build contact-details bundle test about 7s. On a MacBook at load
 * average 40-110 the same build took 37-43s (10-11x). Each budget is at least 3x the
 * slowest loaded run seen, so a slow machine passes and a real hang still fails.
 */

/** One real Vite production build plus its assertions (measured idle 3-4s, loaded up to 43s). */
export const REAL_BUILD_TIMEOUT_MS = 120_000;

/** Two real Vite builds in one test (measured idle ~7s). */
export const TWO_REAL_BUILDS_TIMEOUT_MS = 180_000;

/** A TypeScript program over all of src/ (measured idle ~2s). */
export const SOURCE_PROGRAM_TIMEOUT_MS = 60_000;
