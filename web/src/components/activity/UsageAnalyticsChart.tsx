import { useCallback, useMemo, useRef, useState } from 'react';
import { BarChart3, ChevronLeft, ChevronRight, Table2 } from 'lucide-react';
import { cn } from '@/lib/utils';
import type { ActivityOverviewResponse, DailyActiveUsersPoint } from '@/services/activity';

interface UsageAnalyticsChartProps {
  analytics: ActivityOverviewResponse['analytics'];
}

const CHART_HEIGHT = 200;
const PLOT_TOP = 16;
const PLOT_BOTTOM = 168;
const PLOT_LEFT = 36;
const PLOT_RIGHT = 640;
const VIEWBOX_WIDTH = PLOT_RIGHT + 12;
const PLOT_WIDTH = PLOT_RIGHT - PLOT_LEFT;
const PLOT_HEIGHT = PLOT_BOTTOM - PLOT_TOP;

export function UsageAnalyticsChart({ analytics }: UsageAnalyticsChartProps) {
  const [viewMode, setViewMode] = useState<'chart' | 'table'>('chart');
  const [selectedIndex, setSelectedIndex] = useState<number | null>(null);
  const svgRef = useRef<SVGSVGElement | null>(null);

  const series = analytics.daily_active_users;
  const maxTotal = useMemo(() => {
    const highest = series.reduce((acc, point) => Math.max(acc, point.total), 0);
    if (highest <= 4) return 4;
    return Math.ceil(highest / 2) * 2;
  }, [series]);

  const yTicks = useMemo(() => {
    const mid = Math.round(maxTotal / 2);
    return [0, mid, maxTotal];
  }, [maxTotal]);

  const effectiveIndex =
    series.length === 0
      ? null
      : selectedIndex !== null && selectedIndex >= 0 && selectedIndex < series.length
        ? selectedIndex
        : series.length - 1;

  const activePoint: DailyActiveUsersPoint | null =
    effectiveIndex !== null ? series[effectiveIndex] ?? null : null;

  const hasAnyUsage = series.some((d) => d.total > 0);
  const topAreas = analytics.top_areas;
  const maxAreaVisits = topAreas.reduce((acc, item) => Math.max(acc, item.visits), 1);

  const selectIndexFromClientX = useCallback(
    (clientX: number) => {
      const svg = svgRef.current;
      if (!svg || series.length === 0) return;
      const rect = svg.getBoundingClientRect();
      if (rect.width <= 0) return;

      const svgX = ((clientX - rect.left) / rect.width) * VIEWBOX_WIDTH;
      const relative = (svgX - PLOT_LEFT) / PLOT_WIDTH;
      const rawIndex = Math.floor(relative * series.length);
      const clamped = Math.max(0, Math.min(series.length - 1, rawIndex));
      setSelectedIndex(clamped);
    },
    [series.length]
  );

  const stepSelection = useCallback(
    (delta: number) => {
      if (series.length === 0) return;
      setSelectedIndex((prev) => {
        const base = prev === null ? series.length - 1 : prev;
        return Math.max(0, Math.min(series.length - 1, base + delta));
      });
    },
    [series.length]
  );

  const handleChartKeyDown = (event: React.KeyboardEvent<HTMLDivElement>) => {
    if (series.length === 0) return;
    switch (event.key) {
      case 'ArrowLeft':
        event.preventDefault();
        stepSelection(-1);
        break;
      case 'ArrowRight':
        event.preventDefault();
        stepSelection(1);
        break;
      case 'Home':
        event.preventDefault();
        setSelectedIndex(0);
        break;
      case 'End':
        event.preventDefault();
        setSelectedIndex(series.length - 1);
        break;
    }
  };

  return (
    <div className="grid grid-cols-1 gap-5 lg:grid-cols-3">
      {/* Daily active users (30 days) */}
      <section
        aria-labelledby="daily-active-heading"
        className="rounded-2xl border border-neutral-200 bg-white p-5 shadow-xs dark:border-neutral-800 dark:bg-neutral-900 lg:col-span-2"
      >
        <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
          <div>
            <h2 id="daily-active-heading" className="font-display text-base font-bold text-neutral-950 dark:text-neutral-50">
              Active users per day
            </h2>
            <p className="mt-0.5 text-sm text-neutral-600 dark:text-neutral-400">
              Last {analytics.days} days (Guam time) · staff vs client logins
            </p>
          </div>
          <div className="inline-flex self-start rounded-xl border border-neutral-200 bg-neutral-50 p-1 dark:border-neutral-700 dark:bg-neutral-800" role="group" aria-label="Usage view mode">
            <button
              type="button"
              onClick={() => setViewMode('chart')}
              aria-pressed={viewMode === 'chart'}
              className={cn(
                'inline-flex min-h-9 items-center gap-1.5 rounded-lg px-3 text-xs font-semibold transition-colors',
                viewMode === 'chart'
                  ? 'bg-white text-neutral-950 shadow-xs dark:bg-neutral-900 dark:text-white'
                  : 'text-neutral-600 hover:text-neutral-900 dark:text-neutral-300 dark:hover:text-white'
              )}
            >
              <BarChart3 className="h-3.5 w-3.5" aria-hidden="true" />
              Chart
            </button>
            <button
              type="button"
              onClick={() => setViewMode('table')}
              aria-pressed={viewMode === 'table'}
              className={cn(
                'inline-flex min-h-9 items-center gap-1.5 rounded-lg px-3 text-xs font-semibold transition-colors',
                viewMode === 'table'
                  ? 'bg-white text-neutral-950 shadow-xs dark:bg-neutral-900 dark:text-white'
                  : 'text-neutral-600 hover:text-neutral-900 dark:text-neutral-300 dark:hover:text-white'
              )}
            >
              <Table2 className="h-3.5 w-3.5" aria-hidden="true" />
              Table
            </button>
          </div>
        </div>

        {/* Summary metrics + legend */}
        <div className="mt-4 flex flex-wrap items-center justify-between gap-3 border-b border-neutral-100 pb-3 text-xs dark:border-neutral-800">
          <div className="flex flex-wrap items-center gap-4 text-neutral-700 dark:text-neutral-300">
            <span className="inline-flex items-center gap-1.5 font-medium">
              <span className="h-2.5 w-2.5 rounded-xs bg-[#1d5fd2]" aria-hidden="true" />
              Staff ({analytics.summary.unique_staff} unique)
            </span>
            <span className="inline-flex items-center gap-1.5 font-medium">
              <span className="h-2.5 w-2.5 rounded-xs bg-[#0d9488]" aria-hidden="true" />
              Clients ({analytics.summary.unique_clients} unique)
            </span>
          </div>
          <div className="flex flex-wrap items-center gap-3 text-neutral-600 tabular-nums dark:text-neutral-400">
            <span>Avg {analytics.summary.avg_daily_active}/day</span>
            {analytics.summary.peak_day && (
              <span>
                Peak {analytics.summary.peak_day.total} ({analytics.summary.peak_day.label})
              </span>
            )}
          </div>
        </div>

        {!hasAnyUsage ? (
          <div className="py-10 text-center text-sm text-neutral-600 dark:text-neutral-400">
            No user activity recorded in the last {analytics.days} days yet. Daily counts fill in automatically as staff and clients sign in and work.
          </div>
        ) : viewMode === 'chart' ? (
          <div className="mt-4">
            {/* Selected day readout + touch-friendly day steppers */}
            <div className="mb-2 flex items-center justify-between gap-2 rounded-xl bg-neutral-50 px-3 py-2 text-xs text-neutral-700 dark:bg-neutral-800/70 dark:text-neutral-200">
              <div className="flex min-w-0 flex-1 flex-wrap items-center justify-between gap-x-3 gap-y-1" aria-live="polite" aria-atomic="true">
                {activePoint ? (
                  <>
                    <span className="font-semibold text-neutral-950 dark:text-white">
                      {activePoint.label} ({activePoint.date})
                    </span>
                    <span className="tabular-nums">
                      <strong className="text-neutral-950 dark:text-white">{activePoint.total}</strong> total ·{' '}
                      <span className="font-semibold text-[#1d5fd2] dark:text-[#60a5fa]">{activePoint.staff} staff</span> ·{' '}
                      <span className="font-semibold text-[#0d9488] dark:text-[#2dd4bf]">{activePoint.client} {activePoint.client === 1 ? 'client' : 'clients'}</span>
                    </span>
                  </>
                ) : (
                  <span>Tap, hover, or use arrow keys to inspect a day.</span>
                )}
              </div>
              {series.length > 1 && (
                <div className="flex shrink-0 items-center gap-1">
                  <button
                    type="button"
                    onClick={() => stepSelection(-1)}
                    disabled={effectiveIndex === 0}
                    aria-label="Previous day"
                    className="inline-flex h-8 w-8 items-center justify-center rounded-lg border border-neutral-200 bg-white text-neutral-700 hover:bg-neutral-100 disabled:opacity-40 dark:border-neutral-700 dark:bg-neutral-900 dark:text-neutral-200"
                  >
                    <ChevronLeft className="h-4 w-4" aria-hidden="true" />
                  </button>
                  <button
                    type="button"
                    onClick={() => stepSelection(1)}
                    disabled={effectiveIndex === series.length - 1}
                    aria-label="Next day"
                    className="inline-flex h-8 w-8 items-center justify-center rounded-lg border border-neutral-200 bg-white text-neutral-700 hover:bg-neutral-100 disabled:opacity-40 dark:border-neutral-700 dark:bg-neutral-900 dark:text-neutral-200"
                  >
                    <ChevronRight className="h-4 w-4" aria-hidden="true" />
                  </button>
                </div>
              )}
            </div>

            {/* Single focusable chart group with arrow-key navigation and touch tap/scrub support */}
            <div
              role="group"
              tabIndex={0}
              aria-label={`Daily active staff and client users over the last ${analytics.days} days. Use left and right arrow keys to inspect each day.`}
              onKeyDown={handleChartKeyDown}
              onFocus={() => {
                if (selectedIndex === null && series.length > 0) {
                  setSelectedIndex(series.length - 1);
                }
              }}
              className="w-full overflow-x-auto rounded-xl focus:outline-none focus-visible:ring-2 focus-visible:ring-primary-500 focus-visible:ring-offset-2 dark:focus-visible:ring-offset-neutral-900"
            >
              <svg
                ref={svgRef}
                viewBox={`0 0 ${VIEWBOX_WIDTH} ${CHART_HEIGHT}`}
                aria-hidden="true"
                onPointerDown={(event) => selectIndexFromClientX(event.clientX)}
                onPointerMove={(event) => {
                  if (event.pointerType === 'touch' || event.buttons === 1) {
                    selectIndexFromClientX(event.clientX);
                  }
                }}
                className="h-[200px] w-full min-w-[300px] cursor-pointer touch-pan-y select-none text-neutral-600 dark:text-neutral-400"
              >
                {/* Horizontal grid lines & Y-axis labels */}
                {yTicks.map((tick) => {
                  const y = PLOT_BOTTOM - (tick / maxTotal) * PLOT_HEIGHT;
                  return (
                    <g key={tick}>
                      <line
                        x1={PLOT_LEFT}
                        y1={y}
                        x2={PLOT_RIGHT}
                        y2={y}
                        stroke="currentColor"
                        strokeOpacity={tick === 0 ? 0.28 : 0.12}
                        strokeDasharray={tick === 0 ? undefined : '3 3'}
                      />
                      <text
                        x={PLOT_LEFT - 8}
                        y={y + 4}
                        textAnchor="end"
                        fontSize="11"
                        fill="currentColor"
                        fillOpacity={0.75}
                      >
                        {tick}
                      </text>
                    </g>
                  );
                })}

                {/* Stacked bars (non-focusable; keyboard navigation handled by parent group) */}
                {series.map((point, index) => {
                  const slotWidth = PLOT_WIDTH / Math.max(series.length, 1);
                  const barWidth = Math.max(6, Math.min(14, slotWidth * 0.68));
                  const x = PLOT_LEFT + index * slotWidth + (slotWidth - barWidth) / 2;

                  const staffHeight = (point.staff / maxTotal) * PLOT_HEIGHT;
                  const clientHeight = (point.client / maxTotal) * PLOT_HEIGHT;
                  const staffY = PLOT_BOTTOM - staffHeight;
                  const clientY = staffY - clientHeight;
                  const isSelected = effectiveIndex === index;
                  const showTick =
                    index === 0 ||
                    index === series.length - 1 ||
                    (index % 7 === 0 && series.length - 1 - index >= 4);

                  return (
                    <g
                      key={point.date}
                      onMouseEnter={() => setSelectedIndex(index)}
                      onClick={() => setSelectedIndex(index)}
                    >
                      {/* Full-column hit target */}
                      <rect
                        x={PLOT_LEFT + index * slotWidth}
                        y={PLOT_TOP}
                        width={slotWidth}
                        height={PLOT_HEIGHT}
                        fill="currentColor"
                        fillOpacity={isSelected ? 0.08 : 0}
                        rx={3}
                      />
                      {point.staff > 0 && (
                        <rect
                          x={x}
                          y={staffY}
                          width={barWidth}
                          height={Math.max(staffHeight, 2)}
                          fill="#1d5fd2"
                          rx={point.client === 0 ? 2 : 0}
                        />
                      )}
                      {point.client > 0 && (
                        <rect
                          x={x}
                          y={clientY}
                          width={barWidth}
                          height={Math.max(clientHeight, 2)}
                          fill="#0d9488"
                          rx={2}
                        />
                      )}
                      {showTick && (
                        <text
                          x={x + barWidth / 2}
                          y={CHART_HEIGHT - 6}
                          textAnchor={index === 0 ? 'start' : index === series.length - 1 ? 'end' : 'middle'}
                          fontSize="11.5"
                          fill="currentColor"
                          fillOpacity={0.78}
                        >
                          {point.label}
                        </text>
                      )}
                    </g>
                  );
                })}
              </svg>
            </div>
          </div>
        ) : (
          <div className="mt-4 max-h-64 overflow-y-auto rounded-xl border border-neutral-200 dark:border-neutral-800">
            <table className="min-w-full divide-y divide-neutral-200 text-sm dark:divide-neutral-800">
              <thead className="sticky top-0 bg-neutral-50 text-xs font-semibold text-neutral-600 dark:bg-neutral-800 dark:text-neutral-300">
                <tr>
                  <th scope="col" className="px-3 py-2 text-left">Date</th>
                  <th scope="col" className="px-3 py-2 text-right">Staff</th>
                  <th scope="col" className="px-3 py-2 text-right">Clients</th>
                  <th scope="col" className="px-3 py-2 text-right">Total</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-neutral-100 tabular-nums dark:divide-neutral-800">
                {[...series].reverse().map((row) => (
                  <tr key={row.date} className="hover:bg-neutral-50/70 dark:hover:bg-neutral-800/40">
                    <td className="px-3 py-2 font-medium text-neutral-900 dark:text-neutral-100">
                      {row.label} <span className="text-xs font-normal text-neutral-500">({row.date})</span>
                    </td>
                    <td className="px-3 py-2 text-right text-neutral-700 dark:text-neutral-300">{row.staff}</td>
                    <td className="px-3 py-2 text-right text-neutral-700 dark:text-neutral-300">{row.client}</td>
                    <td className="px-3 py-2 text-right font-semibold text-neutral-950 dark:text-white">{row.total}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </section>

      {/* Most-used areas */}
      <section
        aria-labelledby="top-areas-heading"
        className="rounded-2xl border border-neutral-200 bg-white p-5 shadow-xs dark:border-neutral-800 dark:bg-neutral-900"
      >
        <h2 id="top-areas-heading" className="font-display text-base font-bold text-neutral-950 dark:text-neutral-50">
          Most-used areas
        </h2>
        <p className="mt-0.5 text-sm text-neutral-600 dark:text-neutral-400">
          Top sections over the last {analytics.days} days
        </p>

        {topAreas.length === 0 ? (
          <p className="mt-6 text-sm text-neutral-600 dark:text-neutral-400">
            Area usage starts collecting as people navigate the app.
          </p>
        ) : (
          <ol className="mt-4 space-y-3">
            {topAreas.map((item) => {
              const pct = Math.max(6, Math.round((item.visits / maxAreaVisits) * 100));
              return (
                <li key={item.area}>
                  <div className="flex items-baseline justify-between gap-2 text-sm">
                    <span className="truncate font-medium text-neutral-900 dark:text-neutral-100">{item.label}</span>
                    <span className="shrink-0 text-xs text-neutral-600 tabular-nums dark:text-neutral-400">
                      {item.unique_users} {item.unique_users === 1 ? 'user' : 'users'} · {item.visits} {item.visits === 1 ? 'visit' : 'visits'}
                    </span>
                  </div>
                  <div className="mt-1.5 h-2 w-full overflow-hidden rounded-full bg-neutral-100 dark:bg-neutral-800" aria-hidden="true">
                    <div
                      className="h-full rounded-full bg-primary-600 dark:bg-primary-400"
                      style={{ width: `${pct}%` }}
                    />
                  </div>
                </li>
              );
            })}
          </ol>
        )}
      </section>
    </div>
  );
}
