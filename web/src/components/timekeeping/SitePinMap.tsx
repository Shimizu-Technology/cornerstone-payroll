import { useEffect, useRef, type ReactElement } from 'react';
import L, { type Circle, type Map as LeafletMap, type Marker } from 'leaflet';
import 'leaflet/dist/leaflet.css';
import './SitePinMap.css';

const GUAM_CENTER: [number, number] = [13.4443, 144.7937];
const TILE_URL = 'https://tile.openstreetmap.org/{z}/{x}/{y}.png';
const TILE_ATTRIBUTION = '&copy; <a href="https://www.openstreetmap.org/copyright">OpenStreetMap contributors</a>';
// The staff site sends Referrer-Policy: no-referrer, and OSM's volunteer tile
// servers refuse (403) a tile request without a Referer. Tiles send only our
// origin, never the page path.
const TILE_REFERRER_POLICY = 'strict-origin-when-cross-origin';

function validPosition(latitude: string, longitude: string): [number, number] | null {
  if (!latitude.trim() || !longitude.trim()) return null;
  const lat = Number(latitude);
  const lng = Number(longitude);
  if (!Number.isFinite(lat) || !Number.isFinite(lng) || lat < -90 || lat > 90 || lng < -180 || lng > 180) return null;
  return [lat, lng];
}

function pinIcon(): L.DivIcon {
  return L.divIcon({
    className: 'site-pin-map__icon',
    html: '<svg aria-hidden="true" viewBox="0 0 32 40" width="32" height="40" xmlns="http://www.w3.org/2000/svg"><path d="M16 1C7.72 1 1 7.72 1 16c0 10.5 15 23 15 23s15-12.5 15-23C31 7.72 24.28 1 16 1Z" fill="#0f766e" stroke="#fff" stroke-width="2"/><circle cx="16" cy="15.5" r="5" fill="#fff"/></svg>',
    iconSize: [32, 40],
    iconAnchor: [16, 39],
  });
}

export interface SitePinMapProps {
  latitude: string;
  longitude: string;
  radiusMeters: number | null;
  disabled?: boolean;
  onPositionChange: (latitude: string, longitude: string) => void;
}

/** Responsive OSM map for selecting a site geofence center. */
export function SitePinMap({ latitude, longitude, radiusMeters, disabled = false, onPositionChange }: SitePinMapProps): ReactElement {
  const containerRef = useRef<HTMLDivElement>(null);
  const mapRef = useRef<LeafletMap | null>(null);
  const markerRef = useRef<Marker | null>(null);
  const circleRef = useRef<Circle | null>(null);
  const onPositionChangeRef = useRef(onPositionChange);
  const disabledRef = useRef(disabled);
  const lastPositionRef = useRef<string | null>(null);

  onPositionChangeRef.current = onPositionChange;
  disabledRef.current = disabled;

  useEffect(() => {
    if (!containerRef.current) return undefined;
    const initial = validPosition(latitude, longitude);
    const map = L.map(containerRef.current, { zoomControl: false, scrollWheelZoom: true })
      .setView(initial ?? GUAM_CENTER, initial ? 16 : 12);
    mapRef.current = map;
    L.tileLayer(TILE_URL, { attribution: TILE_ATTRIBUTION, maxZoom: 19, referrerPolicy: TILE_REFERRER_POLICY }).addTo(map);
    L.control.zoom({ position: 'topright' }).addTo(map);

    map.on('click', (event: L.LeafletMouseEvent) => {
      if (disabledRef.current) return;
      onPositionChangeRef.current(event.latlng.lat.toFixed(6), event.latlng.lng.toFixed(6));
    });
    lastPositionRef.current = initial ? `${initial[0]},${initial[1]}` : null;
    const resize = (): void => { map.invalidateSize({ pan: false }); };
    const rafId = requestAnimationFrame(resize);

    return () => {
      cancelAnimationFrame(rafId);
      map.remove();
      mapRef.current = null;
      markerRef.current = null;
      circleRef.current = null;
    };
    // Map setup is intentionally one-time; current callbacks and disabled state use refs.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  useEffect(() => {
    const map = mapRef.current;
    if (!map) return;
    const position = validPosition(latitude, longitude);

    if (!position) {
      markerRef.current?.remove();
      circleRef.current?.remove();
      markerRef.current = null;
      circleRef.current = null;
      lastPositionRef.current = null;
      return;
    }

    const [lat, lng] = position;
    const key = `${lat},${lng}`;
    if (!markerRef.current) {
      markerRef.current = L.marker(position, { icon: pinIcon(), draggable: !disabled }).addTo(map);
      markerRef.current.on('dragend', () => {
        if (disabledRef.current || !markerRef.current) return;
        const point = markerRef.current.getLatLng();
        onPositionChangeRef.current(point.lat.toFixed(6), point.lng.toFixed(6));
      });
    } else {
      markerRef.current.setLatLng(position);
      markerRef.current.dragging?.[disabled ? 'disable' : 'enable']();
    }

    if (radiusMeters !== null && radiusMeters > 0) {
      if (circleRef.current) circleRef.current.setLatLng(position).setRadius(radiusMeters);
      else circleRef.current = L.circle(position, { radius: radiusMeters, color: '#0f766e', weight: 2, fillColor: '#14b8a6', fillOpacity: 0.12 }).addTo(map);
    } else {
      circleRef.current?.remove();
      circleRef.current = null;
    }

    if (lastPositionRef.current !== key) {
      const nextZoom = Math.max(map.getZoom(), 16);
      map.flyTo(position, nextZoom, { animate: true, duration: 0.35 });
      lastPositionRef.current = key;
    }
  }, [latitude, longitude, radiusMeters, disabled]);

  return (
    <section className="min-w-0 space-y-1.5" aria-label="Choose site location on map">
      <div ref={containerRef} className="site-pin-map h-64 w-full min-w-0 overflow-hidden rounded-lg border border-neutral-300 sm:h-72" aria-label="OpenStreetMap pin picker" />
      <p className="text-xs text-neutral-600">Tap the map or drag the pin to set the site location. Map tiles © OpenStreetMap contributors.</p>
    </section>
  );
}
