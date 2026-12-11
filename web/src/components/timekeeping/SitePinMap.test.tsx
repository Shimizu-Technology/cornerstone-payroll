// @vitest-environment jsdom
import { render } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const leaflet = vi.hoisted(() => {
  const handlers: Record<string, (event?: unknown) => void> = {};
  const map = {
    setView: vi.fn().mockReturnThis(),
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

import { SitePinMap } from '@/components/timekeeping/SitePinMap';

describe('SitePinMap', () => {
  afterEach(() => vi.restoreAllMocks());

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

  it('cancels a scheduled resize when unmounted immediately', () => {
    const raf = vi.spyOn(window, 'requestAnimationFrame').mockReturnValue(41);
    const cancelRaf = vi.spyOn(window, 'cancelAnimationFrame').mockImplementation(() => {});
    const { unmount } = render(<SitePinMap latitude="" longitude="" radiusMeters={null} onPositionChange={vi.fn()} />);

    unmount();

    expect(raf).toHaveBeenCalledTimes(1);
    expect(cancelRaf).toHaveBeenCalledWith(41);
  });
});
