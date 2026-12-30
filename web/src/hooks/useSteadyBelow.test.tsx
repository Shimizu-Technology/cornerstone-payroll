// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { useRef, useState, type ReactElement } from 'react';
import { afterEach, expect, it, vi } from 'vitest';
import { useSteadyBelow } from './useSteadyBelow';

// JSDOM has no layout, so each section reports where a browser would put it.
// "files" holds the file box, which grows; "choices" sits under it.
const tops: Record<string, number> = { files: 100, choices: 400 };
function Form(): ReactElement {
  const [files, setFiles] = useState(0);
  const [other, setOther] = useState(0);
  const root = useRef<HTMLFormElement>(null);
  useSteadyBelow(root, [files]);
  return <form ref={root}>
    <button type="button" onClick={() => { tops.choices += 60; setFiles(count => count + 1); }}>Choose file</button>
    <button type="button" onClick={() => { tops.choices += 30; setOther(count => count + 1); }}>Something else {other}</button>
    <fieldset data-testid="files" />
    <fieldset data-testid="choices" />
  </form>;
}

let viewport: { offsetTop: number; height: number } | null = null;
afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  tops.files = 100;
  tops.choices = 400;
  viewport = null;
  Object.defineProperty(window, 'scrollY', { configurable: true, value: 0 });
});

function mount(): ReturnType<typeof vi.spyOn> {
  vi.spyOn(HTMLElement.prototype, 'getBoundingClientRect').mockImplementation(function (this: HTMLElement) {
    const top = tops[this.dataset.testid || ''] ?? 0;
    return { top, bottom: top + 50 } as DOMRect;
  });
  Object.defineProperty(window, 'innerHeight', { configurable: true, value: 800 });
  Object.defineProperty(window, 'visualViewport', { configurable: true, get: () => viewport && { ...viewport, addEventListener: vi.fn(), removeEventListener: vi.fn() } });
  const scrollBy = vi.spyOn(window, 'scrollBy').mockImplementation(() => { /* JSDOM can't scroll */ });
  render(<Form />);
  return scrollBy;
}
const chooseFile = (): void => { fireEvent.click(screen.getByRole('button', { name: 'Choose file' })); };

it('scrolls by exactly what a chosen file pushed the choices on screen', () => {
  const scrollBy = mount();
  expect(scrollBy).not.toHaveBeenCalled();
  chooseFile();
  expect(scrollBy).toHaveBeenCalledWith(0, 60);
});

it('does not count a change it was not asked to watch, then holds the next file change exactly', () => {
  const scrollBy = mount();
  fireEvent.click(screen.getByRole('button', { name: /Something else/ }));
  expect(scrollBy).not.toHaveBeenCalled();
  chooseFile();
  expect(scrollBy).toHaveBeenCalledTimes(1);
  expect(scrollBy).toHaveBeenCalledWith(0, 60);
});

it('counts a scroll the browser has not announced yet, so only the file moves the page', () => {
  const scrollBy = mount();
  // The person scrolls 150px down; the file is chosen before any scroll event.
  Object.defineProperty(window, 'scrollY', { configurable: true, value: 150 });
  tops.files -= 150;
  tops.choices -= 150;
  chooseFile();
  expect(scrollBy).toHaveBeenCalledWith(0, 60);
});

it('leaves the page alone when the choices are already scrolled past', () => {
  tops.files = -400;
  tops.choices = -200;
  const scrollBy = mount();
  chooseFile();
  expect(scrollBy).not.toHaveBeenCalled();
});

it('leaves the page alone when the choices are below the bottom of the box that scrolls', () => {
  tops.choices = 900;
  const scrollBy = mount();
  chooseFile();
  expect(scrollBy).not.toHaveBeenCalled();
});

it('leaves the page alone when the choices are hidden under an open phone keyboard', () => {
  // The keyboard leaves the top 300px of an 800px screen visible.
  viewport = { offsetTop: 0, height: 300 };
  const scrollBy = mount();
  chooseFile();
  expect(scrollBy).not.toHaveBeenCalled();
});

it('in a panel that scrolls, holds only what shows inside the panel, and scrolls the panel', () => {
  vi.spyOn(HTMLElement.prototype, 'getBoundingClientRect').mockImplementation(function (this: HTMLElement) {
    if (this.dataset.testid === 'panel') return { top: 0, bottom: 300 } as DOMRect;
    const top = tops[this.dataset.testid || ''] ?? 0;
    return { top, bottom: top + 50 } as DOMRect;
  });
  Object.defineProperty(window, 'innerHeight', { configurable: true, value: 800 });
  const panelScroll = vi.fn();
  const pageScroll = vi.spyOn(window, 'scrollBy').mockImplementation(() => { /* JSDOM can't scroll */ });
  const { container } = render(<div data-testid="panel" style={{ overflowY: 'auto' }}><Form /></div>);
  const panel = container.firstElementChild as HTMLDivElement;
  Object.defineProperty(panel, 'scrollHeight', { configurable: true, value: 2000 });
  Object.defineProperty(panel, 'clientHeight', { configurable: true, value: 300 });
  panel.scrollBy = panelScroll as unknown as typeof panel.scrollBy;
  // The choices (at 400) are below the panel's bottom edge (300): nothing moves.
  chooseFile();
  expect(panelScroll).not.toHaveBeenCalled();
  // Brought into the panel (at 200), the next file holds them by scrolling the panel.
  tops.choices = 200;
  fireEvent.scroll(panel);
  chooseFile();
  expect(panelScroll).toHaveBeenCalledWith(0, 60);
  expect(pageScroll).not.toHaveBeenCalled();
});
