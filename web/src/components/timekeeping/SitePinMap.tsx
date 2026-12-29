import { useEffect, useRef, useState, type ReactElement, type RefObject } from 'react';
import L, { type Circle, type Map as LeafletMap, type Marker } from 'leaflet';
import { MapPin, Maximize2 } from 'lucide-react';
import 'leaflet/dist/leaflet.css';
import { Button } from '@/components/ui/button';
import { cn } from '@/lib/utils';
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

function previewPinIcon(): L.DivIcon {
  return L.divIcon({
    className: 'site-pin-map__icon',
    html: '<svg aria-hidden="true" viewBox="0 0 24 30" width="24" height="30" xmlns="http://www.w3.org/2000/svg"><path d="M12 1C5.92 1 1 5.92 1 12c0 7.75 11 17 11 17s11-9.25 11-17C23 5.92 18.08 1 12 1Z" fill="#0f766e" stroke="#fff" stroke-width="2"/><circle cx="12" cy="11.5" r="3.75" fill="#fff"/></svg>',
    iconSize: [24, 30],
    iconAnchor: [12, 29],
  });
}

function previewZoom(radiusMeters: number): number {
  if (radiusMeters <= 75) return 17;
  if (radiusMeters <= 175) return 16;
  if (radiusMeters <= 350) return 15;
  if (radiusMeters <= 750) return 14;
  if (radiusMeters <= 1500) return 13;
  return 12;
}

function fitPreviewToCircle(container: HTMLDivElement, map: LeafletMap, position: [number, number], radiusMeters: number, circle: Circle | null): void {
  map.setView(position, previewZoom(radiusMeters), { animate: false });
  if (
    container.clientWidth > 0
    && container.clientHeight > 0
    && circle
    && typeof circle.getBounds === 'function'
    && typeof map.fitBounds === 'function'
  ) {
    map.fitBounds(circle.getBounds(), { padding: [12, 12], maxZoom: 17, animate: false });
  }
}

export interface SitePinMapProps {
  latitude: string;
  longitude: string;
  radiusMeters: number | null;
  disabled?: boolean;
  onPositionChange: (latitude: string, longitude: string) => void;
  /** When set, shows an "Expand map" button above the map canvas. */
  onExpand?: () => void;
  /** Optional ref for the "Expand map" trigger (used to restore focus after closing the modal). */
  expandButtonRef?: RefObject<HTMLButtonElement | null>;
  /** Unmount the inline Leaflet canvas while an expanded modal is open (keeps the Expand button mounted for focus return). */
  paused?: boolean;
  /** Stretch the map canvas to fill its parent flex container (used inside the expanded modal). */
  fillHeight?: boolean;
  /** Hide the footer instruction caption (used in compact full-height modal layouts). */
  hideCaption?: boolean;
  /** Accessible label for the interactive map canvas. */
  ariaLabel?: string;
  className?: string;
  mapClassName?: string;
}

/** Responsive OSM map for selecting a site geofence center. */
export function SitePinMap({
  latitude,
  longitude,
  radiusMeters,
  disabled = false,
  onPositionChange,
  onExpand,
  expandButtonRef,
  paused = false,
  fillHeight = false,
  hideCaption = false,
  ariaLabel = 'OpenStreetMap pin picker',
  className,
  mapClassName,
}: SitePinMapProps): ReactElement {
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
    if (paused) return undefined;
    const container = containerRef.current;
    if (!container) return undefined;
    const initial = validPosition(latitude, longitude);
    const map = L.map(container, { zoomControl: false, scrollWheelZoom: true })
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
    const settleTimer = window.setTimeout(resize, 150);
    window.addEventListener('resize', resize);
    const observer = typeof ResizeObserver !== 'undefined' ? new ResizeObserver(resize) : null;
    observer?.observe(container);

    return () => {
      cancelAnimationFrame(rafId);
      window.clearTimeout(settleTimer);
      window.removeEventListener('resize', resize);
      observer?.disconnect();
      map.remove();
      mapRef.current = null;
      markerRef.current = null;
      circleRef.current = null;
    };
    // Map setup re-initializes only when paused toggles; live callbacks and disabled state use refs.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [paused]);

  useEffect(() => {
    const map = mapRef.current;
    if (!map || paused) return;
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
  }, [latitude, longitude, radiusMeters, disabled, paused]);

  return (
    <section
      className={cn(fillHeight ? 'flex min-h-0 min-w-0 flex-1 flex-col gap-2' : 'min-w-0 space-y-2', className)}
      aria-label="Choose site location on map"
    >
      {onExpand && (
        <div className="flex flex-nowrap items-center justify-between gap-2 overflow-x-auto">
          <p className="min-w-0 truncate text-xs font-medium text-neutral-600">
            Tap the map or drag the pin
          </p>
          <Button
            ref={expandButtonRef}
            type="button"
            variant="outline"
            size="md"
            disabled={disabled}
            onClick={onExpand}
            className="shrink-0"
          >
            <span className="inline-flex items-center gap-2">
              <Maximize2 aria-hidden="true" className="size-4" />
              Expand map
            </span>
          </Button>
        </div>
      )}
      {paused ? (
        <div
          aria-hidden="true"
          className={cn(
            'w-full min-w-0 rounded-lg border border-neutral-200 bg-neutral-100',
            fillHeight ? 'min-h-0 flex-1' : 'h-64 sm:h-72',
            mapClassName,
          )}
        />
      ) : (
        <div
          ref={containerRef}
          data-dialog-work
          className={cn(
            'site-pin-map w-full min-w-0 overflow-hidden',
            fillHeight ? 'min-h-0 flex-1' : 'h-64 rounded-lg border border-neutral-300 sm:h-72',
            mapClassName,
          )}
          aria-label={ariaLabel}
        />
      )}
      {!hideCaption && (
        <p className="text-xs text-neutral-600">Tap the map or drag the pin to set the site location. Map tiles © OpenStreetMap contributors.</p>
      )}
    </section>
  );
}

export interface SitePinPreviewMapProps {
  latitude: number;
  longitude: number;
  radiusMeters: number;
  siteName?: string;
  className?: string;
}

/** Lightweight non-interactive OSM preview showing a saved site pin and its radius circle, mounted lazily on scroll. */
export function SitePinPreviewMap({
  latitude,
  longitude,
  radiusMeters,
  siteName,
  className,
}: SitePinPreviewMapProps): ReactElement | null {
  const wrapperRef = useRef<HTMLDivElement>(null);
  const containerRef = useRef<HTMLDivElement>(null);
  const mapRef = useRef<LeafletMap | null>(null);
  const markerRef = useRef<Marker | null>(null);
  const circleRef = useRef<Circle | null>(null);
  const validCoords = Number.isFinite(latitude) && Number.isFinite(longitude)
    && latitude >= -90 && latitude <= 90 && longitude >= -180 && longitude <= 180;
  const [visible, setVisible] = useState<boolean>(() => typeof IntersectionObserver === 'undefined');
  const latestRef = useRef({ latitude, longitude, radiusMeters });
  latestRef.current = { latitude, longitude, radiusMeters };

  useEffect(() => {
    if (visible || !validCoords) return undefined;
    const node = wrapperRef.current;
    if (!node || typeof IntersectionObserver === 'undefined') {
      setVisible(true);
      return undefined;
    }
    const observer = new IntersectionObserver(
      (entries) => {
        if (entries.some((entry) => entry.isIntersecting)) {
          setVisible(true);
          observer.disconnect();
        }
      },
      { rootMargin: '120px' },
    );
    observer.observe(node);
    return () => observer.disconnect();
  }, [visible, validCoords]);

  useEffect(() => {
    const container = containerRef.current;
    if (!container || !validCoords || !visible) return undefined;

    const current = latestRef.current;
    const position: [number, number] = [current.latitude, current.longitude];
    const map = L.map(container, {
      zoomControl: false,
      attributionControl: false,
      dragging: false,
      scrollWheelZoom: false,
      doubleClickZoom: false,
      boxZoom: false,
      keyboard: false,
      touchZoom: false,
    }).setView(position, previewZoom(current.radiusMeters), { animate: false });
    mapRef.current = map;

    L.tileLayer(TILE_URL, { maxZoom: 19, referrerPolicy: TILE_REFERRER_POLICY }).addTo(map);
    markerRef.current = L.marker(position, { icon: previewPinIcon(), interactive: false, keyboard: false }).addTo(map);
    if (current.radiusMeters > 0) {
      circleRef.current = L.circle(position, {
        radius: current.radiusMeters,
        color: '#0f766e',
        weight: 2,
        fillColor: '#14b8a6',
        fillOpacity: 0.16,
        interactive: false,
      }).addTo(map);
    }

    const syncSizeAndBounds = (): void => {
      const latest = latestRef.current;
      map.invalidateSize({ pan: false });
      fitPreviewToCircle(container, map, [latest.latitude, latest.longitude], latest.radiusMeters, circleRef.current);
    };

    const rafId = requestAnimationFrame(syncSizeAndBounds);
    const observer = typeof ResizeObserver !== 'undefined' ? new ResizeObserver(syncSizeAndBounds) : null;
    observer?.observe(container);

    return () => {
      cancelAnimationFrame(rafId);
      observer?.disconnect();
      map.remove();
      mapRef.current = null;
      markerRef.current = null;
      circleRef.current = null;
    };
  }, [validCoords, visible]);

  useEffect(() => {
    const container = containerRef.current;
    const map = mapRef.current;
    if (!container || !map || !validCoords || !visible) return;
    const position: [number, number] = [latitude, longitude];

    if (markerRef.current) {
      markerRef.current.setLatLng(position);
    } else {
      markerRef.current = L.marker(position, { icon: previewPinIcon(), interactive: false, keyboard: false }).addTo(map);
    }

    if (radiusMeters > 0) {
      if (circleRef.current) {
        circleRef.current.setLatLng(position).setRadius(radiusMeters);
      } else {
        circleRef.current = L.circle(position, {
          radius: radiusMeters,
          color: '#0f766e',
          weight: 2,
          fillColor: '#14b8a6',
          fillOpacity: 0.16,
          interactive: false,
        }).addTo(map);
      }
    } else {
      circleRef.current?.remove();
      circleRef.current = null;
    }

    fitPreviewToCircle(container, map, position, radiusMeters, circleRef.current);
  }, [latitude, longitude, radiusMeters, validCoords, visible]);

  if (!validCoords) return null;

  return (
    <div
      ref={wrapperRef}
      role="img"
      aria-label={siteName ? `Map preview for ${siteName}` : 'Site pin map preview'}
      className={cn(
        'site-pin-preview-map relative h-28 w-full overflow-hidden rounded-lg border border-neutral-200 bg-neutral-100 sm:h-24 sm:w-44 sm:shrink-0',
        className,
      )}
    >
      {visible ? (
        <>
          <div ref={containerRef} aria-hidden="true" tabIndex={-1} className="pointer-events-none h-full w-full select-none" />
          <span
            aria-hidden="true"
            className="pointer-events-none absolute right-2 bottom-2 z-[1] rounded bg-white/85 px-2 py-1 text-[10px] leading-none text-neutral-600"
          >
            © OSM
          </span>
        </>
      ) : (
        <div aria-hidden="true" className="flex h-full w-full items-center justify-center text-neutral-400">
          <MapPin className="size-5" />
        </div>
      )}
    </div>
  );
}
