// @vitest-environment jsdom
import { describe, expect, it } from 'vitest';
import { ApiError } from '@/services/api';
import { intakeLoadProblem, intakeReviewProblem } from './intakeCopy';

describe('Intake review copy (#991 R1)', () => {
  it('promises nothing changed only when the server refused the review', () => {
    expect(intakeReviewProblem(new ApiError('Merge into an active individual client', 422, undefined, { code: 'tax_intake_merge_target_invalid' })))
      .toContain('Merge only into an active individual client');
    expect(intakeReviewProblem(new ApiError('Something about the client', 422, undefined, { code: 'other' }))).toMatch(/Nothing was changed\.$/);
  });

  it('asks staff to reload and check after a lost connection or a server error, without saying nothing changed', () => {
    for (const error of [new ApiError('interrupted', 0), new ApiError('boom', 500), new ApiError('bad gateway', 502), new Error('odd')]) {
      const message = intakeReviewProblem(error);
      expect(message).not.toContain('Nothing was changed');
      expect(message).toContain('Reload the page to check whether the decision went through');
    }
  });

  it('explains a failed load without talking about changes', () => {
    expect(intakeLoadProblem(new ApiError('Not found', 404), 'x')).toBe('That submission isn’t in your practice. It may have been removed.');
    expect(intakeLoadProblem(new ApiError('The server could not be reached.', 0), 'x')).toBe('The server could not be reached.');
    expect(intakeLoadProblem(new ApiError('', 500), 'Couldn’t load.')).not.toContain('Nothing was changed');
  });
});
