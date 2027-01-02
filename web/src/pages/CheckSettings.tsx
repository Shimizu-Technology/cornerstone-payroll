import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
/**
 * CPR-66: Check Settings Page
 * Operator-level configuration for check printing: offsets, stock type, next check number.
 */
import { useState, useEffect, useCallback, useMemo, useRef } from 'react';
import { Link, useSearchParams } from 'react-router';
import { ArrowLeft, Eye, LockKeyhole } from 'lucide-react';
import { PdfPreview, type PdfArtifact } from '@/components/documents/PdfPreview';
import { Header } from '@/components/layout/Header';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { NumericInput } from '@/components/ui/numeric-input';
import { Textarea } from '@/components/ui/textarea';
import { ActionMenu } from '@/components/ui/action-menu';
import { Card, CardContent } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Select } from '@/components/ui/select';
import { CheckLayoutEditor } from '@/components/checks/CheckLayoutEditor';
import { checksApi, printerProfilesApi } from '@/services/api';
import type { PrinterProfile, PrinterProfileSelection } from '@/services/api';
import type { CheckLayoutResponse, CheckSettings as CheckSettingsType, CheckStockType } from '@/types';
import { selectedPrinterProfileLockVersion } from './checkSettingsPrinterProfile';
import { nextCheckNumberInputError } from './nextCheckNumberInput';
import { nextCheckNumberChangedFromError } from '@/components/checks/nextCheckNumberAdvance';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { useCompany } from '@/contexts/CompanyContext';
import { canWriteCompany } from '@/lib/company-write-access';
import { safeCheckPrintingReturnPath } from '@/lib/routes';
import { formatGuamDate } from '@/lib/utils';
import type { NextCheckNumberSource } from '@/types';

type TestCheckType = 'payroll' | 'fit' | 'grt' | 'vendor';

function checkSettingsSnapshot(values: {
  stockType: CheckStockType;
  offsetX: string;
  offsetY: string;
  bankName: string;
  bankAddress: string;
  layoutOverridesJson: string;
  memoTemplate: string;
  autoCreateFitCheck: boolean;
}) {
  return JSON.stringify(values);
}

const MEMO_DETAILS = [
  { label: 'Employee name', code: '{employee_name}' },
  { label: 'First name', code: '{employee_first_name}' },
  { label: 'Last name', code: '{employee_last_name}' },
  { label: 'Pay period start', code: '{period_start}' },
  { label: 'Pay period end', code: '{period_end}' },
  { label: 'Payday', code: '{pay_date}' },
  { label: 'Check number', code: '{check_number}' },
  { label: 'Company name', code: '{company_name}' },
];

function stockTypeLabel(type: CheckStockType): string {
  if (type === 'first_hawaiian_4up') return 'First Hawaiian 4-Up';
  return type === 'top_check' ? 'Top-of-page check' : 'Bottom-of-page check';
}

/** The saved alignment, as where the print moves and by how much. */
function alignmentInWords(x: number | string, y: number | string): string {
  const across = Number(x);
  const upDown = Number(y);
  const moves = [
    across ? `${Math.abs(across).toFixed(3)} in. ${across > 0 ? 'right' : 'left'}` : '',
    upDown ? `${Math.abs(upDown).toFixed(3)} in. ${upDown > 0 ? 'up' : 'down'}` : '',
  ].filter(Boolean);
  return moves.length ? `Print moved ${moves.join(' and ')}.` : 'Standard alignment.';
}

function parseOffsetInput(value: string): number {
  const trimmed = value.trim();
  if (trimmed === '') return 0;
  const parsed = Number(trimmed);
  if (!Number.isFinite(parsed)) throw new Error('X and Y offsets must be numbers.');
  return parsed;
}

// Decimal half-away-from-zero to 3 places, matching Postgres numeric(5, 3) / Ruby BigDecimal.
function normalizeOffsetScale3(value: number | string): string | null {
  let num: number;
  try {
    num = typeof value === 'number' ? value : parseOffsetInput(value);
  } catch {
    return null;
  }
  if (!Number.isFinite(num)) return null;
  if (num === 0) return '0.000';

  const raw = String(num);
  const negative = raw.startsWith('-');
  const unsigned = negative ? raw.slice(1) : raw;
  let digits: string;
  let exponent = 0;
  if (unsigned.includes('e') || unsigned.includes('E')) {
    const [mantissa, expPart] = unsigned.split(/[eE]/);
    const [intPart, fracPart = ''] = mantissa.split('.');
    digits = `${intPart}${fracPart}`;
    exponent = Number(expPart) - fracPart.length;
  } else {
    const [intPart, fracPart = ''] = unsigned.split('.');
    digits = `${intPart}${fracPart}`;
    exponent = -fracPart.length;
  }

  const shift = exponent + 3;
  let scaledInt: bigint;
  if (shift >= 0) {
    scaledInt = BigInt(digits) * (10n ** BigInt(shift));
  } else {
    const cut = -shift;
    const padded = digits.padStart(cut + 1, '0');
    const head = padded.slice(0, padded.length - cut);
    const tail = padded.slice(padded.length - cut);
    scaledInt = BigInt(head);
    if (tail[0] >= '5') scaledInt += 1n;
  }

  if (scaledInt === 0n) return '0.000';
  const whole = scaledInt / 1000n;
  const frac = String(scaledInt % 1000n).padStart(3, '0');
  return `${negative ? '-' : ''}${whole}.${frac}`;
}

function comparableOffset(value: string): string | null {
  return normalizeOffsetScale3(value);
}

function stableLayoutJson(value: unknown): string {
  if (!value || typeof value !== 'object') return '{}';
  const normalize = (input: unknown): unknown => {
    if (Array.isArray(input)) return input.map(normalize);
    if (!input || typeof input !== 'object') return input;

    return Object.keys(input as Record<string, unknown>)
      .sort()
      .reduce<Record<string, unknown>>((acc, key) => {
        acc[key] = normalize((input as Record<string, unknown>)[key]);
        return acc;
      }, {});
  };
  return JSON.stringify(normalize(value));
}

const POINTS_PER_INCH = 72;
const FHB_CALIBRATION_KEY = 'calibration';
const FHB_SLOT_PITCH_ADJUSTMENT_KEY = 'slot_pitch_adjustment';

function isRecord(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === 'object' && !Array.isArray(value);
}

function getFhbSlotPitchAdjustmentPoints(config: Record<string, unknown> | null): number {
  if (!config) return 0;
  const calibration = config[FHB_CALIBRATION_KEY];
  if (!isRecord(calibration)) return 0;
  const value = Number(calibration[FHB_SLOT_PITCH_ADJUSTMENT_KEY]);
  return Number.isFinite(value) ? value : 0;
}

function withFhbSlotPitchAdjustment(config: Record<string, unknown>, adjustmentPoints: number): Record<string, unknown> {
  const nextConfig: Record<string, unknown> = { ...config };
  const existingCalibration = isRecord(config[FHB_CALIBRATION_KEY]) ? config[FHB_CALIBRATION_KEY] : {};
  const nextCalibration = { ...existingCalibration };

  if (Math.abs(adjustmentPoints) < 0.001) {
    delete nextCalibration[FHB_SLOT_PITCH_ADJUSTMENT_KEY];
  } else {
    nextCalibration[FHB_SLOT_PITCH_ADJUSTMENT_KEY] = Number(adjustmentPoints.toFixed(1));
  }

  if (Object.keys(nextCalibration).length === 0) {
    delete nextConfig[FHB_CALIBRATION_KEY];
  } else {
    nextConfig[FHB_CALIBRATION_KEY] = nextCalibration;
  }

  return nextConfig;
}

export function CheckSettingsPage() {
  const { activeCompany, activeCompanyId } = useCompany();
  const [scopeCompanyId] = useState(activeCompanyId);
  const clientName = activeCompany?.name ?? 'This client';
  const [searchParams] = useSearchParams();
  const suggestion = searchParams.get('company_id') === String(scopeCompanyId) ? searchParams.get('suggested_next') ?? '' : '';
  // Set when Print checks opened this page; only a path inside this app (never setup itself).
  const returnTo = safeCheckPrintingReturnPath(searchParams.get('return_to'));
  const suggestedNumber = /^\d+$/.test(suggestion) && Number(suggestion) > 0 && Number(suggestion) <= 2_147_483_647 ? suggestion : '';
  // The suggestion last applied; the initial settings load keeps it, and a new
  // suggestion on the same page applies again.
  const appliedSuggestion = useRef('');
  const hasClientCheckAccess = useSelectedCompanyCapability('manage_client_check_settings', scopeCompanyId);
  const canManageClientCheckSettings = hasClientCheckAccess && canWriteCompany(activeCompany, 'manage_client_check_settings');
  const skipNextLayoutEffectRef = useRef(false);
  const newProfileNameInputRef = useRef<HTMLInputElement>(null);
  const [settings, setSettings] = useState<CheckSettingsType | null>(null);
  const [loading, setLoading] = useState(true);
  const [saving, setSaving] = useState(false);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [success, setSuccess] = useState<string | null>(null);

  // Editable form state
  const [stockType, setStockType] = useState<CheckStockType>('top_check');
  const [offsetX, setOffsetX] = useState('0.000');
  const [offsetY, setOffsetY] = useState('0.000');
  const [bankName, setBankName] = useState('');
  const [bankAddress, setBankAddress] = useState('');
  const [layoutOverridesJson, setLayoutOverridesJson] = useState('{}');
  const [memoTemplate, setMemoTemplate] = useState('');
  const [autoCreateFitCheck, setAutoCreateFitCheck] = useState(false);
  const [nextCheckNumber, setNextCheckNumber] = useState('');
  const [nextCheckNumberSaving, setNextCheckNumberSaving] = useState(false);
  // The change waiting on the in-app confirmation: the number typed and the one it replaces, as they were when asked.
  const [nextCheckNumberConfirm, setNextCheckNumberConfirm] = useState<{ num: number; current: number | undefined; question: string } | null>(null);
  const updateNextCheckNumberRef = useRef<HTMLButtonElement>(null);
  const nextCheckNumberSavingRef = useRef(false);
  // Shown in the Check numbers card, next to the number it is about.
  // invalid: the message is about what is typed in the field.
  const [nextCheckNumberFeedback, setNextCheckNumberFeedback] = useState<{ tone: 'success' | 'error'; message: string; invalid?: boolean } | null>(null);
  const [preparingAlignment, setPreparingAlignment] = useState(false);
  const [checkLayout, setCheckLayout] = useState<CheckLayoutResponse | null>(null);
  const [savedSettingsSnapshot, setSavedSettingsSnapshot] = useState<string | null>(null);
  const [testCheckType, setTestCheckType] = useState<TestCheckType>('payroll');
  const [generatingTestCheck, setGeneratingTestCheck] = useState(false);
  const [checkPreview, setCheckPreview] = useState<PdfArtifact | null>(null);
  const [activePrinterProfileId, setActivePrinterProfileId] = useState<number | null>(null);
  const [activePrinterProfileName, setActivePrinterProfileName] = useState<string | null>(null);

  // Printer profiles
  const [profiles, setProfiles] = useState<PrinterProfile[]>([]);
  const [profileSelections, setProfileSelections] = useState<PrinterProfileSelection[]>([]);
  const [showAddProfile, setShowAddProfile] = useState(false);
  const [newProfileName, setNewProfileName] = useState('');
  const [newProfileDescription, setNewProfileDescription] = useState('');
  const [newProfileNotes, setNewProfileNotes] = useState('');
  const [editingProfileId, setEditingProfileId] = useState<number | null>(null);
  const [editProfileName, setEditProfileName] = useState('');
  const [editProfileDescription, setEditProfileDescription] = useState('');
  const [editProfileNotes, setEditProfileNotes] = useState('');
  const [profileSaving, setProfileSaving] = useState(false);

  const currentSettingsSnapshot = useMemo(() => checkSettingsSnapshot({
    stockType,
    offsetX,
    offsetY,
    bankName,
    bankAddress,
    layoutOverridesJson,
    memoTemplate,
    autoCreateFitCheck,
  }), [stockType, offsetX, offsetY, bankName, bankAddress, layoutOverridesJson, memoTemplate, autoCreateFitCheck]);

  const hasUnsavedCheckSettings = savedSettingsSnapshot !== null && currentSettingsSnapshot !== savedSettingsSnapshot;

  const applySettingsToForm = useCallback((s: CheckSettingsType, preserveNextNumber = false) => {
    const normalizedOffsetX = typeof s.check_offset_x === 'number'
      ? s.check_offset_x
      : Number(s.check_offset_x || 0);
    const normalizedOffsetY = typeof s.check_offset_y === 'number'
      ? s.check_offset_y
      : Number(s.check_offset_y || 0);
    const nextOffsetX = normalizedOffsetX.toFixed(3);
    const nextOffsetY = normalizedOffsetY.toFixed(3);
    const nextBankName = s.bank_name ?? '';
    const nextBankAddress = s.bank_address ?? '';
    const nextLayoutOverridesJson = JSON.stringify(s.check_layout_config ?? {}, null, 2);
    const nextMemoTemplate = s.check_memo_template ?? '';
    const nextAutoCreateFitCheck = s.auto_create_fit_check ?? false;

    setSettings(s);
    setStockType(s.check_stock_type);
    setOffsetX(nextOffsetX);
    setOffsetY(nextOffsetY);
    setBankName(nextBankName);
    setBankAddress(nextBankAddress);
    setLayoutOverridesJson(nextLayoutOverridesJson);
    setMemoTemplate(nextMemoTemplate);
    setAutoCreateFitCheck(nextAutoCreateFitCheck);
    if (!preserveNextNumber) setNextCheckNumber(appliedSuggestion.current || String(s.next_check_number));
    setActivePrinterProfileId(s.active_printer_profile_id ?? null);
    setActivePrinterProfileName(s.active_printer_profile_name ?? null);
    setSavedSettingsSnapshot(checkSettingsSnapshot({
      stockType: s.check_stock_type,
      offsetX: nextOffsetX,
      offsetY: nextOffsetY,
      bankName: nextBankName,
      bankAddress: nextBankAddress,
      layoutOverridesJson: nextLayoutOverridesJson,
      memoTemplate: nextMemoTemplate,
      autoCreateFitCheck: nextAutoCreateFitCheck,
    }));
  }, []);

  // Apply a suggestion to the number input only: never refetch settings, so
  // unsaved offset, bank, memo and layout edits survive a suggestion change.
  useEffect(() => {
    if (!suggestedNumber || appliedSuggestion.current === suggestedNumber) return;
    appliedSuggestion.current = suggestedNumber;
    setNextCheckNumber(suggestedNumber);
  }, [suggestedNumber]);

  useEffect(() => {
    if (!hasUnsavedCheckSettings) return;

    const handleBeforeUnload = (event: BeforeUnloadEvent) => {
      event.preventDefault();
      event.returnValue = '';
    };

    window.addEventListener('beforeunload', handleBeforeUnload);
    return () => window.removeEventListener('beforeunload', handleBeforeUnload);
  }, [hasUnsavedCheckSettings]);

  const suggestionFocused = useRef(false);
  useEffect(() => {
    if (loading || !suggestedNumber || !canManageClientCheckSettings || suggestionFocused.current) return;
    const input = document.getElementById('next-check-number');
    if (!input) return;
    input.scrollIntoView?.({ block: 'center' });
    input.focus({ preventScroll: true });
    suggestionFocused.current = true;
  }, [loading, suggestedNumber, canManageClientCheckSettings]);

  useEffect(() => {
    if (!activePrinterProfileId) {
      setActivePrinterProfileName(null);
      return;
    }

    const activeProfile = profiles.find((profile) => profile.id === activePrinterProfileId);
    if (activeProfile) setActivePrinterProfileName(activeProfile.name);
  }, [activePrinterProfileId, profiles]);

  useEffect(() => {
    if (!hasUnsavedCheckSettings) return;

    const handleDocumentClick = (event: MouseEvent) => {
      if (event.defaultPrevented || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
      const target = event.target instanceof Element ? event.target : null;
      const anchor = target?.closest('a[href]') as HTMLAnchorElement | null;
      if (!anchor || (anchor.target && anchor.target !== '_self')) return;
      if (anchor.hasAttribute('download')) return;

      const nextUrl = new URL(anchor.href, window.location.href);
      if (nextUrl.protocol !== 'http:' && nextUrl.protocol !== 'https:') return;
      if (nextUrl.origin !== window.location.origin) return;
      if (
        nextUrl.pathname === window.location.pathname &&
        nextUrl.search === window.location.search &&
        nextUrl.hash === window.location.hash
      ) return;

      if (!window.confirm('You have unsaved check setting changes. Leave this page and discard them?')) {
        event.preventDefault();
        event.stopPropagation();
      }
    };

    document.addEventListener('click', handleDocumentClick, true);
    return () => document.removeEventListener('click', handleDocumentClick, true);
  }, [hasUnsavedCheckSettings]);

  const confirmDiscardUnsavedChanges = useCallback((message: string) => {
    return !hasUnsavedCheckSettings || window.confirm(message);
  }, [hasUnsavedCheckSettings]);

  // Returns the printers it loaded, or null when the list couldn't be read.
  const loadProfiles = useCallback(async (): Promise<PrinterProfile[] | null> => {
    try {
      const data = await printerProfilesApi.list();
      setProfiles(data.printer_profiles);
      setProfileSelections(data.selections);
      setActivePrinterProfileId(data.active_printer_profile_id ?? null);
      return data.printer_profiles;
    } catch {
      // Non-critical — profiles section just stays empty
      return null;
    }
  }, []);

  const loadCheckLayout = useCallback(async (selectedStockType = stockType) => {
    try {
      const data = await checksApi.getLayout(selectedStockType);
      setCheckLayout(data.check_layout);
    } catch {
      setCheckLayout(null);
    }
  }, [stockType]);

  useEffect(() => {
    (async () => {
      try {
        const data = await checksApi.getSettings();
        applySettingsToForm(data.check_settings);
      } catch (err) {
        setError(err instanceof Error ? err.message : 'Failed to load settings');
      } finally {
        setLoading(false);
      }
      loadProfiles();
    })();
  }, [applySettingsToForm, loadProfiles, setError]);

  useEffect(() => {
    if (!loading) {
      if (skipNextLayoutEffectRef.current) {
        skipNextLayoutEffectRef.current = false;
        return;
      }
      loadCheckLayout(stockType);
    }
  }, [stockType, loading, loadCheckLayout]);

  const activeProfile = useMemo(
    () => profiles.find((profile) => profile.id === activePrinterProfileId) || null,
    [activePrinterProfileId, profiles]
  );

  const parsedLayoutOverrides = useMemo(() => {
    try {
      const parsed = JSON.parse(layoutOverridesJson || '{}');
      return parsed && typeof parsed === 'object' && !Array.isArray(parsed)
        ? parsed as Record<string, unknown>
        : null;
    } catch {
      return null;
    }
  }, [layoutOverridesJson]);

  const fhbSlotPitchAdjustmentInches = useMemo(() => (
    getFhbSlotPitchAdjustmentPoints(parsedLayoutOverrides) / POINTS_PER_INCH
  ), [parsedLayoutOverrides]);

  const handleFhbSlotPitchAdjustmentChange = useCallback((value: number | null) => {
    if (!parsedLayoutOverrides) return;
    const inches = value ?? 0;
    const clampedInches = Math.max(-0.5, Math.min(0.5, inches));
    const nextConfig = withFhbSlotPitchAdjustment(parsedLayoutOverrides, clampedInches * POINTS_PER_INCH);
    setLayoutOverridesJson(JSON.stringify(nextConfig, null, 2));
    setError(null);
    setSuccess(null);
  }, [parsedLayoutOverrides, setError]);

  const handleVisualLayoutChange = useCallback((config: Record<string, unknown>) => {
    setLayoutOverridesJson(JSON.stringify(config, null, 2));
    setError(null);
    setSuccess(null);
  }, [setError]);

  const handleVisualOffsetChange = useCallback((axis: 'x' | 'y', value: string) => {
    if (axis === 'x') {
      setOffsetX(value);
    } else {
      setOffsetY(value);
    }
    setSuccess(null);
  }, []);

  const handleSaveSettings = async () => {
    if (!canManageClientCheckSettings) {
      setError('Your role can manage personal printer profiles, but client check controls require permission for the selected client.');
      return;
    }
    setSaving(true);
    setError(null);
    setSuccess(null);
    try {
      let parsedLayoutOverrides: Record<string, unknown> = {};
      try {
        const parsed = JSON.parse(layoutOverridesJson || '{}');
        if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
          throw new Error('Advanced layout overrides must be a JSON object.');
        }
        parsedLayoutOverrides = parsed as Record<string, unknown>;
      } catch (parseError) {
        setError(parseError instanceof Error ? parseError.message : 'Invalid JSON in advanced layout overrides.');
        setSaving(false);
        return;
      }

      const data = await checksApi.updateSettings({
        check_stock_type: stockType,
        check_offset_x: parseOffsetInput(offsetX),
        check_offset_y: parseOffsetInput(offsetY),
        bank_name: bankName.trim() || null,
        bank_address: bankAddress.trim() || null,
        check_memo_template: memoTemplate.trim() || null,
        auto_create_fit_check: autoCreateFitCheck,
        printer_profile_lock_version: selectedPrinterProfileLockVersion(
          settings?.active_printer_profile_id,
          settings?.active_printer_profile_lock_version,
          activePrinterProfileId,
          activeProfile?.lock_version
        ),
        check_layout_config: parsedLayoutOverrides,
      });
      applySettingsToForm(data.check_settings, true);
      await loadCheckLayout(stockType);
      setSuccess(data.check_settings.active_printer_profile_id
        ? `Saved this client’s check settings, and the alignment for “${data.check_settings.active_printer_profile_name || 'your printer'}”.`
        : 'Saved this client’s check settings. Pick or add a printer to keep its alignment too.');
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to save settings');
    } finally {
      setSaving(false);
    }
  };

  // Access that ends under the confirmation drops the change, so it never comes back if access returns.
  useEffect(() => {
    if (!canManageClientCheckSettings) setNextCheckNumberConfirm(null);
  }, [canManageClientCheckSettings]);

  const handleUpdateNextCheckNumber = () => {
    if (!canManageClientCheckSettings) {
      setError('Changing the client check-number sequence requires permission for the selected client.');
      return;
    }
    const inputError = nextCheckNumberInputError(nextCheckNumber);
    if (inputError) {
      setNextCheckNumberFeedback({ tone: 'error', message: inputError, invalid: true });
      return;
    }
    const num = Number(nextCheckNumber.trim());
    const current = settings?.next_check_number;
    if (current === num) {
      setNextCheckNumberFeedback({ tone: 'success', message: `The next check number is already ${num}.` });
      return;
    }
    // The server refuses a number at or below every issued, used or retired
    // one: say so now, rather than ask to confirm a number it will refuse.
    const floor = Number(settings?.next_check_number_source?.highest_blocked_check_number);
    if (Number.isSafeInteger(floor) && floor > 0 && num <= floor) {
      setNextCheckNumberFeedback({
        tone: 'error',
        message: `Next check number must be higher than the highest issued, used, or retired check number (${floor}). Enter ${floor + 1} or higher.`,
        invalid: true,
      });
      return;
    }
    const question = current != null && num < current
      ? `Set the next check number back down from ${current} to ${num}? Future checks will start at ${num}.`
      : `Set the next check number to ${num}? Future checks will start at ${num}.`;
    setNextCheckNumberConfirm({ num, current, question });
  };

  const saveNextCheckNumber = async ({ num, current }: { num: number; current: number | undefined }) => {
    // A second press before the dialog closes would send the same change twice, and the second would read as someone else's.
    if (nextCheckNumberSavingRef.current || !canManageClientCheckSettings) return;
    nextCheckNumberSavingRef.current = true;
    setNextCheckNumberConfirm(null);
    setNextCheckNumberSaving(true);
    setNextCheckNumberFeedback(null);
    setError(null);
    setSuccess(null);
    try {
      // The number this change starts from: if someone else changes it first, nothing is saved.
      const data = await checksApi.updateNextCheckNumber(num, current);
      setSettings(data.check_settings);
      const after = data.check_settings.next_check_number;
      setNextCheckNumber(String(after));
      const before = data.next_check_number_before ?? current;
      setNextCheckNumberFeedback({
        tone: 'success',
        message: before != null && before !== after ? `Next check number changed from ${before} to ${after}.` : `Next check number updated to ${after}.`,
      });
    } catch (err) {
      const changed = nextCheckNumberChangedFromError(err);
      // Show the number someone else saved, so the next try starts from it.
      if (changed) setSettings((loaded) => (loaded ? { ...loaded, next_check_number: changed.current } : loaded));
      setNextCheckNumberFeedback({
        tone: 'error',
        message: changed?.message ?? (err instanceof Error && err.message.trim() ? err.message : 'Could not change the next check number. Nothing was changed.'),
      });
    } finally {
      nextCheckNumberSavingRef.current = false;
      setNextCheckNumberSaving(false);
    }
  };

  const handleAlignmentTest = async () => {
    setError(null);
    setPreparingAlignment(true);
    try {
      const layoutConfig = parseLayoutOverridesForAction();
      const { blob, filename } = await checksApi.alignmentTestPdf({
        check_stock_type: stockType,
        check_offset_x: parseOffsetInput(offsetX),
        check_offset_y: parseOffsetInput(offsetY),
        check_layout_config: layoutConfig,
      });
      setCheckPreview({
        blob,
        filename: filename || 'alignment_test.pdf',
        title: 'Alignment test preview',
        note: 'This uses the alignment on this page now. Print it at Actual Size or 100%, never Fit or Shrink.',
      });
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to prepare alignment test PDF');
    } finally {
      setPreparingAlignment(false);
    }
  };

  const parseLayoutOverridesForAction = () => {
    const parsed = JSON.parse(layoutOverridesJson || '{}');
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      throw new Error('Advanced layout overrides must be a JSON object.');
    }
    return parsed as Record<string, unknown>;
  };

  const currentDraftCheckSettings = (layoutConfig: Record<string, unknown>) => ({
    check_stock_type: stockType,
    check_offset_x: parseOffsetInput(offsetX),
    check_offset_y: parseOffsetInput(offsetY),
    bank_name: bankName.trim() || null,
    bank_address: bankAddress.trim() || null,
    check_memo_template: memoTemplate.trim() || null,
    auto_create_fit_check: autoCreateFitCheck,
    check_layout_config: layoutConfig,
  });

  const handleTestCheckPdf = async () => {
    setError(null);
    setSuccess(null);
    try {
      const layoutConfig = parseLayoutOverridesForAction();
      setGeneratingTestCheck(true);
      const { blob, filename } = await checksApi.testCheckPdf({
        sample_type: testCheckType,
        check_settings: currentDraftCheckSettings(layoutConfig),
      });
      setCheckPreview({ blob, filename: filename || `test_check_${testCheckType}.pdf`, title: 'Test check preview', note: 'This uses the draft currently on screen. Previewing never changes saved client settings or printer profiles.' });
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to generate test check PDF');
    } finally {
      setGeneratingTestCheck(false);
    }
  };

  const handleSaveCurrentAsProfile = async () => {
    const name = newProfileName.trim();
    if (!name) { setError('Give the printer a name.'); return; }
    setError(null);

    let layoutConfig: Record<string, unknown>;
    try {
      layoutConfig = JSON.parse(layoutOverridesJson || '{}');
    } catch {
      setError('Invalid JSON in advanced layout overrides. Please fix it before saving.');
      return;
    }

    let parsedOffsetX: number;
    let parsedOffsetY: number;
    try {
      parsedOffsetX = parseOffsetInput(offsetX);
      parsedOffsetY = parseOffsetInput(offsetY);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'X and Y offsets must be numbers.');
      return;
    }

    setProfileSaving(true);
    try {
      let response: Awaited<ReturnType<typeof printerProfilesApi.create>>;
      try {
        response = await printerProfilesApi.create({
          name,
          description: newProfileDescription.trim() || null,
          notes: newProfileNotes.trim() || null,
          check_stock_type: stockType,
          check_offset_x: parsedOffsetX,
          check_offset_y: parsedOffsetY,
          check_layout_config: layoutConfig,
        });
      } catch (err) {
        const status = (err as { status?: unknown } | null)?.status;
        // A refusal (4xx) means nothing was saved. Without an answer (no
        // connection, 0, 5xx) it may have been: read the list and say what's
        // there, and never send the save again on our own.
        if (typeof status === 'number' && status > 0 && status < 500) {
          setError(err instanceof Error ? err.message : 'Failed to save profile');
        } else {
          const saved = await loadProfiles();
          const expectedOffsetX = normalizeOffsetScale3(parsedOffsetX);
          const expectedOffsetY = normalizeOffsetScale3(parsedOffsetY);
          const sameName = saved?.find((profile) => profile.name.trim().toLowerCase() === name.toLowerCase() && profile.check_stock_type === stockType);
          // Only the printer this save sent counts as saved: same name and the same calibration.
          const match = sameName
            && expectedOffsetX !== null
            && expectedOffsetY !== null
            && normalizeOffsetScale3(sameName.check_offset_x) === expectedOffsetX
            && normalizeOffsetScale3(sameName.check_offset_y) === expectedOffsetY
            && stableLayoutJson(sameName.check_layout_config || {}) === stableLayoutJson(layoutConfig)
            ? sameName
            : undefined;
          if (match) {
            setNewProfileName('');
            setNewProfileDescription('');
            setNewProfileNotes('');
            setShowAddProfile(false);
            setSuccess(`We didn't get an answer, but “${match.name}” is saved in Your printers. Choose Use this printer on it to start using it.`);
          } else if (sameName) {
            setError(`We didn't get an answer. A printer with this name already exists; check its settings. “${sameName.name}” in Your printers has a different alignment from the one you entered, so it may not be the one you just saved.`);
          } else if (saved) {
            setError(`We didn't get an answer, and “${name}” isn't in Your printers, so it wasn't saved. Check your connection, then save it again.`);
          } else {
            setError(`We didn't get an answer and couldn't check Your printers. Reload this page to see whether “${name}” was saved before you save it again.`);
          }
        }
        return;
      }
      try {
        await printerProfilesApi.selectForMe(stockType, response.printer_profile.id);
        setNewProfileName('');
        setNewProfileDescription('');
        setNewProfileNotes('');
        setShowAddProfile(false);
        setActivePrinterProfileId(response.printer_profile.id);
        setActivePrinterProfileName(response.printer_profile.name);
        setSettings((current) => current ? {
          ...current,
          check_offset_x: parsedOffsetX,
          check_offset_y: parsedOffsetY,
          check_layout_config: layoutConfig,
          active_printer_profile_id: response.printer_profile.id,
          active_printer_profile_name: response.printer_profile.name,
          active_printer_profile_lock_version: response.printer_profile.lock_version,
        } : current);
        if (settings) {
          setSavedSettingsSnapshot(checkSettingsSnapshot({
            stockType: settings.check_stock_type,
            offsetX,
            offsetY,
            bankName: settings.bank_name ?? '',
            bankAddress: settings.bank_address ?? '',
            layoutOverridesJson,
            memoTemplate: settings.check_memo_template ?? '',
            autoCreateFitCheck: settings.auto_create_fit_check,
          }));
        }
        setSuccess(`Saved and selected “${response.printer_profile.name}” for you.`);
        await loadProfiles();
      } catch (err) {
        // Saved, but not chosen: say so, so nobody saves it a second time.
        setNewProfileName('');
        setNewProfileDescription('');
        setNewProfileNotes('');
        setShowAddProfile(false);
        await loadProfiles();
        setError(`Saved “${response.printer_profile.name}”, but couldn't select it for you${err instanceof Error && err.message ? ` (${err.message})` : ''}. Choose Use this printer on it in Your printers.`);
      }
    } finally {
      setProfileSaving(false);
    }
  };

  const handleApplyProfile = async (profile: PrinterProfile) => {
    if (profile.check_stock_type !== stockType) {
      setError(`“${profile.name}” is set up for different check paper (${stockTypeLabel(profile.check_stock_type)}). Change this client’s check paper first.`);
      return;
    }
    if (settings?.check_stock_type !== stockType) {
      setError('Save this client’s new check paper before you pick a printer for it.');
      return;
    }
    if (!confirmDiscardUnsavedChanges(`You have changes that aren’t saved. Using “${profile.name}” replaces the alignment on this page. Continue?`)) return;

    setError(null);
    try {
      await printerProfilesApi.selectForMe(stockType, profile.id);
      const data = await checksApi.getSettings();
      if (data.check_settings.check_stock_type !== stockType) {
        skipNextLayoutEffectRef.current = true;
      }
      applySettingsToForm(data.check_settings, true);
      await loadCheckLayout(data.check_settings.check_stock_type);
      setSuccess(`“${profile.name}” is now the printer you use for this check paper.`);
      await loadProfiles();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to apply profile');
    }
  };

  const handleClearActiveProfile = async () => {
    if (!window.confirm(`Stop using “${activePrinterProfileName || 'this printer'}”? This changes only your own choice.`)) return;
    setError(null);
    setSuccess(null);
    try {
      await printerProfilesApi.clearSelection(stockType);
      setActivePrinterProfileId(null);
      setActivePrinterProfileName(null);
      setSuccess('You’re no longer using that printer. It’s still here for everyone at your firm.');
      await loadProfiles();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to clear active printer profile');
    }
  };

  const handleUpdateProfile = async (id: number) => {
    if (!editProfileName.trim()) { setError('Give the printer a name.'); return; }
    setProfileSaving(true);
    setError(null);
    try {
      await printerProfilesApi.update(id, {
        name: editProfileName.trim(),
        description: editProfileDescription.trim() || null,
        notes: editProfileNotes.trim() || null,
        lock_version: profiles.find((profile) => profile.id === id)?.lock_version,
      });
      setEditingProfileId(null);
      setSuccess('Printer updated.');
      loadProfiles();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to update profile');
    } finally {
      setProfileSaving(false);
    }
  };

  const handleDeleteProfile = async (id: number, name: string) => {
    if (!window.confirm(`Archive printer “${name}”? Anyone using it will need to pick another one.`)) return;
    try {
      await printerProfilesApi.delete(id);
      setSuccess('Printer archived.');
      loadProfiles();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to delete profile');
    }
  };

  const handleOpenAddProfile = () => {
    setShowAddProfile(true);
    window.requestAnimationFrame(() => {
      newProfileNameInputRef.current?.scrollIntoView({ behavior: 'smooth', block: 'center' });
      newProfileNameInputRef.current?.focus({ preventScroll: true });
    });
  };

  const handleCloneProfile = async (profile: PrinterProfile) => {
    const shouldLoadCalibration = profile.check_stock_type === stockType && confirmDiscardUnsavedChanges(
      `You have changes that aren’t saved. Copying “${profile.name}” replaces the alignment on this page with the copy’s. Continue?`,
    );
    setProfileSaving(true);
    setError(null);
    try {
      const response = await printerProfilesApi.clone(profile.id);
      const copy = response.printer_profile;
      if (copy.check_stock_type === stockType && shouldLoadCalibration) {
        setOffsetX(Number(copy.check_offset_x).toFixed(3));
        setOffsetY(Number(copy.check_offset_y).toFixed(3));
        setLayoutOverridesJson(JSON.stringify(copy.check_layout_config || {}, null, 2));
        setSuccess(`Made “${copy.name}”, your own copy, and put its alignment on this page. Choose Use this printer on it to start using it.`);
      } else if (copy.check_stock_type === stockType) {
        setSuccess(`Made “${copy.name}”, your own copy. Your unsaved changes on this page are still here.`);
      } else {
        setSuccess(`Made “${copy.name}”, your own copy. It’s for different check paper (${stockTypeLabel(copy.check_stock_type)}), so this page didn’t change.`);
      }
      await loadProfiles();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to copy profile');
    } finally {
      setProfileSaving(false);
    }
  };

  const handleOverwriteProfile = async (profile: PrinterProfile) => {
    if (!window.confirm(`Save the alignment on this page to “${profile.name}”? Everyone who uses this printer gets it.`)) return;
    setError(null);
    let layoutConfig: Record<string, unknown>;
    try {
      layoutConfig = JSON.parse(layoutOverridesJson || '{}');
    } catch {
      setError('Invalid JSON in advanced layout overrides. Please fix it before overwriting.');
      return;
    }
    try {
      await printerProfilesApi.update(profile.id, {
        check_stock_type: stockType,
        check_offset_x: parseOffsetInput(offsetX),
        check_offset_y: parseOffsetInput(offsetY),
        check_layout_config: layoutConfig,
        lock_version: profile.lock_version,
      });
      setSuccess(`Saved this page’s alignment to “${profile.name}”.`);
      loadProfiles();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to update profile');
    }
  };

  const handleResetAdvancedOverrides = () => {
    setLayoutOverridesJson('{}');
    setSuccess(null);
    setError(null);
  };

  const handleClearProfileCalibration = () => {
    setOffsetX('0.000');
    setOffsetY('0.000');
    setLayoutOverridesJson('{}');
    setSuccess('Back to standard alignment. Print a test page, then save when it looks right.');
    setError(null);
  };

  const handleStockTypeChange = (nextStockType: CheckStockType) => {
    if (nextStockType === stockType) return;

    const hasFieldOverrides = parsedLayoutOverrides === null || stableLayoutJson(parsedLayoutOverrides) !== '{}';
    const nextSelection = profileSelections.find((selection) => selection.check_stock_type === nextStockType);
    const nextProfile = nextSelection
      ? profiles.find((profile) => profile.id === nextSelection.printer_profile_id) || null
      : null;
    setStockType(nextStockType);
    setActivePrinterProfileId(nextProfile?.id ?? null);
    setActivePrinterProfileName(nextProfile?.name ?? null);
    setOffsetX(Number(nextProfile?.check_offset_x ?? 0).toFixed(3));
    setOffsetY(Number(nextProfile?.check_offset_y ?? 0).toFixed(3));
    setLayoutOverridesJson(JSON.stringify(nextProfile?.check_layout_config ?? {}, null, 2));
    setError(null);

    if (nextProfile) {
      setSuccess(`Check paper changed. Loaded your printer “${nextProfile.name}” alignment. Save to use this check paper for the client.`);
    } else if (hasFieldOverrides) {
      setSuccess("Check paper changed. You haven’t picked a printer for this paper, so the alignment is back to standard. Print a test page, then save.");
    } else {
      setSuccess(null);
    }
  };

  if (loading) {
    return (
      <div className="min-h-screen bg-gray-50">
        <Header title="Check printing setup" />
        <div className="p-8 text-center text-gray-500">Loading…</div>
      </div>
    );
  }

  return (
    <div className="min-h-screen bg-gray-50">
      <Header
        title="Check printing setup"
        description={canManageClientCheckSettings
          ? `Pick your printer, and set the check paper, bank details and check numbers for ${clientName}.`
          : 'Pick the printer you use and line up checks with it.'}
      />

      <div className="mx-auto max-w-6xl space-y-6 p-4 sm:p-6 lg:p-8">

        {returnTo && (
          <Link to={returnTo} className="inline-flex min-h-11 items-center gap-2 text-sm font-semibold text-primary-800 hover:underline">
            <ArrowLeft aria-hidden="true" className="h-4 w-4" />Back to pay period
          </Link>
        )}

        {/* Feedback */}
        {error && (
          <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />
        )}
        {success && (
          <ActionFeedback tone="success" message={success} />
        )}
        {hasUnsavedCheckSettings && (
          <div className="rounded-lg border border-amber-200 bg-amber-50 px-4 py-3 text-sm text-amber-900">
            You have changes that aren’t saved yet. To keep them, {canManageClientCheckSettings
              ? <>choose <strong>Save this client’s check settings</strong>, or save them as a new printer</>
              : <>choose <strong>Save as a new printer</strong></>}.
          </div>
        )}

        {!canManageClientCheckSettings && (
          <div className="flex items-start gap-4 rounded-xl border border-slate-200 bg-white px-4 py-4 text-sm text-slate-700">
            <LockKeyhole className="mt-0.5 h-4 w-4 shrink-0 text-slate-500" />
            <div>
              <p className="font-semibold text-slate-900">Your printer choice is personal</p>
              <p className="mt-1 leading-5">You can use, add and copy printers shared by your firm. To change this client’s check paper, bank details or check numbers, ask your firm’s admin.</p>
            </div>
          </div>
        )}

        <nav aria-label="Start here" className="rounded-2xl border border-blue-100 bg-blue-50 p-4 text-blue-950">
          <p className="font-semibold">Start here</p>
          <p className="mt-1 text-sm">Do these once for each printer. After that, print checks from the pay run&apos;s <PayRunChecksTab />.</p>
          <ol className="mt-3 grid gap-2 sm:grid-cols-3">
            <li><a href="#printer-profiles" className="flex min-h-11 items-center gap-2 rounded-xl border border-blue-200 bg-white px-3 py-2 text-sm font-semibold hover:border-blue-400"><span aria-hidden="true" className="flex h-6 w-6 shrink-0 items-center justify-center rounded-full bg-blue-700 text-xs text-white">1</span>Add or choose your printer</a></li>
            <li><a href="#line-up-checks" className="flex min-h-11 items-center gap-2 rounded-xl border border-blue-200 bg-white px-3 py-2 text-sm font-semibold hover:border-blue-400"><span aria-hidden="true" className="flex h-6 w-6 shrink-0 items-center justify-center rounded-full bg-blue-700 text-xs text-white">2</span>Print a test page and line it up</a></li>
            <li><a href={canManageClientCheckSettings ? '#check-numbers' : '#how-check-printing-works'} className="flex min-h-11 items-center gap-2 rounded-xl border border-blue-200 bg-white px-3 py-2 text-sm font-semibold hover:border-blue-400"><span aria-hidden="true" className="flex h-6 w-6 shrink-0 items-center justify-center rounded-full bg-blue-700 text-xs text-white">3</span>{canManageClientCheckSettings ? 'Check the next check number' : 'See how printing works'}</a></li>
          </ol>
        </nav>

        {/* Printer Profiles */}
        <Card id="printer-profiles" className="scroll-mt-4">
          <div className="flex flex-col gap-4 border-b p-4 sm:flex-row sm:items-center sm:justify-between">
            <div>
              <h2 className="font-semibold text-gray-900">Your printers</h2>
              <p className="text-sm text-gray-500 mt-0.5">
                Pick the printer you print checks with. Each one remembers how checks line up on it.
              </p>
              <p className="mt-1 text-sm text-gray-600">
                Everyone at your firm can use these printers. Your choice is only for you, and it covers every client with the same check paper.
              </p>
              <p className="mt-2 text-sm">
                {activePrinterProfileId ? (
                  <span className="inline-flex items-center rounded-md border border-green-200 bg-green-50 px-2 py-1 font-medium text-green-800">
                    You print with: {activePrinterProfileName || activeProfile?.name || 'your chosen printer'}
                  </span>
                ) : (
                  <span className="inline-flex items-center rounded-md border border-slate-200 bg-slate-50 px-2 py-1 font-medium text-slate-700">
                    You haven’t picked a printer for this check paper yet
                  </span>
                )}
              </p>
            </div>
            <div className="grid grid-cols-1 gap-2 sm:flex sm:flex-wrap sm:justify-end [&>button]:w-full sm:[&>button]:w-auto">
              {activePrinterProfileId && (
                <Button variant="outline" size="sm" onClick={handleClearActiveProfile}>
                  Stop using this printer
                </Button>
              )}
              <Button size="sm" variant={showAddProfile ? 'outline' : undefined} onClick={() => showAddProfile ? setShowAddProfile(false) : handleOpenAddProfile()}>
                {showAddProfile ? 'Cancel' : 'Add my printer'}
              </Button>
            </div>
          </div>
          <CardContent className="p-4 space-y-3">
            {showAddProfile && (
              <div className="rounded-lg border border-blue-200 bg-blue-50 p-3 space-y-2">
                <p className="text-sm font-medium text-blue-900">Name your printer. It’s saved with the alignment on this page, and you can change that later.</p>
                <div className="grid grid-cols-1 sm:grid-cols-2 gap-2">
                  <div>
                    <Label className="text-xs">Printer name *</Label>
                    <Input
                      ref={newProfileNameInputRef}
                      value={newProfileName}
                      onChange={(e) => setNewProfileName(e.target.value)}
                      placeholder="e.g., Office HP LaserJet"
                    />
                  </div>
                  <div>
                    <Label className="text-xs">Description</Label>
                    <Input
                      value={newProfileDescription}
                      onChange={(e) => setNewProfileDescription(e.target.value)}
                      placeholder="e.g., Main office printer"
                    />
                  </div>
                </div>
                <div>
                  <Label className="text-xs">Notes for printing</Label>
                  <Textarea
                    value={newProfileNotes}
                    onChange={(e) => setNewProfileNotes(e.target.value)}
                    placeholder="e.g., Print at Actual Size / 100%, use tray 2 for check stock"
                    className="min-h-[60px] text-sm"
                  />
                </div>
                <div className="flex justify-end">
                  <Button size="sm" onClick={handleSaveCurrentAsProfile} disabled={profileSaving}>
                    {profileSaving ? 'Saving...' : 'Save printer'}
                  </Button>
                </div>
              </div>
            )}

            {profiles.length === 0 && !showAddProfile && (
              <p className="text-sm text-gray-700">No printers yet. Choose <strong>Add my printer</strong> and give it a name.</p>
            )}

            {profiles.map((profile) => {
              const currentOffsetX = comparableOffset(offsetX);
              const currentOffsetY = comparableOffset(offsetY);
              const profileValuesMatchCurrent =
                profile.check_stock_type === stockType &&
                currentOffsetX !== null &&
                currentOffsetY !== null &&
                normalizeOffsetScale3(profile.check_offset_x) === currentOffsetX &&
                normalizeOffsetScale3(profile.check_offset_y) === currentOffsetY &&
                stableLayoutJson(profile.check_layout_config || {}) === stableLayoutJson(parsedLayoutOverrides || {});
              const profileMatchesCurrent = activePrinterProfileId === profile.id;
              const hasCustomLayout = stableLayoutJson(profile.check_layout_config || {}) !== '{}';
              return (
              <div key={profile.id} className={`rounded-lg border p-3 transition-colors ${profileMatchesCurrent ? 'border-blue-300 bg-blue-50/50' : 'hover:bg-gray-50'}`}>
                {editingProfileId === profile.id ? (
                  <div className="space-y-2">
                    <div className="grid grid-cols-1 sm:grid-cols-2 gap-2">
                      <div>
                        <Label className="text-xs">Name</Label>
                        <Input value={editProfileName} onChange={(e) => setEditProfileName(e.target.value)} />
                      </div>
                      <div>
                        <Label className="text-xs">Description</Label>
                        <Input value={editProfileDescription} onChange={(e) => setEditProfileDescription(e.target.value)} />
                      </div>
                    </div>
                    <div>
                      <Label className="text-xs">Notes</Label>
                      <Textarea value={editProfileNotes} onChange={(e) => setEditProfileNotes(e.target.value)} className="min-h-[60px] text-sm" />
                    </div>
                    <div className="flex gap-2 justify-end">
                      <Button variant="outline" size="sm" onClick={() => setEditingProfileId(null)}>Cancel</Button>
                      <Button size="sm" onClick={() => handleUpdateProfile(profile.id)} disabled={profileSaving}>Save</Button>
                    </div>
                  </div>
                ) : (
                  <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
                    <div className="flex-1 min-w-0">
                      <div className="flex items-center gap-2">
                        <span className="font-medium text-gray-900">{profile.name}</span>
                        {profile.is_default && (
                          <span className="text-xs bg-blue-100 text-blue-700 px-1.5 py-0.5 rounded">Default</span>
                        )}
                        {profileMatchesCurrent && (
                          <span className="text-xs bg-green-100 text-green-700 px-1.5 py-0.5 rounded">You use this one</span>
                        )}
                        {!profileMatchesCurrent && profileValuesMatchCurrent && (
                          <span className="text-xs bg-slate-100 text-slate-600 px-1.5 py-0.5 rounded">Same alignment as this page</span>
                        )}
                      </div>
                      {profile.description && (
                        <p className="text-sm text-gray-600 mt-0.5"><span className="font-semibold text-gray-700">Note:</span> {profile.description}</p>
                      )}
                      <p className="text-xs text-gray-600 mt-1">
                        {stockTypeLabel(profile.check_stock_type)}. {alignmentInWords(profile.check_offset_x, profile.check_offset_y)}{hasCustomLayout ? ' Some fields are moved too.' : ''}
                      </p>
                      {profile.notes && (
                        <div className="mt-2 rounded bg-amber-50 border border-amber-200 px-2 py-1.5">
                          <p className="text-xs font-medium text-amber-800">Print Notes:</p>
                          <p className="text-xs text-amber-700 whitespace-pre-wrap">{profile.notes}</p>
                        </div>
                      )}
                    </div>
                    <div className="grid shrink-0 grid-cols-1 gap-2 sm:flex sm:flex-col sm:gap-1 [&>button]:w-full sm:[&>button]:w-auto">
                      <Button
                        size="sm"
                        onClick={() => handleApplyProfile(profile)}
                        disabled={profileMatchesCurrent || profile.check_stock_type !== stockType}
                        title={profile.check_stock_type !== stockType ? 'This printer is set up for different check paper' : undefined}
                      >
                        {profileMatchesCurrent ? 'You use this one' : profile.check_stock_type === stockType ? 'Use this printer' : 'Different check paper'}
                      </Button>
                      <ActionMenu
                        ariaLabel={`More for ${profile.name}`}
                        menuLabel={`More for ${profile.name}`}
                        items={[
                          ...(profile.can_update_calibration ? [{ key: 'calibration', label: 'Save this page’s alignment to it', onSelect: () => void handleOverwriteProfile(profile) }] : []),
                          { key: 'copy', label: 'Make my own copy', unavailable: profileSaving ? 'Wait for the last change to save' : undefined, onSelect: () => void handleCloneProfile(profile) },
                          ...(profile.can_edit ? [{
                            key: 'edit',
                            label: 'Edit name and notes',
                            onSelect: () => {
                              setEditingProfileId(profile.id);
                              setEditProfileName(profile.name);
                              setEditProfileDescription(profile.description || '');
                              setEditProfileNotes(profile.notes || '');
                            },
                          }] : []),
                          ...(profile.can_archive ? [{ key: 'archive', label: 'Archive', tone: 'danger' as const, onSelect: () => void handleDeleteProfile(profile.id, profile.name) }] : []),
                        ]}
                      />
                    </div>
                  </div>
                )}
              </div>
              );
            })}
          </CardContent>
        </Card>

        {/* Check Stock Settings */}
        <Card id="line-up-checks" className="scroll-mt-4">
          <div className="p-4 border-b">
            <h2 className="font-semibold text-gray-900">{canManageClientCheckSettings ? `${clientName}: check paper, alignment and bank details` : 'Line up checks with your printer'}</h2>
            <p className="text-sm text-gray-500 mt-0.5">
              {canManageClientCheckSettings
                ? 'Print a test page on plain paper first. Change the alignment only if the test page doesn’t match your checks.'
                : 'Print a test page on plain paper first. If it doesn’t match your checks, move the print, then save it as a new printer.'}
            </p>
          </div>
          <CardContent className="p-4 space-y-4">
            {/* Stock Type */}
            <div className="space-y-1">
              <Label htmlFor="stock-type">Check paper</Label>
              <Select
                id="stock-type"
                value={stockType}
                onChange={(e) => handleStockTypeChange(e.target.value as CheckStockType)}
                className="w-64"
                disabled={!canManageClientCheckSettings}
              >
                <option value="top_check">Top-of-page check</option>
                <option value="bottom_check">Bottom-of-page check</option>
                <option value="first_hawaiian_4up">First Hawaiian 4-Up</option>
              </Select>
              <p className="text-xs text-gray-500">
                Top or bottom: one check on each page, with the pay stub on the same page. First Hawaiian 4-Up: four checks on each page, with separate pay stubs.
              </p>
            </div>

            {/* Alignment test */}
            <div className="space-y-3 border-t pt-4">
              <div className="rounded-lg border border-blue-100 bg-blue-50 px-4 py-3">
                <div className="flex flex-col gap-3 lg:flex-row lg:items-end lg:justify-between">
                  <div>
                    <Label htmlFor="test-check-type">Test print</Label>
                    <p className="mt-1 text-xs text-blue-900">
                      See a made-up check with the settings on this page. Print it on plain paper.
                    </p>
                  </div>
                  <div className="flex flex-wrap items-end gap-2">
                    <Select
                      id="test-check-type"
                      value={testCheckType}
                      onChange={(e) => setTestCheckType(e.target.value as TestCheckType)}
                      className="w-56 bg-white"
                    >
                      <option value="payroll">Payroll check</option>
                      <option value="fit">Income tax check</option>
                      <option value="grt">Gross receipts tax (GRT) check</option>
                      <option value="vendor">Vendor check</option>
                    </Select>
                    <Button variant="outline" onClick={handleTestCheckPdf} type="button" disabled={generatingTestCheck}>
                      {generatingTestCheck ? (
                        <><div className="w-4 h-4 mr-2 animate-spin rounded-full border-2 border-gray-300 border-t-gray-600" /> Generating...</>
                      ) : (
                        <><Eye className="w-4 h-4 mr-2" /> Preview test check</>
                      )}
                    </Button>
                  </div>
                </div>
              </div>
              <Button variant="outline" onClick={handleAlignmentTest} type="button" disabled={preparingAlignment}>
                {preparingAlignment ? (
                  <><div className="w-4 h-4 mr-2 animate-spin rounded-full border-2 border-gray-300 border-t-gray-600" /> Preparing...</>
                ) : (
                  <><Eye className="w-4 h-4 mr-2" /> Preview alignment page</>
                )}
              </Button>
              <p className="text-xs text-gray-500">
                The alignment test page marks where each part of the check will print.
                Print it on plain paper and hold it up against a real blank check. If they match, you’re done here.
              </p>
            </div>

            {/* Folded: only needed when the test page doesn't match the checks. */}
            <details className="rounded-lg border border-slate-200 bg-white px-4 py-3">
              <summary className="min-h-11 cursor-pointer py-2 text-sm font-semibold text-gray-900">The test page doesn’t match? Move the print</summary>
              <div className="mt-3 space-y-4">
                {/* Offset calibration */}
                <div className="space-y-3">
                  <div>
                    <h3 className="text-sm font-semibold text-gray-900">Move the print on the check</h3>
                    <p className="mt-0.5 text-xs text-gray-500">
                      Drag a field or use the arrow buttons, then print another test page. It’s easier on a computer than on a phone.
                    </p>
                  </div>
                  <CheckLayoutEditor
                    stockType={stockType}
                    offsetX={offsetX}
                    offsetY={offsetY}
                    layoutConfig={parsedLayoutOverrides ?? {}}
                    layout={checkLayout}
                    disabled={!parsedLayoutOverrides}
                    onLayoutConfigChange={handleVisualLayoutChange}
                    onOffsetChange={handleVisualOffsetChange}
                  />
                  {!parsedLayoutOverrides && (
                    <p className="rounded-lg border border-amber-200 bg-amber-50 px-3 py-2 text-sm text-amber-800">
                      Fix the exact layout settings under Advanced first.
                    </p>
                  )}
                </div>

                {stockType === 'first_hawaiian_4up' && (
                  <div className="rounded-lg border border-amber-200 bg-amber-50 px-4 py-3">
                    <div className="grid gap-3 sm:grid-cols-[220px_minmax(0,1fr)] sm:items-start">
                      <div className="space-y-1">
                        <Label htmlFor="fhb-slot-drift">Lower-check drift correction</Label>
                        <NumericInput
                          id="fhb-slot-drift"
                          value={fhbSlotPitchAdjustmentInches}
                          onValueChange={handleFhbSlotPitchAdjustmentChange}
                          min={-0.5}
                          max={0.5}
                          fixedDecimalsOnBlur={3}
                          disabled={!parsedLayoutOverrides}
                          className="w-32 bg-white font-mono"
                        />
                        <p className="text-xs text-amber-800">Inches per lower row</p>
                      </div>
                      <div className="text-sm text-amber-900">
                        <p className="font-medium">Use this only when Check 1 is aligned but Checks 2-4 drift progressively.</p>
                        <p className="mt-1 text-xs leading-relaxed">
                          Positive values move each lower quadrant farther down than the one above it. If the amount/date fields climb higher on each lower check, enter a positive correction such as 0.030, print an alignment test, then adjust in small steps.
                        </p>
                      </div>
                    </div>
                  </div>
                )}

                <div className="grid gap-4 sm:grid-cols-2">
                  <div className="space-y-1">
                    <Label htmlFor="offset-x">Move right or left (inches)</Label>
                    <Input
                      id="offset-x"
                      type="text"
                      inputMode="decimal"
                      value={offsetX}
                      onChange={(e) => setOffsetX(e.target.value)}
                      className="w-full font-mono sm:w-32"
                    />
                    <p className="text-xs text-gray-500">0.1 moves the print right. -0.1 moves it left.</p>
                  </div>
                  <div className="space-y-1">
                    <Label htmlFor="offset-y">Move up or down (inches)</Label>
                    <Input
                      id="offset-y"
                      type="text"
                      inputMode="decimal"
                      value={offsetY}
                      onChange={(e) => setOffsetY(e.target.value)}
                      className="w-full font-mono sm:w-32"
                    />
                    <p className="text-xs text-gray-500">0.1 moves the print up. -0.1 moves it down.</p>
                  </div>
                </div>

                {/* Advanced layout tuning */}
                <details className="rounded-lg border border-dashed border-gray-300 bg-gray-50 px-4 py-3">
                  <summary className="cursor-pointer text-sm font-medium text-gray-900">
                    Advanced
                  </summary>
                  <div className="mt-3 space-y-2">
                    <div>
                      <Label htmlFor="layout-overrides">Exact layout settings (JSON)</Label>
                      <p className="text-xs text-gray-500 mt-1">
                        This is only for unusual printers or stock. Leave it as <span className="font-mono">{'{}'}</span> unless you know a specific field needs adjustment.
                      </p>
                    </div>
                    <Textarea
                      id="layout-overrides"
                      value={layoutOverridesJson}
                      onChange={(e) => setLayoutOverridesJson(e.target.value)}
                      className="min-h-[260px] font-mono text-xs"
                      spellCheck={false}
                    />
                    <div className="flex flex-wrap items-center gap-3">
                      <Button variant="outline" type="button" onClick={handleResetAdvancedOverrides}>
                        Clear these settings
                      </Button>
                      <p className="text-xs text-gray-500">
                        Example keys: <span className="font-mono">check_face.date.x</span>,
                        <span className="font-mono"> check_face.payee.y</span>,
                        <span className="font-mono"> stub.row1_y</span>,
                        <span className="font-mono"> stub.summary_y_offset</span>,
                        <span className="font-mono"> stub.table_padding_x</span>,
                        <span className="font-mono"> calibration.slot_pitch_adjustment</span>.
                      </p>
                    </div>
                  </div>
                </details>
                <Button variant="outline" size="sm" type="button" onClick={handleClearProfileCalibration}>
                  Start over with standard alignment
                </Button>
              </div>
            </details>

            {/* Client-level check text */}
            {canManageClientCheckSettings && <><div className="space-y-1">
              <Label htmlFor="bank-name">Bank name (printed on the check)</Label>
              <Input
                id="bank-name"
                value={bankName}
                onChange={(e) => setBankName(e.target.value)}
                placeholder="Bank of Guam"
                className="max-w-xs"
              />
            </div>
            <div className="space-y-1">
              <Label htmlFor="bank-address">Bank address</Label>
              <Input
                id="bank-address"
                value={bankAddress}
                onChange={(e) => setBankAddress(e.target.value)}
                placeholder="Street, city, state, ZIP"
                className="max-w-md"
              />
            </div>

            {/* Memo template */}
            <div className="space-y-1">
              <Label htmlFor="memo-template">Memo printed on each check</Label>
              <Input
                id="memo-template"
                value={memoTemplate}
                onChange={(e) => setMemoTemplate(e.target.value)}
                placeholder="Payroll and the dates"
                className="max-w-lg"
              />
              <p className="pt-1 text-xs text-gray-600" id="memo-details-help">Leave it blank to print “Payroll” and the pay period dates. Or add a detail that gets filled in on each check:</p>
              <div role="group" aria-labelledby="memo-details-help" className="flex flex-wrap gap-2">
                {MEMO_DETAILS.map((detail) => (
                  <Button key={detail.code} type="button" variant="outline" size="sm" onClick={() => setMemoTemplate((memo) => `${memo.trimEnd()}${memo.trim() ? ' ' : ''}${detail.code}`)}>
                    {detail.label}
                  </Button>
                ))}
              </div>
            </div>

            <div className="flex items-center justify-between gap-4 border-t pt-4">
              <div>
                <Label className="text-sm font-medium text-gray-900">Make the income tax check automatically</Label>
                <p className="text-xs text-gray-500 mt-0.5">
                  When this is on, committing a payroll also makes a check to &quot;Treasurer of Guam&quot;
                  for all the income tax taken out of that payroll. Send it with Guam DRT Form 500.
                </p>
              </div>
              <button
                type="button"
                role="switch"
                aria-label="Make the income tax check automatically"
                aria-checked={autoCreateFitCheck}
                onClick={() => setAutoCreateFitCheck(!autoCreateFitCheck)}
                className={`relative inline-flex h-6 w-11 shrink-0 cursor-pointer rounded-full border-2 border-transparent transition-colors duration-200 ease-in-out focus:outline-none focus-visible:ring-2 focus-visible:ring-blue-500 ${
                  autoCreateFitCheck ? 'bg-blue-600' : 'bg-gray-200'
                }`}
              >
                <span
                  className={`pointer-events-none inline-block h-5 w-5 transform rounded-full bg-white shadow ring-0 transition duration-200 ease-in-out ${
                    autoCreateFitCheck ? 'translate-x-5' : 'translate-x-0'
                  }`}
                />
              </button>
            </div></>}

            <div className="flex justify-end pt-2">
              {canManageClientCheckSettings ? (
                <Button onClick={handleSaveSettings} disabled={saving}>
                  {saving ? 'Saving…' : 'Save this client’s check settings'}
                </Button>
              ) : (
                <Button variant="outline" onClick={handleOpenAddProfile}>
                  Save as a new printer
                </Button>
              )}
            </div>
          </CardContent>
        </Card>

        {/* Client-wide controls */}
        {canManageClientCheckSettings && <>
        {/* Check Number Sequencing */}
        <Card id="check-numbers" className="scroll-mt-4">
          <div className="p-4 border-b">
            <h2 className="font-semibold text-gray-900 [overflow-wrap:anywhere]">{clientName}: check numbers</h2>
            <p className="text-sm text-gray-600 mt-0.5">
              Each new check gets the next check number automatically when payroll is committed, counting up one at a time.
            </p>
          </div>
          <CardContent className="p-4 space-y-4">
            {suggestedNumber && <div className="space-y-2 text-sm leading-6">
              <p>Suggested from the previous provider’s highest numeric check: {suggestedNumber}. Current saved next number: {settings?.next_check_number}. Confirm the number on the client’s actual check stock, edit if needed, then select Update next number.</p>
              <Link className="inline-flex min-h-11 items-center text-primary-800 underline" to={`/companies/${scopeCompanyId}/prior-provider-history`}>Back to prior-provider history</Link>
            </div>}
            <div className="flex flex-wrap items-end gap-3">
              <div className="space-y-1">
                <Label htmlFor="next-check-number">Next check number</Label>
                {/* Kept exactly as typed; Update next number says what is wrong with it. */}
                <Input
                  id="next-check-number"
                  type="text"
                  inputMode="numeric"
                  autoComplete="off"
                  value={nextCheckNumber}
                  aria-invalid={nextCheckNumberFeedback?.invalid || undefined}
                  aria-describedby={nextCheckNumberFeedback ? 'next-check-number-feedback' : undefined}
                  onChange={(event) => {
                    setNextCheckNumberFeedback(null);
                    setNextCheckNumber(event.target.value);
                  }}
                  className="w-32 font-mono"
                />
              </div>
              <Button
                ref={updateNextCheckNumberRef}
                variant="outline"
                onClick={handleUpdateNextCheckNumber}
                disabled={nextCheckNumberSaving}
              >
                {nextCheckNumberSaving ? 'Updating…' : 'Update next number'}
              </Button>
            </div>
            {nextCheckNumberFeedback && (
              <p
                id="next-check-number-feedback"
                role={nextCheckNumberFeedback.tone === 'error' ? 'alert' : 'status'}
                className={`rounded-lg border px-3 py-2 text-sm leading-6 ${nextCheckNumberFeedback.tone === 'error' ? 'border-red-300 bg-red-50 text-red-900' : 'border-emerald-300 bg-emerald-50 text-emerald-950'}`}
              >
                {nextCheckNumberFeedback.message}
              </p>
            )}
            <div className="text-sm leading-6 text-gray-600 space-y-1">
              <p>This is the next blank check number the app will use, not the last check number used.</p>
              <p>You can move it forward, or set it back down if it was moved too far by mistake. It must stay higher than every check number this client has already issued, used, voided, or retired.</p>
              {String(settings?.next_check_number ?? '') !== nextCheckNumber.trim() && <p>Saved now: <span className="font-mono font-medium text-gray-900">{settings?.next_check_number}</span></p>}
              <NextNumberSource source={settings?.next_check_number_source} />
            </div>
          </CardContent>
        </Card></>}

        {/* How it works */}
        <Card id="how-check-printing-works" className="scroll-mt-4">
          <div className="p-4 border-b">
            <h2 className="font-semibold text-gray-900">How check printing works</h2>
          </div>
          <CardContent className="p-4">
            <ol className="text-sm text-gray-700 space-y-2 list-decimal list-inside">
              <li>Add your printer here once, under <strong>Your printers</strong>, and print a test page to line it up. If there&apos;s no printer for your paper yet, <strong>Print checks</strong> can set one up with standard alignment.</li>
              <li>Run and commit a payroll. Each check gets its number then.</li>
              <li>Open the pay run and go to its <PayRunChecksTab />.</li>
              <li>Select <strong>Print checks</strong>, check the numbers against your paper (use <strong>Number checks starting from</strong> to fill them in order), and choose <strong>Get checks ready</strong> to save the PDF.</li>
              <li>Load your check paper, open the saved PDF, print it at actual size, and look over the checks.</li>
              <li>After each check is handed over, choose <strong>Record issued</strong> for it on the pay run&apos;s <PayRunChecksTab />.</li>
              <li>If you need another copy, open <strong>Print checks</strong>, choose <strong>Get more checks ready</strong>, select the checks you need, then choose <strong>Get checks ready</strong> to save the new PDF.</li>
              <li>If a check is lost or damaged, choose <strong>Lost check</strong> on it. The old number is kept on record and a new one is used.</li>
              <li>If a check must be cancelled, use <strong>Void</strong> with a written reason.</li>
            </ol>
          </CardContent>
        </Card>

      </div>

      <PdfPreview artifact={checkPreview} onClose={() => setCheckPreview(null)} />

      <Dialog
        open={Boolean(nextCheckNumberConfirm && canManageClientCheckSettings)}
        onOpenChange={(open) => { if (!open) setNextCheckNumberConfirm(null); }}
        returnFocusRef={updateNextCheckNumberRef}
      >
        {nextCheckNumberConfirm && (
          <DialogContent className="w-full sm:max-w-md">
            <DialogHeader>
              <DialogTitle>Change the next check number?</DialogTitle>
              <DialogDescription>{nextCheckNumberConfirm.question}</DialogDescription>
            </DialogHeader>
            <DialogFooter className="gap-2">
              <Button type="button" variant="outline" onClick={() => setNextCheckNumberConfirm(null)}>Cancel</Button>
              <Button type="button" onClick={() => void saveNextCheckNumber(nextCheckNumberConfirm)}>
                Set to {nextCheckNumberConfirm.num}
              </Button>
            </DialogFooter>
          </DialogContent>
        )}
      </Dialog>
    </div>
  );
}

// Where the next check number came from: the highest number any check uses
// (and which check), and the last recorded change to the counter.
function NextNumberSource({ source }: { source?: NextCheckNumberSource }) {
  if (!source) return null;
  const change = source.last_change;
  return (
    <>
      {source.highest_used_check_number && (
        <p>
          Highest check number in use: <span className="font-mono font-medium text-gray-900">#{source.highest_used_check_number}</span>
          {source.highest_used_description ? `, ${source.highest_used_description}` : ''}.{' '}
          {source.highest_used_link && (
            <Link className="font-medium text-primary-800 underline underline-offset-2" to={source.highest_used_link.path}>{source.highest_used_link.label}</Link>
          )}
        </p>
      )}
      {change && (
        <p>
          Last changed {formatGuamDate(change.at)}{change.by ? ` by ${change.by}` : ''}
          {change.before != null && change.after != null ? `, from ${change.before} to ${change.after}` : ''}
          {change.how === 'set_in_check_printing_setup' ? ', in Check printing setup.' : `, while saving a check${change.reason ? ` (${change.reason})` : ''}.`}
        </p>
      )}
    </>
  );
}

// The pay run's tab for checks, named as it shows at every size
// (PayRunWorkspace label and mobileLabel).
function PayRunChecksTab() {
  return <><strong>Paychecks</strong> tab</>;
}
