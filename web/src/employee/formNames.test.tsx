// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, describe, expect, it } from 'vitest';
import { keepFormNames } from './formNames';
import { Card, EmpButton, FormMessage } from './ui';

afterEach(cleanup);

describe('keepFormNames', () => {
  it('keeps each form name on one line and leaves the text as it was', () => {
    render(<p data-testid="line">{keepFormNames('Download signed W-4 (PDF) or your W-2GU and W-9')}</p>);
    const line = screen.getByTestId('line');
    expect(line.textContent).toBe('Download signed W-4 (PDF) or your W-2GU and W-9');
    expect([...line.querySelectorAll('.emp-nowrap')].map((span) => span.textContent)).toEqual(['W-4', 'W-9']);
    expect(keepFormNames('No form here')).toBe('No form here');
  });

  it('applies to shared buttons, card titles and messages without changing their names', () => {
    render(<>
      <EmpButton><svg aria-hidden="true" />{'Download signed W-4 (PDF)'}</EmpButton>
      <Card title="W-4 history"><p>Body</p></Card>
      <FormMessage tone="bad">Couldn’t download your W-4 copy.</FormMessage>
    </>);
    const button = screen.getByRole('button', { name: 'Download signed W-4 (PDF)' });
    expect(button.querySelector('.emp-nowrap')?.textContent).toBe('W-4');
    expect(screen.getByRole('heading', { name: 'W-4 history' }).querySelector('.emp-nowrap')).toBeTruthy();
    expect(screen.getByRole('alert').querySelector('.emp-nowrap')?.textContent).toBe('W-4');
  });
});
