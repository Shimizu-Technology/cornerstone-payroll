// @vitest-environment jsdom
import { describe, expect, it } from 'vitest';
import { ApiError } from '@/services/api';
import { errorMessage, isStaleBooksConflict } from './review';

describe('accounting entry conflicts', () => {
  it('recognizes only tagged stale conflicts', () => {
    expect(isStaleBooksConflict(new ApiError('This account changed.', 409, undefined, { code: 'stale' }))).toBe(true);
    expect(isStaleBooksConflict(new ApiError('Another account has that number.', 409, undefined, { row: 0 }))).toBe(false);
    expect(isStaleBooksConflict(new ApiError('Another account has that name.', 409))).toBe(false);
    expect(isStaleBooksConflict(new ApiError('Bad request.', 422, undefined, { code: 'stale' }))).toBe(false);
  });

  it('keeps the server message for a taken name or number', () => {
    const message = 'Another active account already uses that name or number.';
    const error = new ApiError(`${message} Reload the record and review the latest values before trying again.`, 409, undefined, { error: message });
    expect(errorMessage(error, 'Could not save.')).toBe(message);
  });
});
