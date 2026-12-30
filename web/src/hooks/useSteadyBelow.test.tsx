// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { useRef, useState, type ReactElement } from 'react';
import { afterEach, expect, it, vi } from 'vitest';
import { useSteadyBelow } from './useSteadyBelow';

// JSDOM has no layout, so the anchor reports where a browser would put it.
let anchorTop = 400;
function Form(): ReactElement {
  const [files, setFiles] = useState(0);
  const [other, setOther] = useState(0);
  const anchor = useRef<HTMLDivElement>(null);
  useSteadyBelow(anchor, [files]);
  return <>
    <button type="button" onClick={() => { anchorTop += 60; setFiles(count => count + 1); }}>Choose file</button>
    <button type="button" onClick={() => { anchorTop += 30; setOther(count => count + 1); }}>Something else {other}</button>
    <div ref={anchor} data-testid="anchor" />
  </>;
}

afterEach(() => { cleanup(); vi.restoreAllMocks(); anchorTop = 400; });

function mount(): ReturnType<typeof vi.spyOn> {
  vi.spyOn(HTMLElement.prototype, 'getBoundingClientRect').mockImplementation(function (this: HTMLElement) {
    return { top: this.dataset.testid === 'anchor' ? anchorTop : 0 } as DOMRect;
  });
  const scrollBy = vi.spyOn(window, 'scrollBy').mockImplementation(() => { /* JSDOM can't scroll */ });
  render(<Form />);
  return scrollBy;
}

it('scrolls by exactly what a chosen file pushed the anchor down', () => {
  const scrollBy = mount();
  expect(scrollBy).not.toHaveBeenCalled();
  fireEvent.click(screen.getByRole('button', { name: 'Choose file' }));
  expect(scrollBy).toHaveBeenCalledWith(0, 60);
});

it('does not count a change it was not asked to watch, then holds the next file change exactly', () => {
  const scrollBy = mount();
  fireEvent.click(screen.getByRole('button', { name: /Something else/ }));
  expect(scrollBy).not.toHaveBeenCalled();
  fireEvent.click(screen.getByRole('button', { name: 'Choose file' }));
  expect(scrollBy).toHaveBeenCalledTimes(1);
  expect(scrollBy).toHaveBeenCalledWith(0, 60);
});

it('counts a scroll the browser has not announced yet, so only the file moves the page', () => {
  const scrollBy = mount();
  // The person scrolls 150px down; the file is chosen before any scroll event.
  Object.defineProperty(window, 'scrollY', { configurable: true, value: 150 });
  anchorTop -= 150;
  try {
    fireEvent.click(screen.getByRole('button', { name: 'Choose file' }));
    expect(scrollBy).toHaveBeenCalledWith(0, 60);
  } finally {
    Object.defineProperty(window, 'scrollY', { configurable: true, value: 0 });
  }
});

it('leaves the page alone when the anchor is already scrolled past', () => {
  anchorTop = -200;
  const scrollBy = mount();
  fireEvent.click(screen.getByRole('button', { name: 'Choose file' }));
  expect(scrollBy).not.toHaveBeenCalled();
});
