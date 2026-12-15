// @vitest-environment jsdom

import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, describe, expect, it } from 'vitest';
import { LegalText } from './legalText';
import { parseLegalText } from './legalTextParse';

afterEach(cleanup);

describe('parseLegalText', () => {
  it('reads headings, bullet lists and paragraphs from the Markdown subset', () => {
    expect(parseLegalText('Intro line one\nstill intro.\n\n## Your data\n\nWe keep:\n- pay stubs\n- tax forms\n\n### Retention\nSeven years.')).toEqual([
      { blocks: [{ type: 'paragraph', text: 'Intro line one still intro.' }] },
      { heading: { text: 'Your data', level: 1 }, blocks: [
        { type: 'paragraph', text: 'We keep:' },
        { type: 'list', items: ['pay stubs', 'tax forms'] },
      ] },
      { heading: { text: 'Retention', level: 2 }, blocks: [{ type: 'paragraph', text: 'Seven years.' }] },
    ]);
  });

  it('stays linear on a long run of blank lines (no regex backtracking)', () => {
    for (const text of ['\n'.repeat(60_000), `${' \n'.repeat(30_000)}x`, `a${'\n \t'.repeat(20_000)}`]) {
      const started = performance.now();
      parseLegalText(text);
      expect(performance.now() - started).toBeLessThan(50);
    }
  });

  it('keeps the earlier disclosure rule for wording without Markdown', () => {
    expect(parseLegalText('Paper copies\nYou can ask for paper.\n\nA closing note.')).toEqual([
      { heading: { text: 'Paper copies', level: 1 }, blocks: [{ type: 'paragraph', text: 'You can ask for paper.' }] },
      { blocks: [{ type: 'paragraph', text: 'A closing note.' }] },
    ]);
  });
});

describe('LegalText', () => {
  it('renders markup in the wording as plain text, never as HTML', () => {
    const { container } = render(<LegalText text={'## Terms <img src=x onerror=alert(1)>\n\n**Bold** and <script>alert(1)</script>'} />);
    expect(container.querySelector('img, script')).toBeNull();
    expect(screen.getByRole('heading', { level: 3 }).textContent).toBe('Terms <img src=x onerror=alert(1)>');
    expect(screen.getByText('Bold').tagName).toBe('STRONG');
    expect(container.textContent).toContain('<script>alert(1)</script>');
  });
});
