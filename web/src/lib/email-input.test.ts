import { describe, expect, it } from 'vitest';
import { cleanEmailInput } from './email-input';

describe('cleanEmailInput', () => {
  it('keeps only the address from a pasted link or mail header', () => {
    expect(cleanEmailInput('mailto:shimizutechnology+hf-emp10@gmail.com')).toBe('shimizutechnology+hf-emp10@gmail.com');
    expect(cleanEmailInput('  MAILTO:Name@Example.com?subject=Hi&body=x ')).toBe('Name@Example.com');
    expect(cleanEmailInput('<name@example.com>')).toBe('name@example.com');
    expect(cleanEmailInput('<mailto:name%2Btag@example.com>')).toBe('name+tag@example.com');
  });

  it('leaves an ordinary address and its case alone', () => {
    expect(cleanEmailInput('Name+Tag@Example.com')).toBe('Name+Tag@Example.com');
    expect(cleanEmailInput('')).toBe('');
  });
});
