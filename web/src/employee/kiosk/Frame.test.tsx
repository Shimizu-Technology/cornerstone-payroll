// @vitest-environment jsdom
import { cleanup, render } from '@testing-library/react';
import { afterEach, describe, expect, it } from 'vitest';
import { Frame } from './Frame';

afterEach(cleanup);

const header = () => document.querySelector('.k-hdr-name')?.textContent;

describe('Frame header (4.1, walkthrough #17)', () => {
  it('names a site once when it matches the company, ignoring case and spaces', () => {
    render(
      <Frame variant="company" companyName="Harbor Finch Kitchen" siteName="  harbor finch KITCHEN " deviceName="Kitchen tablet">
        <div />
      </Frame>,
    );
    expect(header()).toBe('Harbor Finch Kitchen · Kitchen tablet');
  });

  it('keeps a different site name beside the company', () => {
    render(
      <Frame variant="company" companyName="Harbor Finch Kitchen" siteName="Kitchen Main" deviceName="Counter Tablet">
        <div />
      </Frame>,
    );
    expect(header()).toBe('Harbor Finch Kitchen · Kitchen Main · Counter Tablet');
  });

  it('shows only the company when the matching site is the whole label', () => {
    render(
      <Frame variant="company" companyName="Harbor Finch Kitchen" siteName="Harbor Finch Kitchen">
        <div />
      </Frame>,
    );
    expect(header()).toBe('Harbor Finch Kitchen');
    expect(document.querySelector('.k-sep')).toBeNull();
  });
});
