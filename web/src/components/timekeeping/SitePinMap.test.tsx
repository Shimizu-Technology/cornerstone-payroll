// @vitest-environment jsdom
import { act, cleanup, fireEvent, render } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const leaflet = vi.hoisted(() => {
  const handlers: Record<string, (event?: unknown) => void> = {};
  const map = {
    setView: vi.fn().mockReturnThis(),
    fitBounds: vi.fn().mockReturnThis(),
    on: vi.fn((name: string, handler: (event?: unknown) => void) => { handlers[name] = handler; return map; }),
    getZoom: vi.fn(() => 18),
    flyTo: vi.fn(),
    invalidateSize: vi.fn(),
    remove: vi.fn(),
  };
  const marker = {
    addTo: vi.fn().mockReturnThis(),
    on: vi.fn((name: string, handler: (event?: unknown) => void) => { handlers[`marker:${name}`] = handler; return marker; }),
    getLatLng: vi.fn(() => ({ lat: 13.5, lng: 144.8 })),
    setLatLng: vi.fn().mockReturnThis(),
    remove: vi.fn(),
    dragging: { disable: vi.fn(), enable: vi.fn() },
  };
  const circle = {
    addTo: vi.fn().mockReturnThis(),
    setLatLng: vi.fn().mockReturnThis(),
    setRadius: vi.fn().mockReturnThis(),
    getBounds: vi.fn(() => ({ sw: [13.47, 144.74], ne: [13.48, 144.75] })),
    remove: vi.fn(),
  };
  return {
    handlers,
    map,
    marker,
    circle,
    mapFactory: vi.fn(() => map),
    tileLayer: vi.fn(() => ({ addTo: vi.fn() })),
    zoomControl: vi.fn(() => ({ addTo: vi.fn() })),
    markerFactory: vi.fn(() => marker),
    circleFactory: vi.fn(() => circle),
  };
});

vi.mock('leaflet', () => ({
  default: {
    map: leaflet.mapFactory,
    tileLayer: leaflet.tileLayer,
    control: { zoom: leaflet.zoomControl },
    marker: leaflet.markerFactory,
    circle: leaflet.circleFactory,
    divIcon: vi.fn((options) => options),
  },
}));

import { SitePinMap, SitePinPreviewMap } from '@/components/timekeeping/SitePinMap';

describe('SitePinMap', () => {
  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  beforeEach(() => {
    vi.clearAllMocks();
    Object.keys(leaflet.handlers).forEach((key) => { delete leaflet.handlers[key]; });
  });

  it('starts over Guam without a draft pin and uses OSM tiles', () => {
    const { getByLabelText } = render(<SitePinMap latitude="" longitude="" radiusMeters={150} onPositionChange={vi.fn()} />);

    expect(getByLabelText('OpenStreetMap pin picker')).toBeTruthy();
    expect(leaflet.map.setView).toHaveBeenCalledWith([13.4443, 144.7937], 12);
    expect(leaflet.tileLayer).toHaveBeenCalledWith('https://tile.openstreetmap.org/{z}/{x}/{y}.png', expect.objectContaining({ maxZoom: 19 }));
    expect(leaflet.markerFactory).not.toHaveBeenCalled();
  });

  it('sends the site origin as the tile Referer, which OSM requires under our no-referrer page policy', () => {
    render(<SitePinMap latitude="" longitude="" radiusMeters={150} onPositionChange={vi.fn()} />);

    expect(leaflet.tileLayer).toHaveBeenCalledWith(
      'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
      expect.objectContaining({ referrerPolicy: 'strict-origin-when-cross-origin' }),
    );
  });

  it('draws the configured radius and rounds clicked or dragged pins to six decimals', () => {
    const onPositionChange = vi.fn();
    const { rerender } = render(<SitePinMap latitude="13.4757" longitude="144.7489" radiusMeters={150} onPositionChange={onPositionChange} />);
    expect(leaflet.map.setView).toHaveBeenCalledWith([13.4757, 144.7489], 16);
    expect(leaflet.circleFactory).toHaveBeenCalledWith([13.4757, 144.7489], expect.objectContaining({ radius: 150 }));

    leaflet.handlers.click?.({ latlng: { lat: 13.12345678, lng: 144.98765432 } });
    expect(onPositionChange).toHaveBeenCalledWith('13.123457', '144.987654');
    rerender(<SitePinMap latitude="13.123457" longitude="144.987654" radiusMeters={150} onPositionChange={onPositionChange} />);
    expect(leaflet.map.flyTo).toHaveBeenLastCalledWith([13.123457, 144.987654], 18, { animate: true, duration: 0.35 });

    leaflet.map.getZoom.mockReturnValue(19);
    leaflet.handlers['marker:dragend']?.();
    expect(onPositionChange).toHaveBeenLastCalledWith('13.500000', '144.800000');

    rerender(<SitePinMap latitude="13.5" longitude="144.8" radiusMeters={250} onPositionChange={onPositionChange} />);
    expect(leaflet.circle.setRadius).toHaveBeenCalledWith(250);
    expect(leaflet.map.flyTo).toHaveBeenLastCalledWith([13.5, 144.8], 19, { animate: true, duration: 0.35 });
  });

  it('renders an Expand map button when onExpand is provided and pauses the inline canvas without unmounting the trigger', () => {
    const onExpand = vi.fn();
    const { getByRole, queryByLabelText, rerender } = render(
      <SitePinMap latitude="13.4757" longitude="144.7489" radiusMeters={150} onPositionChange={vi.fn()} onExpand={onExpand} />,
    );

    const expandButton = getByRole('button', { name: /Expand map/i });
    fireEvent.click(expandButton);
    expect(onExpand).toHaveBeenCalledTimes(1);

    rerender(
      <SitePinMap latitude="13.4757" longitude="144.7489" radiusMeters={150} onPositionChange={vi.fn()} onExpand={onExpand} paused />,
    );
    expect(getByRole('button', { name: /Expand map/i })).toBe(expandButton);
    expect(queryByLabelText('OpenStreetMap pin picker')).toBeNull();
    expect(leaflet.map.remove).toHaveBeenCalledTimes(1);
  });

  it('invalidates map size on mount frame, settle timer, and resize, and cleans up on unmount', () => {
    vi.useFakeTimers();
    const raf = vi.spyOn(window, 'requestAnimationFrame').mockImplementation((cb) => {
      cb(0);
      return 41;
    });

    const { unmount } = render(<SitePinMap latitude="" longitude="" radiusMeters={null} onPositionChange={vi.fn()} />);

    expect(raf).toHaveBeenCalledTimes(1);
    expect(leaflet.map.invalidateSize).toHaveBeenCalledWith({ pan: false });

    vi.advanceTimersByTime(150);
    expect(leaflet.map.invalidateSize).toHaveBeenCalledTimes(2);

    window.dispatchEvent(new Event('resize'));
    expect(leaflet.map.invalidateSize).toHaveBeenCalledTimes(3);

    unmount();
    expect(leaflet.map.remove).toHaveBeenCalledTimes(1);
    vi.useRealTimers();
  });

  it('cancels a scheduled resize when unmounted immediately', () => {
    const raf = vi.spyOn(window, 'requestAnimationFrame').mockReturnValue(41);
    const cancelRaf = vi.spyOn(window, 'cancelAnimationFrame').mockImplementation(() => {});
    const { unmount } = render(<SitePinMap latitude="" longitude="" radiusMeters={null} onPositionChange={vi.fn()} />);

    unmount();

    expect(raf).toHaveBeenCalledTimes(1);
    expect(cancelRaf).toHaveBeenCalledWith(41);
  });
});

describe('SitePinPreviewMap', () => {
  const originalIO = globalThis.IntersectionObserver;

  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
    if (originalIO === undefined) Reflect.deleteProperty(globalThis, 'IntersectionObserver');
    else globalThis.IntersectionObserver = originalIO;
  });

  beforeEach(() => {
    vi.clearAllMocks();
    Object.keys(leaflet.handlers).forEach((key) => { delete leaflet.handlers[key]; });
  });

  it('lazy-mounts Leaflet only when IntersectionObserver reports the preview card is near the viewport', () => {
    let ioCallback: IntersectionObserverCallback | null = null;
    const observe = vi.fn();
    const disconnect = vi.fn();
    class FakeIntersectionObserver {
      constructor(cb: IntersectionObserverCallback) {
        ioCallback = cb;
      }
      observe = observe;
      disconnect = disconnect;
      unobserve = vi.fn();
      takeRecords = () => [];
      root = null;
      rootMargin = '120px';
      thresholds = [0];
    }
    globalThis.IntersectionObserver = FakeIntersectionObserver as unknown as typeof IntersectionObserver;

    const { getByRole, unmount } = render(
      <SitePinPreviewMap latitude={13.4757} longitude={144.7489} radiusMeters={150} siteName="Harbor Yard" />,
    );

    // Before intersecting, renders the sized placeholder with zero Leaflet instances and zero tile requests.
    expect(getByRole('img', { name: 'Map preview for Harbor Yard' })).toBeTruthy();
    expect(observe).toHaveBeenCalledTimes(1);
    expect(leaflet.mapFactory).not.toHaveBeenCalled();
    expect(leaflet.tileLayer).not.toHaveBeenCalled();

    // Non-intersecting update does not mount Leaflet.
    act(() => {
      ioCallback?.([{ isIntersecting: false } as IntersectionObserverEntry], {} as IntersectionObserver);
    });
    expect(leaflet.mapFactory).not.toHaveBeenCalled();

    // Scrolling into view mounts Leaflet with referrerPolicy and disconnects the observer.
    act(() => {
      ioCallback?.([{ isIntersecting: true } as IntersectionObserverEntry], {} as IntersectionObserver);
    });
    expect(disconnect).toHaveBeenCalled();
    expect(leaflet.mapFactory).toHaveBeenCalledTimes(1);
    expect(leaflet.tileLayer).toHaveBeenCalledWith(
      'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
      expect.objectContaining({ referrerPolicy: 'strict-origin-when-cross-origin' }),
    );

    unmount();
    expect(leaflet.map.remove).toHaveBeenCalledTimes(1);
  });

  it('renders a non-interactive OSM preview with pin, radius circle, referrerPolicy, accessible label, and clean unmount when IntersectionObserver is unavailable', () => {
    Reflect.deleteProperty(globalThis, 'IntersectionObserver');
    const { getByRole, unmount } = render(
      <SitePinPreviewMap latitude={13.4757} longitude={144.7489} radiusMeters={150} siteName="Harbor Yard" />,
    );

    const preview = getByRole('img', { name: 'Map preview for Harbor Yard' });
    expect(preview).toBeTruthy();
    expect(preview.querySelector('[aria-hidden="true"]')).toBeTruthy();

    expect(leaflet.mapFactory).toHaveBeenCalledWith(
      expect.any(HTMLElement),
      expect.objectContaining({
        zoomControl: false,
        attributionControl: false,
        dragging: false,
        scrollWheelZoom: false,
        doubleClickZoom: false,
        boxZoom: false,
        keyboard: false,
        touchZoom: false,
      }),
    );
    expect(leaflet.tileLayer).toHaveBeenCalledWith(
      'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
      expect.objectContaining({ referrerPolicy: 'strict-origin-when-cross-origin' }),
    );
    expect(leaflet.markerFactory).toHaveBeenCalledWith(
      [13.4757, 144.7489],
      expect.objectContaining({ interactive: false, keyboard: false }),
    );
    expect(leaflet.circleFactory).toHaveBeenCalledWith(
      [13.4757, 144.7489],
      expect.objectContaining({ radius: 150, interactive: false }),
    );

    unmount();
    expect(leaflet.map.remove).toHaveBeenCalledTimes(1);
  });

  it('updates marker and radius circle when saved pin coordinates change', () => {
    Reflect.deleteProperty(globalThis, 'IntersectionObserver');
    const { rerender } = render(
      <SitePinPreviewMap latitude={13.4757} longitude={144.7489} radiusMeters={150} siteName="Harbor Yard" />,
    );

    rerender(<SitePinPreviewMap latitude={13.5012} longitude={144.8012} radiusMeters={400} siteName="Harbor Yard" />);

    expect(leaflet.marker.setLatLng).toHaveBeenCalledWith([13.5012, 144.8012]);
    expect(leaflet.circle.setLatLng).toHaveBeenCalledWith([13.5012, 144.8012]);
    expect(leaflet.circle.setRadius).toHaveBeenCalledWith(400);
  });
});
