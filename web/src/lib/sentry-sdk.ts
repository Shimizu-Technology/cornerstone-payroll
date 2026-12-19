// The parts of the Sentry SDK the app uses. lib/sentry.ts imports this module
// dynamically, and only when a DSN is configured, so the SDK is never in the
// first download. Named imports also leave out what the app never runs:
// session replay, canvas replay and the feedback widget (replay sampling is 0).
export { breadcrumbsIntegration, captureException, captureReactException, init } from '@sentry/react';
