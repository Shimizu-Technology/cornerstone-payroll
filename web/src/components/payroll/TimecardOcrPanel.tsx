import { apiErrorCode } from '@/lib/api-error-code';
import { usePaycheckHoursPrompt } from './usePaycheckHoursPrompt';
import { formatDateRange } from '@/lib/display-date';
import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useState, useCallback, useEffect, useRef } from 'react';
import { RotateCcw, RotateCw } from 'lucide-react';
import { timecardsApi, punchEntriesApi, employeesApi } from '@/services/api';
import type { TimecardData, PunchEntryData } from '@/services/api';
import type { Employee, PayrollItem } from '@/types';
import { Button } from '@/components/ui/button';
import { Card } from '@/components/ui/card';
import { Badge } from '@/components/ui/badge';
import { Select } from '@/components/ui/select';
import { controlClassName } from '@/components/ui/field-styles';
import { formatCurrency } from '@/lib/utils';
import { appScroller } from '@/lib/app-scroll';

// ──── Time format helpers ──────────────────────────────
function to12h(time24: string | null): string {
  if (!time24) return '';
  const [hStr, mStr] = time24.split(':');
  let h = parseInt(hStr, 10);
  const m = mStr || '00';
  if (isNaN(h)) return time24;
  const ampm = h >= 12 ? 'PM' : 'AM';
  if (h === 0) h = 12;
  else if (h > 12) h -= 12;
  return `${h}:${m} ${ampm}`;
}

function to24h(time12: string): string | null {
  const raw = time12.trim();
  if (!raw) return null;

  // Already 24h format (e.g. "13:05")
  if (/^\d{1,2}:\d{2}$/.test(raw) && !raw.match(/[APap]/)) return raw;

  const match = raw.match(/^(\d{1,2}):?(\d{2})?\s*([APap][Mm]?)$/);
  if (!match) return raw;

  let h = parseInt(match[1], 10);
  const m = match[2] || '00';
  const period = match[3].toUpperCase();

  if (period.startsWith('P') && h < 12) h += 12;
  if (period.startsWith('A') && h === 12) h = 0;

  return `${h.toString().padStart(2, '0')}:${m}`;
}

const PUNCH_TIME_FIELDS = ['clock_in', 'lunch_out', 'lunch_in', 'clock_out', 'in3', 'out3'] as const;

function parseTimeMinutes(value: string): number | null {
  const normalized = to24h(value);
  if (!normalized) return null;

  const match = normalized.match(/^(\d{1,2}):(\d{2})$/);
  if (!match) return null;

  const hours = Number(match[1]);
  const minutes = Number(match[2]);
  if (hours < 0 || hours > 23 || minutes < 0 || minutes > 59) return null;

  return hours * 60 + minutes;
}

function calculatePunchHours(entry: Partial<Record<typeof PUNCH_TIME_FIELDS[number], string | null | undefined>>): number | null {
  const clockIn = parseTimeMinutes(entry.clock_in || '');
  const lunchOut = parseTimeMinutes(entry.lunch_out || '');
  const lunchIn = parseTimeMinutes(entry.lunch_in || '');
  const clockOut = parseTimeMinutes(entry.clock_out || '');
  const in3 = parseTimeMinutes(entry.in3 || '');
  const out3 = parseTimeMinutes(entry.out3 || '');
  const pairs: Array<[number, number]> = [];

  if (lunchOut !== null && lunchIn !== null) {
    if (clockIn !== null) pairs.push([clockIn, lunchOut]);
    if (clockOut !== null) pairs.push([lunchIn, clockOut]);
  } else if (clockIn !== null && clockOut !== null) {
    pairs.push([clockIn, clockOut]);
  } else if (clockIn !== null && lunchOut !== null) {
    pairs.push([clockIn, lunchOut]);
  }
  if (in3 !== null && out3 !== null) pairs.push([in3, out3]);

  if (pairs.length === 0) return null;

  let totalMinutes = 0;
  for (const [start, pairEnd] of pairs) {
    let end = pairEnd;
    if (end < start) end += 24 * 60;
    totalMinutes += end - start;
  }

  return Math.max(Math.round((totalMinutes / 60) * 100) / 100, 0);
}

function calculateEditableHours(entry: EditableEntry): number | null {
  return calculatePunchHours(entry);
}

function calculateEntryHours(entry: PunchEntryData): number | null {
  return calculatePunchHours(entry);
}

function confidenceColor(c: number | null): string {
  if (c === null) return 'bg-neutral-100 text-neutral-600';
  if (c >= 0.9) return 'bg-green-100 text-green-800';
  if (c >= 0.7) return 'bg-yellow-100 text-yellow-800';
  return 'bg-red-100 text-red-800';
}

function statusBadge(status: string) {
  const colors: Record<string, string> = {
    pending: 'bg-neutral-200 text-neutral-700',
    processing: 'bg-blue-100 text-blue-700',
    complete: 'bg-yellow-100 text-yellow-800',
    failed: 'bg-red-100 text-red-800',
    reviewed: 'bg-green-100 text-green-800',
  };
  return <Badge className={colors[status] || 'bg-neutral-100'}>{status}</Badge>;
}

const toNumber = (value: unknown): number => {
  const parsed = typeof value === 'number' ? value : Number(value);
  return Number.isFinite(parsed) ? parsed : 0;
};

// ──── Spinner ──────────────────────────────────────────
function Spinner({ size = 'md' }: { size?: 'sm' | 'md' | 'lg' }) {
  const px = size === 'sm' ? 'w-4 h-4' : size === 'lg' ? 'w-8 h-8' : 'w-6 h-6';
  return (
    <svg className={`${px} animate-spin text-indigo-600`} viewBox="0 0 24 24" fill="none">
      <circle className="opacity-25" cx="12" cy="12" r="10" stroke="currentColor" strokeWidth="4" />
      <path className="opacity-75" fill="currentColor" d="M4 12a8 8 0 018-8V0C5.373 0 0 5.373 0 12h4z" />
    </svg>
  );
}

// ──── Upload Section ──────────────────────────────────
function UploadSection({ payPeriodId, onUploaded }: { payPeriodId?: number; onUploaded: () => void }) {
  const [uploading, setUploading] = useState(false);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState('');
  const [dragOver, setDragOver] = useState(false);

  const handleFiles = async (files: FileList | null) => {
    if (!files?.length) return;
    setUploading(true);
    setError('');

    try {
      for (const file of Array.from(files)) {
        await timecardsApi.upload(file, payPeriodId);
      }
      onUploaded();
    } catch (e) {
      setError(e instanceof Error ? e.message : 'Upload failed');
    } finally {
      setUploading(false);
    }
  };

  return (
    <div
      className={`border-2 border-dashed rounded-lg p-6 text-center transition-colors ${
        dragOver ? 'border-indigo-400 bg-indigo-50' : 'border-neutral-300 hover:border-neutral-400'
      }`}
      onDragOver={(e) => { e.preventDefault(); setDragOver(true); }}
      onDragLeave={() => setDragOver(false)}
      onDrop={(e) => { e.preventDefault(); setDragOver(false); handleFiles(e.dataTransfer.files); }}
    >
      {uploading ? (
        <div className="flex flex-col items-center gap-3 py-4">
          <Spinner size="lg" />
          <p className="font-medium text-indigo-900">Uploading &amp; segmenting...</p>
          <p className="text-xs text-neutral-600">This should only take a few seconds.</p>
        </div>
      ) : (
        <>
          <p className="text-sm text-neutral-600 mb-3">
            Drag & drop timecard images or PDFs here, or click to browse
          </p>
          <input
            type="file"
            accept="image/*,.pdf"
            multiple
            className="hidden"
            id="timecard-upload"
            onChange={(e) => handleFiles(e.target.files)}
          />
          <Button variant="outline" onClick={() => document.getElementById('timecard-upload')?.click()}>
            Select Files
          </Button>
        </>
      )}
      {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}
    </div>
  );
}

// ──── Fuzzy name matching ────────────────────────────────
function normalizeForMatch(s: string): string {
  return s.toLowerCase().replace(/[^a-z]/g, '');
}

function findBestEmployeeMatch(ocrName: string | null, employees: Employee[]): number | '' {
  if (!ocrName || employees.length === 0) return '';
  const norm = normalizeForMatch(ocrName);
  if (!norm) return '';

  // Try exact normalized match first
  for (const emp of employees) {
    const full = normalizeForMatch(`${emp.first_name} ${emp.last_name}`);
    const reversed = normalizeForMatch(`${emp.last_name} ${emp.first_name}`);
    if (full === norm || reversed === norm) return emp.id;
  }

  // Try substring match (OCR name contains employee name or vice versa)
  for (const emp of employees) {
    const full = normalizeForMatch(`${emp.first_name} ${emp.last_name}`);
    if (norm.includes(full) || full.includes(norm)) return emp.id;

    const lastOnly = normalizeForMatch(emp.last_name);
    const firstOnly = normalizeForMatch(emp.first_name);
    if (lastOnly.length > 2 && norm.includes(lastOnly) && firstOnly.length > 1 && norm.includes(firstOnly)) {
      return emp.id;
    }
  }

  return '';
}

function activeHourlyWageRates(employee?: Employee) {
  return (employee?.wage_rates || []).filter((rate) => rate.active !== false && rate.id != null);
}

function employeeNeedsWageRateChoice(employee?: Employee) {
  if (!employee) return false;
  const isHourlyContractor = employee.employment_type === 'contractor' && employee.contractor_pay_type === 'hourly';
  return (employee.employment_type === 'hourly' || isHourlyContractor) && activeHourlyWageRates(employee).length > 1;
}

// ──── Timecard List Item (Inline Review) ──────────────────
function TimecardListItem({ tc, onSelect, onReprocess, onDelete, isDeleting, employees, payPeriodId, onTimecardUpdated, onPayrollUpdated }: {
  tc: TimecardData;
  onSelect: () => void;
  onReprocess: () => void;
  onDelete: () => void;
  isDeleting: boolean;
  employees: Employee[];
  payPeriodId?: number;
  onTimecardUpdated: (timecard: TimecardData) => void;
  onPayrollUpdated?: (payrollItem?: PayrollItem) => void;
}) {
  const isProcessing = tc.ocr_status === 'pending' || tc.ocr_status === 'processing';
  const punchesWithData = tc.punch_entries.filter((pe) => !pe.blank_day);
  const totalHours = punchesWithData.reduce((sum, pe) => sum + (calculateEntryHours(pe) ?? pe.hours_worked ?? 0), 0);
  const isComplete = tc.ocr_status === 'complete';
  const isReviewed = tc.ocr_status === 'reviewed';
  const hasAttention = tc.review_summary.attention_count > 0;

  const [selectedEmployeeId, setSelectedEmployeeId] = useState<number | ''>('');
  const [selectedWageRateId, setSelectedWageRateId] = useState<number | ''>('');
  const [reviewing, setReviewing] = useState(false);
  const [approving, setApproving] = useState(false);
  const [applying, setApplying] = useState(false);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState('');
  const [applyNotice, setApplyNotice, applyFeedbackAttempt] = useFeedbackState('');
  const selectedEmployee = employees.find((emp) => emp.id === selectedEmployeeId);
  const wageRateChoices = activeHourlyWageRates(selectedEmployee);
  const needsWageRateChoice = employeeNeedsWageRateChoice(selectedEmployee);

  // Re-run auto-match when employees finish loading (race condition fix)
  useEffect(() => {
    if (selectedEmployeeId === '' && employees.length > 0) {
      const match = findBestEmployeeMatch(tc.employee_name, employees);
      if (match !== '') setSelectedEmployeeId(match);
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [employees]);

  useEffect(() => {
    if (!needsWageRateChoice) {
      setSelectedWageRateId('');
      return;
    }

    const primary = wageRateChoices.find((rate) => rate.is_primary) || wageRateChoices[0];
    if (primary && !wageRateChoices.some((rate) => rate.id === selectedWageRateId)) {
      setSelectedWageRateId(Number(primary.id));
    }
  }, [needsWageRateChoice, selectedWageRateId, wageRateChoices]);

  const handleApproveAll = async () => {
    setApproving(true);
    setError('');
    try {
      for (const pe of tc.punch_entries) {
        if (pe.needs_attention && pe.review_state === 'unresolved') {
          await punchEntriesApi.update(pe.id, { review_state: 'approved', reviewed_by_name: 'Admin' } as Partial<PunchEntryData>);
        }
      }
      onTimecardUpdated(await timecardsApi.show(tc.id));
    } catch (e) {
      setError(e instanceof Error ? e.message : 'Approve failed');
    } finally {
      setApproving(false);
    }
  };

  const handleReview = async () => {
    setReviewing(true);
    setError('');
    try {
      onTimecardUpdated(await timecardsApi.review(tc.id, 'Admin'));
    } catch (e) {
      setError(e instanceof Error ? e.message : 'Review failed');
    } finally {
      setReviewing(false);
    }
  };

  const hoursPrompt = usePaycheckHoursPrompt();

  const handleApply = async () => {
    if (hoursPrompt.inFlight.current || !payPeriodId) return;
    hoursPrompt.inFlight.current = true;
    setApplying(true);
    setError('');
    setApplyNotice('');
    try {
      const empId = selectedEmployeeId || undefined;
      const wageRateId = needsWageRateChoice ? selectedWageRateId || undefined : undefined;
      const response = await timecardsApi.applyToPayroll(
        tc.id,
        payPeriodId,
        empId ? Number(empId) : undefined,
        wageRateId ? Number(wageRateId) : undefined,
        hoursPrompt.confirmHighHours,
      );
      if (response.kept_saved_hours) {
        setApplyNotice('Kept the saved hours.');
        return;
      }
      if (response.timecard) onTimecardUpdated(response.timecard);
      onPayrollUpdated?.(response.payroll_item);
    } catch (e) {
      if (apiErrorCode(e) !== 'high_hours_canceled') setError(e instanceof Error ? e.message : 'Apply failed');
    } finally {
      hoursPrompt.inFlight.current = false;
      setApplying(false);
    }
  };

  const busy = reviewing || approving || applying;

  // Processing state — compact row
  if (isProcessing) {
    return (
      <div className={`p-3 border rounded-lg bg-indigo-50/50 border-indigo-200 ${isDeleting ? 'opacity-50' : ''}`}>
        <div className="flex items-center gap-3">
          <div className="w-10 h-14 flex items-center justify-center rounded border border-indigo-200 bg-indigo-50 shrink-0">
            <Spinner size="sm" />
          </div>
          <div className="flex-1">
            <span className="font-medium text-sm">Reading punch times...</span>
            <p className="text-xs text-neutral-600 mt-0.5">OCR is running in the background. This takes 60-90 seconds per card.</p>
          </div>
          <Button size="sm" variant="outline" className="text-red-600 shrink-0" onClick={onDelete} disabled={isDeleting}>
            {isDeleting ? 'Deleting...' : 'Delete'}
          </Button>
        </div>
      </div>
    );
  }

  return (
    <div className={`border rounded-lg transition-all ${isDeleting ? 'opacity-50 pointer-events-none scale-[0.98]' : ''} ${
      isReviewed ? 'border-green-200 bg-green-50/30' :
      isComplete && hasAttention ? 'border-orange-200 bg-orange-50/30' :
      isComplete ? 'border-blue-200 bg-blue-50/20' :
      tc.ocr_status === 'failed' ? 'border-red-200 bg-red-50/30' : ''
    }`}>
      {/* Main summary row — always visible */}
      <div className="flex items-center gap-3 p-3 cursor-pointer hover:bg-neutral-50/50 rounded-t-lg" onClick={onSelect}>
        {tc.image_url ? (
          <img src={tc.image_url} alt="Timecard" className="w-20 h-28 object-cover rounded border shrink-0" />
        ) : (
          <div className="w-20 h-28 rounded border bg-neutral-100 shrink-0" />
        )}

        <div className="flex-1 min-w-0">
          <div className="flex items-center gap-2 flex-wrap">
            <span className="font-medium text-sm truncate">
              {tc.employee_name || 'Unknown Employee'}
            </span>
            {statusBadge(tc.ocr_status)}
            {tc.overall_confidence !== null && (
              <Badge className={confidenceColor(tc.overall_confidence)}>
                {(tc.overall_confidence * 100).toFixed(0)}%
              </Badge>
            )}
          </div>
          <div className="flex items-center gap-3 text-xs text-neutral-600 mt-0.5">
            {tc.period_start && tc.period_end ? (
              <span>{formatDateRange(tc.period_start, tc.period_end)}</span>
            ) : (
              <span>Period not detected</span>
            )}
            {hasAttention && (
              <span className="text-orange-600 font-medium">
                {tc.review_summary.attention_count} need attention
              </span>
            )}
          </div>
        </div>

        {/* Total hours — prominent */}
        <div className="text-right shrink-0 mr-2">
          <p className="text-lg font-bold tabular-nums">{totalHours.toFixed(2)}</p>
          <p className="text-xs text-neutral-600">hours</p>
        </div>

        <div className="flex gap-1 shrink-0" onClick={(e) => e.stopPropagation()}>
          {tc.ocr_status === 'failed' && (
            <Button size="sm" variant="outline" onClick={onReprocess}>Retry OCR</Button>
          )}
          <Button size="sm" variant="outline" className="text-red-600" onClick={onDelete} disabled={isDeleting}>
            {isDeleting ? 'Deleting...' : 'Delete'}
          </Button>
        </div>
      </div>

      {/* Inline action row — for complete/reviewed cards with a pay period */}
      {(isComplete || isReviewed) && payPeriodId && (
        <div className="px-3 pb-3 pt-1 border-t border-neutral-100" onClick={(e) => e.stopPropagation()}>
          {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}
          {applyNotice && <ActionFeedback retryKey={applyFeedbackAttempt} tone="info" message={applyNotice} />}

          <div className="flex items-center gap-3 flex-wrap">
            {/* Employee assignment dropdown */}
            <div className="flex items-center gap-2">
              <span className="text-xs font-medium text-neutral-600">Assign to:</span>
              <Select
                className="max-w-[220px] py-1.5"
                value={selectedEmployeeId}
                onChange={(e) => {
                  setSelectedEmployeeId(e.target.value ? Number(e.target.value) : '');
                  setSelectedWageRateId('');
                }}
                disabled={busy}
              >
                <option value="">Auto-match ({tc.employee_name || '?'})</option>
                {employees.map((emp) => (
                  <option key={emp.id} value={emp.id}>
                    {emp.first_name} {emp.last_name}
                  </option>
                ))}
              </Select>
            </div>
            {needsWageRateChoice && (
              <div className="flex items-center gap-2">
                <span className="text-xs font-medium text-neutral-600">Apply hours to:</span>
                <Select
                  className="max-w-[220px] py-1.5"
                  value={selectedWageRateId}
                  onChange={(e) => setSelectedWageRateId(e.target.value ? Number(e.target.value) : '')}
                  disabled={busy}
                >
                  {wageRateChoices.map((rate) => (
                    <option key={rate.id} value={rate.id ?? ''}>
                      {rate.label} ({formatCurrency(toNumber(rate.rate))}/hr)
                    </option>
                  ))}
                </Select>
              </div>
            )}

            <div className="flex-1" />

            {/* Action buttons based on status */}
            {isComplete && hasAttention && (
              <Button size="sm" variant="outline" onClick={handleApproveAll} disabled={busy}>
                {approving ? <><Spinner size="sm" /> Approving...</> : `Approve ${tc.review_summary.attention_count} Flagged`}
              </Button>
            )}

            {isComplete && !hasAttention && (
              <Button size="sm" onClick={handleReview} disabled={busy}>
                {reviewing ? <><Spinner size="sm" /> Marking...</> : 'Mark Reviewed'}
              </Button>
            )}

            {isReviewed && (
              <>
              <Button size="sm" className="bg-green-600 hover:bg-green-700" onClick={handleApply} disabled={busy || (needsWageRateChoice && !selectedWageRateId)}>
                {applying ? <><Spinner size="sm" /> Applying...</> : tc.applied_to_payroll_at ? 'Update Payroll Hours' : 'Apply to Payroll'}
              </Button>
              {tc.applied_to_payroll_at && (
                <Badge className="bg-green-100 text-green-800">
                  Applied{tc.applied_employee_name ? ` to ${tc.applied_employee_name}` : ''}
                </Badge>
              )}
              </>
            )}

            <Button size="sm" variant="outline" onClick={onSelect}>
              View Details
            </Button>
          </div>
        </div>
      )}

      {/* For standalone (no pay period) or failed, just show a view details link */}
      {(isComplete || isReviewed) && !payPeriodId && (
        <div className="px-3 pb-3 pt-1 border-t border-neutral-100">
          <div className="flex items-center gap-3">
            <span className="text-xs text-neutral-600">
              {isReviewed ? 'Reviewed' : 'Ready for review'} — {punchesWithData.length} entries, {totalHours.toFixed(2)} total hours
            </span>
            <div className="flex-1" />
            <Button size="sm" variant="outline" onClick={onSelect}>
              View Details
            </Button>
          </div>
        </div>
      )}
      {hoursPrompt.dialog}
    </div>
  );
}

// ──── Inline-editable time input ───────────────────────
function TimeInput({ value, onChange, label, disabled }: { value: string; onChange: (v: string) => void; label: string; disabled?: boolean }) {
  return (
    <input
      className="w-[5.5rem] text-xs border border-neutral-200 rounded px-1.5 py-1 font-mono focus:border-indigo-400 focus:ring-1 focus:ring-indigo-200 outline-none"
      value={value}
      onChange={(e) => onChange(e.target.value)}
      aria-label={label}
      disabled={disabled}
      placeholder="—"
    />
  );
}

// ──── Zoomable Image Viewer ─────────────────────────────
function ZoomableImage({
  originalSrc,
  enhancedSrc,
  alt,
}: {
  originalSrc: string | null;
  enhancedSrc: string | null;
  alt: string;
}) {
  const containerRef = useRef<HTMLDivElement>(null);
  const [zoom, setZoom] = useState(1);
  const [pan, setPan] = useState({ x: 0, y: 0 });
  const [dragging, setDragging] = useState(false);
  const [showOriginal, setShowOriginal] = useState(true);
  const [rotation, setRotation] = useState(0);
  const dragStart = useRef({ x: 0, y: 0, panX: 0, panY: 0 });

  const MAX_ZOOM = 8;
  const ZOOM_STEP = 0.5;
  const handleZoomIn = () => setZoom((z) => Math.min(z + ZOOM_STEP, MAX_ZOOM));
  const handleZoomOut = () => { setZoom((z) => { const next = Math.max(z - ZOOM_STEP, 1); if (next === 1) setPan({ x: 0, y: 0 }); return next; }); };
  const handleReset = () => { setZoom(1); setPan({ x: 0, y: 0 }); setRotation(0); };
  const rotateLeft = () => { setRotation((value) => (value + 270) % 360); setPan({ x: 0, y: 0 }); };
  const rotateRight = () => { setRotation((value) => (value + 90) % 360); setPan({ x: 0, y: 0 }); };

  const src = showOriginal ? (originalSrc || enhancedSrc) : (enhancedSrc || originalSrc);
  const hasBothImages = !!(originalSrc && enhancedSrc);

  useEffect(() => {
    const el = containerRef.current;
    if (!el) return;
    const onWheel = (e: WheelEvent) => {
      e.preventDefault();
      // Scale delta to trackpad sensitivity — small pinch gestures
      // produce deltaY ~1-4, mouse wheels produce ~100+
      const absDelta = Math.abs(e.deltaY);
      const step = absDelta > 50 ? 0.25 : Math.min(absDelta * 0.03, 0.15);
      const direction = e.deltaY > 0 ? -1 : 1;
      setZoom((z) => {
        const next = Math.max(1, Math.min(z + direction * step, MAX_ZOOM));
        if (next === 1) setPan({ x: 0, y: 0 });
        return Math.round(next * 100) / 100;
      });
    };
    el.addEventListener('wheel', onWheel, { passive: false });
    return () => el.removeEventListener('wheel', onWheel);
  }, []);

  const handleMouseDown = (e: React.MouseEvent) => {
    if (zoom <= 1) return;
    e.preventDefault();
    setDragging(true);
    dragStart.current = { x: e.clientX, y: e.clientY, panX: pan.x, panY: pan.y };
  };

  const handleMouseMove = (e: React.MouseEvent) => {
    if (!dragging) return;
    setPan({
      x: dragStart.current.panX + (e.clientX - dragStart.current.x),
      y: dragStart.current.panY + (e.clientY - dragStart.current.y),
    });
  };

  const handleMouseUp = () => setDragging(false);

  if (!src) return <div className="bg-neutral-100 rounded border h-96 flex items-center justify-center text-neutral-600">No image</div>;

  return (
    <div className="space-y-2">
      <div className="flex items-center gap-1 flex-wrap">
        <Button size="sm" variant="outline" onClick={handleZoomOut} disabled={zoom <= 1} className="px-2 py-1 text-xs">−</Button>
        <span className="text-xs text-neutral-600 w-12 text-center">{(zoom * 100).toFixed(0)}%</span>
        <Button size="sm" variant="outline" onClick={handleZoomIn} disabled={zoom >= MAX_ZOOM} className="px-2 py-1 text-xs">+</Button>
        <Button size="sm" variant="outline" onClick={rotateLeft} className="px-2 py-1 text-xs" title="Rotate left">
          <RotateCcw className="h-3.5 w-3.5" />
        </Button>
        <Button size="sm" variant="outline" onClick={rotateRight} className="px-2 py-1 text-xs" title="Rotate right">
          <RotateCw className="h-3.5 w-3.5" />
        </Button>
        {(zoom > 1 || rotation !== 0) && (
          <Button size="sm" variant="outline" onClick={handleReset} className="px-2 py-1 text-xs ml-1">Reset</Button>
        )}
      </div>
      {hasBothImages && (
        <div className="flex gap-1">
          <button
            className={`text-xs px-2 py-1 rounded border transition-colors ${showOriginal ? 'bg-indigo-100 border-indigo-300 text-indigo-800 font-medium' : 'bg-white border-neutral-200 text-neutral-500 hover:bg-neutral-50'}`}
            onClick={() => setShowOriginal(true)}
          >
            Original
          </button>
          <button
            className={`text-xs px-2 py-1 rounded border transition-colors ${!showOriginal ? 'bg-indigo-100 border-indigo-300 text-indigo-800 font-medium' : 'bg-white border-neutral-200 text-neutral-500 hover:bg-neutral-50'}`}
            onClick={() => setShowOriginal(false)}
          >
            Enhanced (B&W)
          </button>
        </div>
      )}
      <div
        ref={containerRef}
        className="overflow-hidden rounded border bg-neutral-900 select-none"
        style={{ cursor: zoom > 1 ? (dragging ? 'grabbing' : 'grab') : 'zoom-in', maxHeight: '70vh' }}
        onMouseDown={handleMouseDown}
        onMouseMove={handleMouseMove}
        onMouseUp={handleMouseUp}
        onMouseLeave={handleMouseUp}
        onClick={() => { if (zoom === 1) handleZoomIn(); }}
      >
        <img
          src={src}
          alt={alt}
          draggable={false}
          style={{
            width: `${zoom * 100}%`,
            maxWidth: 'none',
            transform: `translate(${pan.x}px, ${pan.y}px) rotate(${rotation}deg)`,
            transformOrigin: 'center center',
          }}
        />
      </div>
      {zoom === 1 && <p className="text-xs text-neutral-600 text-center">Click image or scroll to zoom, then drag to pan</p>}
    </div>
  );
}

// ──── Employee Selector ─────────────────────────────────
function EmployeeSelector({ currentName, employees, selectedEmployeeId, onSelectEmployee, onSaveName, disabled = false }: {
  currentName: string;
  employees: Employee[];
  selectedEmployeeId: number | '';
  onSelectEmployee: (id: number | '') => void;
  onSaveName: (name: string) => Promise<void>;
  disabled?: boolean;
}) {
  const [mode, setMode] = useState<'dropdown' | 'custom'>(employees.length > 0 ? 'dropdown' : 'custom');
  const [customName, setCustomName] = useState(currentName);
  const [savingCustom, setSavingCustom] = useState(false);

  const handleSaveCustom = async () => {
    setSavingCustom(true);
    await onSaveName(customName);
    setSavingCustom(false);
    setMode('dropdown');
  };

  if (mode === 'custom') {
    return (
      <div className="flex min-w-0 flex-wrap items-center gap-2">
        <input
          className="min-w-0 max-w-full border rounded px-2 py-1.5 text-sm w-64 focus:border-indigo-400 focus:ring-1 focus:ring-indigo-200 outline-none"
          disabled={disabled || savingCustom}
          value={customName}
          onChange={(e) => setCustomName(e.target.value)}
          placeholder="Enter employee name..."
        />
        <Button size="sm" onClick={handleSaveCustom} disabled={disabled || savingCustom || !customName.trim()}>
          {savingCustom ? <><Spinner size="sm" /> Saving...</> : 'Save'}
        </Button>
        {employees.length > 0 && (
          <Button size="sm" variant="outline" disabled={disabled || savingCustom} onClick={() => setMode('dropdown')}>Use Dropdown</Button>
        )}
      </div>
    );
  }

  return (
    <div className="flex min-w-0 flex-wrap items-center gap-2">
      <Select
        className="min-w-0 max-w-full sm:max-w-xs py-1.5"
        disabled={disabled}
        value={selectedEmployeeId}
        onChange={(e) => onSelectEmployee(e.target.value ? Number(e.target.value) : '')}
      >
        <option value="">Auto-match by name ({currentName || 'Unknown'})</option>
        {employees.map((emp) => (
          <option key={emp.id} value={emp.id}>
            {emp.first_name} {emp.last_name}
          </option>
        ))}
      </Select>
      <button
        className="text-xs text-indigo-600 hover:text-indigo-800 underline"
        disabled={disabled}
        onClick={() => setMode('custom')}
      >
        Edit name
      </button>
    </div>
  );
}

// ──── Date helpers ──────────────────────────────────────
function parseDateStr(d: string): Date | null {
  const parts = d.split('-');
  if (parts.length !== 3) return null;
  return new Date(Number(parts[0]), Number(parts[1]) - 1, Number(parts[2]));
}

function formatDateStr(d: Date): string {
  const y = d.getFullYear();
  const m = String(d.getMonth() + 1).padStart(2, '0');
  const day = String(d.getDate()).padStart(2, '0');
  return `${y}-${m}-${day}`;
}

function dayOfWeek(d: Date): string {
  return d.toLocaleDateString('en-US', { weekday: 'short' });
}

function generateDateRange(start: string, end: string): { date: string; dayOfMonth: number; dow: string }[] {
  const s = parseDateStr(start);
  const e = parseDateStr(end);
  if (!s || !e || s > e) return [];
  const result: { date: string; dayOfMonth: number; dow: string }[] = [];
  const cur = new Date(s);
  while (cur <= e) {
    result.push({ date: formatDateStr(cur), dayOfMonth: cur.getDate(), dow: dayOfWeek(cur) });
    cur.setDate(cur.getDate() + 1);
  }
  return result;
}

// ──── Timecard Detail / Review Screen ──────────────────
type EditableEntry = {
  id: number | null; // null = placeholder row (no punch entry exists yet)
  card_day: number | null;
  date: string;
  clock_in: string;
  lunch_out: string;
  lunch_in: string;
  clock_out: string;
  in3: string;
  out3: string;
  _isPlaceholder?: boolean;
  _dow?: string;
};

function buildEditableWithAllDates(
  entries: PunchEntryData[],
  periodStart: string | null,
  periodEnd: string | null,
): EditableEntry[] {
  if (!periodStart || !periodEnd) {
    return entries.filter((pe) => !pe.blank_day).map((pe) => ({
      id: pe.id,
      card_day: pe.card_day,
      date: pe.date || '',
      clock_in: to12h(pe.clock_in),
      lunch_out: to12h(pe.lunch_out),
      lunch_in: to12h(pe.lunch_in),
      clock_out: to12h(pe.clock_out),
      in3: to12h(pe.in3),
      out3: to12h(pe.out3),
    }));
  }

  const dateRange = generateDateRange(periodStart, periodEnd);
  const realEntries = entries.filter((pe) => !pe.blank_day);
  const entryByDate = new Map<string, PunchEntryData>();
  const entryByDay = new Map<number, PunchEntryData>();
  for (const pe of realEntries) {
    if (pe.date) entryByDate.set(pe.date, pe);
    if (pe.card_day != null) entryByDay.set(pe.card_day, pe);
  }

  const usedIds = new Set<number>();
  const result: EditableEntry[] = [];

  for (const { date, dayOfMonth, dow } of dateRange) {
    const pe = entryByDate.get(date) || entryByDay.get(dayOfMonth);
    if (pe && !usedIds.has(pe.id)) {
      usedIds.add(pe.id);
      result.push({
        id: pe.id,
        card_day: pe.card_day ?? dayOfMonth,
        date: pe.date || date,
        clock_in: to12h(pe.clock_in),
        lunch_out: to12h(pe.lunch_out),
        lunch_in: to12h(pe.lunch_in),
        clock_out: to12h(pe.clock_out),
        in3: to12h(pe.in3),
        out3: to12h(pe.out3),
        _dow: dow,
      });
    } else {
      result.push({
        id: null,
        card_day: dayOfMonth,
        date,
        clock_in: '',
        lunch_out: '',
        lunch_in: '',
        clock_out: '',
        in3: '',
        out3: '',
        _isPlaceholder: true,
        _dow: dow,
      });
    }
  }

  // Include any non-blank entries not matched to the date range (edge cases)
  for (const pe of realEntries) {
    if (!usedIds.has(pe.id)) {
      result.push({
        id: pe.id,
        card_day: pe.card_day,
        date: pe.date || '',
        clock_in: to12h(pe.clock_in),
        lunch_out: to12h(pe.lunch_out),
        lunch_in: to12h(pe.lunch_in),
        clock_out: to12h(pe.clock_out),
        in3: to12h(pe.in3),
        out3: to12h(pe.out3),
      });
    }
  }

  return result;
}

function TimecardDetail({ timecard: initialTc, onBack, payPeriodId, employees, onApplied }: {
  timecard: TimecardData;
  onBack: () => void;
  payPeriodId?: number;
  employees: Employee[];
  onApplied?: (timecard?: TimecardData, payrollItem?: PayrollItem) => void;
}) {
  const [tc, setTc] = useState(initialTc);
  const [editable, setEditable] = useState<EditableEntry[]>(() =>
    buildEditableWithAllDates(initialTc.punch_entries, initialTc.period_start, initialTc.period_end)
  );
  const [dirty, setDirty] = useState(false);
  const [saving, setSaving] = useState(false);
  const [reprocessing, setReprocessing] = useState(false);
  const [reviewing, setReviewing] = useState(false);
  const [applying, setApplying] = useState(false);
  const [selectedEmployeeId, setSelectedEmployeeId] = useState<number | ''>('');
  const [selectedWageRateId, setSelectedWageRateId] = useState<number | ''>('');
  const [error, setError, errorFeedbackAttempt] = useFeedbackState('');
  const [applyNotice, setApplyNotice, applyFeedbackAttempt] = useFeedbackState('');
  const [imageCollapsed, setImageCollapsed] = useState(false);
  const [savingName, setSavingName] = useState(false);
  const busy = saving || reprocessing || reviewing || applying || savingName;
  const selectedEmployee = employees.find((emp) => emp.id === selectedEmployeeId);
  const wageRateChoices = activeHourlyWageRates(selectedEmployee);
  const needsWageRateChoice = employeeNeedsWageRateChoice(selectedEmployee);

  const reload = useCallback(async () => {
    const fresh = await timecardsApi.show(tc.id);
    setTc(fresh);
    setEditable(buildEditableWithAllDates(fresh.punch_entries, fresh.period_start, fresh.period_end));
    setDirty(false);
  }, [tc.id]);

  useEffect(() => {
    if (selectedEmployeeId === '' && employees.length > 0) {
      const match = findBestEmployeeMatch(tc.employee_name, employees);
      if (match !== '') setSelectedEmployeeId(match);
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [employees, tc.employee_name]);

  useEffect(() => {
    if (!needsWageRateChoice) {
      setSelectedWageRateId('');
      return;
    }

    const primary = wageRateChoices.find((rate) => rate.is_primary) || wageRateChoices[0];
    if (primary && !wageRateChoices.some((rate) => rate.id === selectedWageRateId)) {
      setSelectedWageRateId(Number(primary.id));
    }
  }, [needsWageRateChoice, selectedWageRateId, wageRateChoices]);

  const editableTotalHours = editable.reduce((sum, entry) => sum + (calculateEditableHours(entry) || 0), 0);

  const updateField = (rowKey: string, field: keyof EditableEntry, value: string) => {
    setEditable((prev) => prev.map((e) => {
      const key = e.id != null ? `entry-${e.id}` : `placeholder-${e.date}`;
      return key === rowKey ? { ...e, [field]: value } : e;
    }));
    setDirty(true);
  };

  const handleSaveAll = async () => {
    if (busy) return;
    setSaving(true);
    setError('');
    try {
      for (const entry of editable) {
        if (entry._isPlaceholder || entry.id == null) {
          const hasAnyTime = PUNCH_TIME_FIELDS.some((f) => entry[f].trim() !== '');
          if (!hasAnyTime) continue;

          const createData: Record<string, string | number | null> = {
            card_day: entry.card_day,
            date: entry.date || null,
          };
          for (const f of PUNCH_TIME_FIELDS) {
            createData[f] = to24h(entry[f]);
          }
          const created = await punchEntriesApi.create(tc.id, createData as Partial<PunchEntryData>);
          // Immediately mark this row as persisted so it won't be
          // re-created if a later request fails and reload also fails
          setEditable((prev) => prev.map((e) =>
            (e._isPlaceholder && e.date === entry.date)
              ? { ...e, id: created.id, _isPlaceholder: false }
              : e
          ));
        } else {
          const original = tc.punch_entries.find((pe) => pe.id === entry.id);
          if (!original) continue;

          const changes: Record<string, string | null> = {};
          for (const f of PUNCH_TIME_FIELDS) {
            const converted = to24h(entry[f]);
            if (converted !== original[f]) {
              changes[f] = converted;
            }
          }
          if (entry.date !== (original.date || '')) {
            changes['date'] = entry.date || null;
          }

          if (Object.keys(changes).length > 0) {
            await punchEntriesApi.update(entry.id, changes as Partial<PunchEntryData>);
          }
        }
      }
      await reload();
    } catch (e) {
      setError(e instanceof Error ? e.message : 'Save failed');
      try { await reload(); } catch { /* best-effort refresh */ }
    } finally {
      setSaving(false);
    }
  };

  const handleApproveAll = async () => {
    if (busy || dirty) return;
    setSaving(true);
    try {
      const needsApproval = tc.punch_entries.filter(
        (pe) => pe.needs_attention && pe.review_state === 'unresolved'
      );
      for (const pe of needsApproval) {
        await punchEntriesApi.update(pe.id, { review_state: 'approved', reviewed_by_name: 'Admin' });
      }
      await reload();
    } catch (e) {
      setError(e instanceof Error ? e.message : 'Approve failed');
      try { await reload(); } catch { /* best-effort refresh */ }
    } finally {
      setSaving(false);
    }
  };

  const handleReprocess = async () => {
    if (busy || dirty) return;
    setReprocessing(true);
    setError('');
    try {
      const updated = await timecardsApi.reprocess(tc.id);
      setTc(updated);
      setEditable(buildEditableWithAllDates(updated.punch_entries, updated.period_start, updated.period_end));
      setDirty(false);
    } catch (e) {
      setError(e instanceof Error ? e.message : 'Reprocess failed');
    } finally {
      setReprocessing(false);
    }
  };

  const handleReview = async () => {
    if (busy || dirty) return;
    setReviewing(true);
    setError('');
    try {
      const updated = await timecardsApi.review(tc.id, 'Admin');
      setTc(updated);
    } catch (e) {
      setError(e instanceof Error ? e.message : 'Review failed');
    } finally {
      setReviewing(false);
    }
  };

  const hoursPrompt = usePaycheckHoursPrompt();

  const handleApplyToPayroll = async () => {
    if (hoursPrompt.inFlight.current || busy || dirty || !payPeriodId || !onApplied) return;
    hoursPrompt.inFlight.current = true;
    setApplying(true);
    setError('');
    setApplyNotice('');
    try {
      const empId = selectedEmployeeId || undefined;
      const wageRateId = needsWageRateChoice ? selectedWageRateId || undefined : undefined;
      const response = await timecardsApi.applyToPayroll(
        tc.id,
        payPeriodId,
        empId ? Number(empId) : undefined,
        wageRateId ? Number(wageRateId) : undefined,
        hoursPrompt.confirmHighHours,
      );
      if (response.kept_saved_hours) {
        setApplyNotice('Kept the saved hours.');
        return;
      }
      if (response.timecard) setTc(response.timecard);
      onApplied(response.timecard, response.payroll_item);
    } catch (e) {
      if (apiErrorCode(e) !== 'high_hours_canceled') setError(e instanceof Error ? e.message : 'Failed to apply to payroll');
    } finally {
      hoursPrompt.inFlight.current = false;
      setApplying(false);
    }
  };

  const handleSaveName = async (name: string) => {
    if (busy) return;
    setSavingName(true);
    try {
      const updated = await timecardsApi.update(tc.id, { employee_name: name });
      setTc(updated);
    } catch { /* ignore */ } finally { setSavingName(false); }
  };

  return (
    <div className="space-y-4">
      {/* Header with back, status, and confidence */}
      <div className="flex items-center gap-3 flex-wrap">
        <Button variant="outline" size="sm" onClick={onBack} disabled={busy}>Back</Button>
        <div className="flex-1" />
        {statusBadge(tc.ocr_status)}
        {tc.overall_confidence !== null && (
          <Badge className={confidenceColor(tc.overall_confidence)}>
            {(tc.overall_confidence * 100).toFixed(0)}% confidence
          </Badge>
        )}
      </div>

      {/* Employee assignment section */}
      <div className="flex min-w-0 flex-wrap items-center gap-3 p-3 bg-neutral-50 rounded-lg border">
        <span className="text-sm font-medium text-neutral-700 whitespace-nowrap">Employee:</span>
        {payPeriodId ? (
          <EmployeeSelector
            currentName={tc.employee_name || ''}
            employees={employees}
            selectedEmployeeId={selectedEmployeeId}
            onSelectEmployee={(employeeId) => {
              setSelectedEmployeeId(employeeId);
              setSelectedWageRateId('');
            }}
            disabled={busy}
            onSaveName={handleSaveName}
          />
        ) : (
          <span className="text-sm font-semibold">{tc.employee_name || 'Unknown Employee'}</span>
        )}
        <span className="text-xs text-neutral-600 ml-auto">Period: {tc.period_start || '?'} – {tc.period_end || '?'}</span>
      </div>

      {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}
      {applyNotice && <ActionFeedback retryKey={applyFeedbackAttempt} tone="info" message={applyNotice} />}

      <Button
        variant="outline"
        size="sm"
        className="min-h-11"
        onClick={() => setImageCollapsed(!imageCollapsed)}
        aria-expanded={!imageCollapsed}
      >
        {imageCollapsed ? 'Show image' : 'Hide image'}
      </Button>

      <div className="flex min-w-0 flex-col gap-4 lg:flex-row">
        {!imageCollapsed && (
          <div className="w-full shrink-0 lg:w-80">
            <ZoomableImage originalSrc={tc.image_url} enhancedSrc={tc.preprocessed_image_url} alt="Timecard" />
          </div>
        )}

        <div className="min-w-0 flex-1">
          <div role="region" aria-label="Punch times" tabIndex={0} className="overflow-x-auto">
          <table className="w-full text-left">
            <thead>
              <tr className="text-xs text-neutral-600 border-b">
                <th className="px-1 py-1 w-8">Day</th>
                <th className="px-1 py-1 w-24">Date</th>
                <th className="px-1 py-1 w-8">DOW</th>
                <th className="px-1 py-1">In</th>
                <th className="px-1 py-1">Out</th>
                <th className="px-1 py-1">In</th>
                <th className="px-1 py-1">Out</th>
                <th className="px-1 py-1">In3</th>
                <th className="px-1 py-1">Out3</th>
                <th className="px-1 py-1 text-right w-14">Hours</th>
                <th className="px-1 py-1 w-12">Conf</th>
                <th className="px-1 py-1">Notes</th>
              </tr>
            </thead>
            <tbody>
              {editable.map((entry, index) => {
                const rowKey = entry.id != null ? `entry-${entry.id}` : `placeholder-${entry.date}`;
                const original = entry.id != null ? tc.punch_entries.find((pe) => pe.id === entry.id) : null;
                const isBlank = !entry.clock_in && !entry.lunch_out && !entry.lunch_in && !entry.clock_out && !entry.in3 && !entry.out3;
                const dow = entry._dow || original?.day_of_week || '';
                const rowHours = calculateEditableHours(entry);

                const rowTone = index % 2 === 0 ? 'bg-white' : 'bg-neutral-100';
                const blankTone = index % 2 === 0 ? 'bg-neutral-50/50' : 'bg-neutral-100';
                const approvedTone = index % 2 === 0 ? 'bg-blue-50' : 'bg-blue-100/70';
                const attentionTone = index % 2 === 0 ? 'bg-orange-50' : 'bg-orange-100/70';
                const rowBg = original?.needs_attention
                  ? original.review_state === 'approved' ? approvedTone : attentionTone
                  : isBlank ? blankTone : rowTone;

                return (
                  <tr key={rowKey} className={`text-sm ${rowBg} ${isBlank ? 'text-neutral-600' : ''}`}>
                    <td className="px-1 py-1 font-mono text-xs text-neutral-600">{entry.card_day}</td>
                    <td className="px-1 py-1">
                      <input
                        disabled={busy}
                        type="date"
                        aria-label={`Work date for day ${entry.card_day}`}
                        className="text-xs border border-neutral-200 rounded px-1 py-0.5 w-[7rem] focus:border-indigo-400 outline-none"
                        value={entry.date}
                        onChange={(e) => updateField(rowKey, 'date', e.target.value)}
                      />
                    </td>
                    <td className="px-1 py-1 text-xs text-neutral-600">{dow}</td>
                    <td className="px-1 py-1"><TimeInput disabled={busy} label={`Clock in on ${entry.date || `day ${entry.card_day}`}`} value={entry.clock_in} onChange={(v) => updateField(rowKey, 'clock_in', v)} /></td>
                    <td className="px-1 py-1"><TimeInput disabled={busy} label={`Clock out before lunch on ${entry.date || `day ${entry.card_day}`}`} value={entry.lunch_out} onChange={(v) => updateField(rowKey, 'lunch_out', v)} /></td>
                    <td className="px-1 py-1"><TimeInput disabled={busy} label={`Clock in after lunch on ${entry.date || `day ${entry.card_day}`}`} value={entry.lunch_in} onChange={(v) => updateField(rowKey, 'lunch_in', v)} /></td>
                    <td className="px-1 py-1"><TimeInput disabled={busy} label={`Clock out after lunch on ${entry.date || `day ${entry.card_day}`}`} value={entry.clock_out} onChange={(v) => updateField(rowKey, 'clock_out', v)} /></td>
                    <td className="px-1 py-1"><TimeInput disabled={busy} label={`Third clock in on ${entry.date || `day ${entry.card_day}`}`} value={entry.in3} onChange={(v) => updateField(rowKey, 'in3', v)} /></td>
                    <td className="px-1 py-1"><TimeInput disabled={busy} label={`Third clock out on ${entry.date || `day ${entry.card_day}`}`} value={entry.out3} onChange={(v) => updateField(rowKey, 'out3', v)} /></td>
                    <td className="px-1 py-1 text-xs text-right font-mono">
                      {rowHours != null ? rowHours.toFixed(2) : isBlank ? '—' : '-'}
                    </td>
                    <td className="px-1 py-1">
                      {original ? (
                        <Badge className={`text-xs ${confidenceColor(original.confidence)}`}>
                          {original.confidence !== null ? `${(original.confidence * 100).toFixed(0)}%` : '-'}
                        </Badge>
                      ) : (
                        <span className="text-xs text-neutral-600">—</span>
                      )}
                    </td>
                    <td className="px-1 py-1 text-xs text-neutral-600 max-w-28 truncate" title={original?.notes || ''}>
                      {original?.needs_attention && original.review_state === 'unresolved' && (
                        <span className="text-orange-600 font-medium">⚠ </span>
                      )}
                      {original?.notes || ''}
                    </td>
                  </tr>
                );
              })}
            </tbody>
            <tfoot>
              <tr className="border-t font-semibold text-sm">
                <td colSpan={9} className="px-1 py-2 text-right">Total:</td>
                <td className="px-1 py-2 text-right font-mono">
                  {editableTotalHours.toFixed(2)}
                </td>
                <td colSpan={2} />
              </tr>
            </tfoot>
          </table>
          </div>

          {/* Save bar stays outside the horizontally scrolling punch table. */}
          {dirty && (
            <div className="mt-3 flex flex-col gap-3 rounded border border-yellow-200 bg-yellow-50 p-3 sm:flex-row sm:items-center">
              <span className="text-sm text-yellow-800 flex-1">You have unsaved changes</span>
              <Button size="sm" className="min-h-11 w-full sm:w-auto" onClick={handleSaveAll} disabled={busy}>
                {saving ? <><Spinner size="sm" /> Saving...</> : 'Save All Changes'}
              </Button>
            </div>
          )}
        </div>
      </div>

      {/* Action bar */}
      <div className="flex flex-wrap items-center gap-2 border-t pt-3">
        {(tc.ocr_status === 'complete' || tc.ocr_status === 'failed') && (
          <Button variant="outline" onClick={handleReprocess} disabled={busy || dirty}>
            {reprocessing ? <><Spinner size="sm" /> Re-running OCR...</> : 'Re-run OCR'}
          </Button>
        )}

        {tc.ocr_status === 'complete' && tc.review_summary.attention_count > 0 && (
          <>
            <p className="text-sm text-orange-600">
              {tc.review_summary.attention_count} punch entries need attention
            </p>
            <Button size="sm" variant="outline" onClick={handleApproveAll} disabled={busy || dirty}>
              Approve All Flagged
            </Button>
          </>
        )}

        {tc.ocr_status === 'complete' && tc.review_summary.attention_count === 0 && (
          <Button onClick={handleReview} disabled={busy || dirty}>
            {reviewing ? <><Spinner size="sm" /> Marking...</> : 'Mark Reviewed'}
          </Button>
        )}

        {tc.ocr_status === 'reviewed' && payPeriodId && (
          <div className="flex w-full flex-wrap items-center gap-2 border-t pt-3 mt-1">
            {needsWageRateChoice && (
              <>
                <span className="text-xs font-medium text-neutral-600">Apply hours to:</span>
                <Select
                  className="max-w-[240px] py-1.5"
                  value={selectedWageRateId}
                  onChange={(e) => setSelectedWageRateId(e.target.value ? Number(e.target.value) : '')}
                  disabled={busy}
                >
                  {wageRateChoices.map((rate) => (
                    <option key={rate.id} value={rate.id ?? ''}>
                      {rate.label} ({formatCurrency(toNumber(rate.rate))}/hr)
                    </option>
                  ))}
                </Select>
              </>
            )}
            <Button className="bg-green-600 hover:bg-green-700" onClick={handleApplyToPayroll} disabled={busy || dirty || (needsWageRateChoice && !selectedWageRateId)}>
              {applying ? <><Spinner size="sm" /> Applying...</> : tc.applied_to_payroll_at ? 'Update Payroll Hours' : 'Apply Hours to Payroll'}
            </Button>
            {tc.applied_to_payroll_at && (
              <Badge className="bg-green-100 text-green-800">
                Applied{tc.applied_employee_name ? ` to ${tc.applied_employee_name}` : ''}
              </Badge>
            )}
            <span className="text-xs text-neutral-600">
              {selectedEmployeeId
                ? `Assigning to: ${employees.find(e => e.id === selectedEmployeeId)?.first_name} ${employees.find(e => e.id === selectedEmployeeId)?.last_name}`
                : `Will auto-match by name: "${tc.employee_name}"`}
            </span>
          </div>
        )}
        {tc.ocr_status === 'reviewed' && !payPeriodId && (
          <div className="flex w-full flex-wrap items-center gap-2 border-t pt-3 mt-1">
            <Badge className="bg-green-100 text-green-800">Reviewed</Badge>
            <span className="text-sm text-neutral-600">
              Total hours: <strong className="font-mono">{editableTotalHours.toFixed(2)}</strong>
              — Open this timecard from a pay period to apply hours to payroll.
            </span>
          </div>
        )}
      </div>
      {hoursPrompt.dialog}
    </div>
  );
}

// ──── Pagination Controls ──────────────────────────────
function Pagination({ page, totalPages, totalCount, onPageChange }: {
  page: number; totalPages: number; totalCount: number; onPageChange: (p: number) => void;
}) {
  if (totalPages <= 1) return null;
  return (
    <div className="flex items-center justify-between pt-3 border-t">
      <span className="text-xs text-neutral-600">{totalCount} total timecard{totalCount !== 1 ? 's' : ''}</span>
      <div className="flex items-center gap-1">
        <Button size="sm" variant="outline" disabled={page <= 1} onClick={() => onPageChange(page - 1)}>Previous</Button>
        <span className="text-xs text-neutral-600 px-2">Page {page} of {totalPages}</span>
        <Button size="sm" variant="outline" disabled={page >= totalPages} onClick={() => onPageChange(page + 1)}>Next</Button>
      </div>
    </div>
  );
}

// ──── Main Panel ───────────────────────────────────────
export function TimecardOcrPanel({ payPeriodId, onPayrollUpdated }: {
  payPeriodId?: number;
  onPayrollUpdated?: (payrollItem?: PayrollItem) => void;
}) {
  const isStandalone = !payPeriodId;
  const [timecards, setTimecards] = useState<TimecardData[]>([]);
  const [employees, setEmployees] = useState<Employee[]>([]);
  const [loading, setLoading] = useState(true);
  const [selectedId, setSelectedId] = useState<number | null>(null);
  const [deletingId, setDeletingId] = useState<number | null>(null);

  // Standalone pagination state
  const [page, setPage] = useState(1);
  const [totalPages, setTotalPages] = useState(1);
  const [totalCount, setTotalCount] = useState(0);
  const [searchQuery, setSearchQuery] = useState('');
  const [activeSearch, setActiveSearch] = useState('');
  const [statusFilter, setStatusFilter] = useState('');
  const perPage = 12;
  const embeddedPerPage = 100;
  const embeddedMaxPages = 3;
  const listScrollYRef = useRef(0);

  const loadEmbeddedTimecards = useCallback(async () => {
    const first = await timecardsApi.listPaginated({
      page: 1,
      perPage: embeddedPerPage,
      payPeriodId,
      search: activeSearch || undefined,
      status: statusFilter || undefined,
    });
    const all = [...first.timecards];

    const pagesToLoad = Math.min(first.meta.total_pages, embeddedMaxPages);
    const remainingPages = Array.from(
      { length: Math.max(pagesToLoad - 1, 0) },
      (_, index) => index + 2
    );
    const remainingResponses = await Promise.all(remainingPages.map((nextPage) => timecardsApi.listPaginated({
      page: nextPage,
      perPage: embeddedPerPage,
      payPeriodId,
      search: activeSearch || undefined,
      status: statusFilter || undefined,
    })));
    remainingResponses.forEach((next) => all.push(...next.timecards));

    return { timecards: all, totalCount: first.meta.total_count };
  }, [activeSearch, payPeriodId, statusFilter]);

  const loadTimecards = useCallback(async () => {
    setLoading(true);
    try {
      if (isStandalone) {
        const resp = await timecardsApi.listPaginated({
          page, perPage, search: activeSearch || undefined, status: statusFilter || undefined,
        });
        setTimecards(resp.timecards);
        setTotalPages(resp.meta.total_pages);
        setTotalCount(resp.meta.total_count);
      } else {
        const resp = await loadEmbeddedTimecards();
        setTimecards(resp.timecards);
        setTotalCount(resp.totalCount);
      }
    } catch { /* ignore */ }
    finally { setLoading(false); }
  }, [isStandalone, page, perPage, activeSearch, statusFilter, loadEmbeddedTimecards]);

  const loadEmployees = useCallback(async () => {
    try {
      const resp = await employeesApi.list({ status: 'active', per_page: 500 });
      setEmployees(resp.data || []);
    } catch { /* ignore */ }
  }, []);

  useEffect(() => { loadTimecards(); loadEmployees(); }, [loadTimecards, loadEmployees]);

  // Track processing IDs independently from filtered view so polling doesn't
  // stop when a status filter hides pending/processing cards.
  const [processingIds, setProcessingIds] = useState<Set<number>>(new Set());
  const pollRef = useRef<ReturnType<typeof setInterval> | null>(null);

  // When timecards load, update the set of known processing IDs
  useEffect(() => {
    const activeIds = timecards
      .filter(tc => tc.ocr_status === 'pending' || tc.ocr_status === 'processing')
      .map(tc => tc.id);
    if (activeIds.length > 0) {
      setProcessingIds(prev => {
        const next = new Set(prev);
        activeIds.forEach(id => next.add(id));
        return next;
      });
    }
  }, [timecards]);

  const hasProcessing = processingIds.size > 0;

  useEffect(() => {
    if (!hasProcessing) return;

    pollRef.current = setInterval(async () => {
      try {
        if (isStandalone) {
          const resp = await timecardsApi.listPaginated({
            page, perPage, search: activeSearch || undefined, status: statusFilter || undefined,
          });
          setTimecards(resp.timecards);
          setTotalPages(resp.meta.total_pages);
          setTotalCount(resp.meta.total_count);

          // Clear IDs that are no longer processing (check unfiltered)
          const stillProcessing = resp.timecards
            .filter(tc => tc.ocr_status === 'pending' || tc.ocr_status === 'processing')
            .map(tc => tc.id);
          // If we have a filter active, also check the known IDs individually
          if (statusFilter && processingIds.size > 0) {
            const checkResp = await timecardsApi.listPaginated({ page: 1, perPage: 100, status: 'processing' });
            const pendingResp = await timecardsApi.listPaginated({ page: 1, perPage: 100, status: 'pending' });
            const allActive = new Set([
              ...checkResp.timecards.map(tc => tc.id),
              ...pendingResp.timecards.map(tc => tc.id),
            ]);
            setProcessingIds(allActive);
          } else {
            setProcessingIds(new Set(stillProcessing));
          }
        } else {
          const resp = await loadEmbeddedTimecards();
          const data = resp.timecards;
          setTimecards(data);
          setTotalCount(resp.totalCount);
          const stillProcessing = data
            .filter(tc => tc.ocr_status === 'pending' || tc.ocr_status === 'processing')
            .map(tc => tc.id);
          setProcessingIds(new Set(stillProcessing));
        }
      } catch { /* ignore */ }
    }, 5000);

    return () => { if (pollRef.current) clearInterval(pollRef.current); };
  }, [hasProcessing, isStandalone, page, perPage, activeSearch, statusFilter, processingIds.size, loadEmbeddedTimecards]);

  const handleSearch = () => {
    setPage(1);
    setActiveSearch(searchQuery);
  };

  const handleDelete = async (id: number) => {
    if (!window.confirm('Delete this timecard?')) return;
    setDeletingId(id);
    try {
      await timecardsApi.delete(id);
      setTimecards((prev) => prev.filter((tc) => tc.id !== id));
      if (selectedId === id) setSelectedId(null);
      if (isStandalone) setTotalCount((c) => c - 1);
    } catch { /* ignore */ } finally {
      setDeletingId(null);
    }
  };

  const handleReprocess = async (id: number) => {
    try {
      const updated = await timecardsApi.reprocess(id);
      setTimecards((prev) => prev.map((tc) => (tc.id === id ? updated : tc)));
    } catch { /* ignore */ }
  };

  const updateTimecard = useCallback((updated: TimecardData) => {
    setTimecards((prev) => prev.map((tc) => (tc.id === updated.id ? updated : tc)));
  }, []);

  const selectedTc = timecards.find((tc) => tc.id === selectedId);

  const openDetails = (timecardId: number) => {
    listScrollYRef.current = appScroller().scrollTop;
    setSelectedId(timecardId);
  };

  const closeDetails = () => {
    setSelectedId(null);
    window.requestAnimationFrame(() => {
      appScroller().scrollTo({ top: listScrollYRef.current, behavior: 'auto' });
    });
  };

  if (selectedTc) {
    return (
      <Card className="p-4">
        <TimecardDetail
          timecard={selectedTc}
          onBack={closeDetails}
          payPeriodId={payPeriodId}
          employees={employees}
          onApplied={(updated, payrollItem) => {
            if (updated) updateTimecard(updated);
            closeDetails();
            onPayrollUpdated?.(payrollItem);
          }}
        />
      </Card>
    );
  }

  return (
    <Card>
      <div className="p-4 border-b bg-indigo-50">
        <h3 className="font-semibold text-indigo-900">Timecard OCR</h3>
        <p className="text-sm text-indigo-700 mt-1">
          Upload timecard images or PDFs. We'll read the punch times for you to review.
        </p>
      </div>

      <div className="p-4 space-y-4">
        <UploadSection payPeriodId={payPeriodId} onUploaded={() => { if (isStandalone) setPage(1); loadTimecards(); }} />

        {/* Search & filter */}
        {(
          <div className="flex flex-wrap items-center gap-2">
            <input
              aria-label="Search timecards"
              className={controlClassName('w-auto flex-1 min-w-[200px] max-w-sm')}
              placeholder="Search employee, card date, or pay period..."
              value={searchQuery}
              onChange={(e) => setSearchQuery(e.target.value)}
              onKeyDown={(e) => e.key === 'Enter' && handleSearch()}
            />
            <Button variant="outline" onClick={handleSearch}>Search</Button>
            <Select
              aria-label="Timecard status"
              className="w-36"
              value={statusFilter}
              onChange={(e) => { setStatusFilter(e.target.value); setPage(1); }}
            >
              <option value="">All statuses</option>
              <option value="pending">Pending</option>
              <option value="processing">Processing</option>
              <option value="complete">Complete</option>
              <option value="reviewed">Reviewed</option>
              <option value="failed">Failed</option>
            </Select>
            {(activeSearch || statusFilter) && (
              <Button variant="outline" className="text-neutral-500" onClick={() => { setSearchQuery(''); setActiveSearch(''); setStatusFilter(''); setPage(1); }}>
                Clear filters
              </Button>
            )}
          </div>
        )}

        {hasProcessing && (
          <div className="flex items-center gap-3 p-3 rounded-lg bg-indigo-50 border border-indigo-200">
            <Spinner size="sm" />
            <div>
              <p className="text-sm font-medium text-indigo-900">
                OCR processing {processingIds.size} timecard(s) in the background...
              </p>
              <p className="text-xs text-indigo-600 mt-0.5">
                You can continue using the app. Cards will appear when ready (60-90s each).
              </p>
            </div>
          </div>
        )}

        {loading ? (
          <div className="flex items-center gap-2 text-sm text-neutral-500">
            <Spinner size="sm" /> Loading timecards...
          </div>
        ) : timecards.length === 0 ? (
          <p className="text-sm text-neutral-600 italic">
            {(activeSearch || statusFilter)
              ? 'No timecards match your filters.'
              : 'No timecards uploaded yet.'}
          </p>
        ) : (
          <div className="space-y-2">
            <h4 className="text-sm font-medium text-neutral-700">
              {isStandalone ? `${totalCount} Timecard${totalCount !== 1 ? 's' : ''}` : `${timecards.length} Timecard${timecards.length !== 1 ? 's' : ''}`}
            </h4>
            {timecards.map((tc) => (
              <TimecardListItem
                key={tc.id}
                tc={tc}
                onSelect={() => openDetails(tc.id)}
                onReprocess={() => handleReprocess(tc.id)}
                onDelete={() => handleDelete(tc.id)}
                isDeleting={deletingId === tc.id}
                employees={employees}
                payPeriodId={payPeriodId}
                onTimecardUpdated={updateTimecard}
                onPayrollUpdated={onPayrollUpdated}
              />
            ))}
            {isStandalone && (
              <Pagination page={page} totalPages={totalPages} totalCount={totalCount} onPageChange={setPage} />
            )}
          </div>
        )}
      </div>
    </Card>
  );
}
