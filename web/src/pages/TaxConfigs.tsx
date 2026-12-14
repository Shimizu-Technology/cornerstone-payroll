import { formatGuamDate, formatGuamDateTime } from '@/lib/utils';
import { useFeedback } from '@/components/ui/action-feedback';
import { useState, useEffect, useCallback } from 'react';
import { Plus, CheckCircle, History, Edit, Trash2, Copy, Save, X } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Button } from '@/components/ui/button';
import { controlClassName } from '@/components/ui/field-styles';
import { MobileCardActions, MobileField, MobileRecordCard } from '@/components/ui/mobile-record';
import { NumericInput } from '@/components/ui/numeric-input';
import { TaxYearVerification } from '@/components/settings/TaxYearVerification';
import { AnnualRetirementLimitsPanel } from '@/components/settings/AnnualRetirementLimitsPanel';
import {
  taxConfigsApi,
  type TaxConfig,
  type TaxConfigAuditLog,
  type TaxConfigBracket,
  type TaxConfigFilingStatus,
} from '@/services/api';

interface EditableConfig {
  ss_wage_base: number;
  ss_rate: number;
  medicare_rate: number;
  additional_medicare_rate: number;
  additional_medicare_threshold: number;
}

function verificationStatusLabel(config: TaxConfig) {
  if (config.verification_hold_message) return 'Withholding unavailable';
  return config.verification_status === 'verified' ? 'Verified' : 'Draft — payroll blocked';
}

export default function TaxConfigs() {
  const { notify } = useFeedback();
  const [configs, setConfigs] = useState<TaxConfig[]>([]);
  const [selectedConfig, setSelectedConfig] = useState<TaxConfig | null>(null);
  const [previousConfig, setPreviousConfig] = useState<TaxConfig | null>(null);
  const [auditLogs, setAuditLogs] = useState<TaxConfigAuditLog[]>([]);
  const [loading, setLoading] = useState(true);
  const [showCreateModal, setShowCreateModal] = useState(false);
  const [showAuditModal, setShowAuditModal] = useState(false);
  const [newYear, setNewYear] = useState(new Date().getFullYear() + 1);
  const [copyFromYear, setCopyFromYear] = useState<number | null>(null);
  
  // Editing state
  const [isEditingGlobal, setIsEditingGlobal] = useState(false);
  const [editableConfig, setEditableConfig] = useState<EditableConfig | null>(null);
  const [editingFilingStatus, setEditingFilingStatus] = useState<string | null>(null);
  const [editableStandardDeduction, setEditableStandardDeduction] = useState<number>(0);
  const [editingBrackets, setEditingBrackets] = useState<string | null>(null);
  const [editableBrackets, setEditableBrackets] = useState<TaxConfigBracket[]>([]);
  const [saving, setSaving] = useState(false);
  const [creating, setCreating] = useState(false);
  const [deletingId, setDeletingId] = useState<number | null>(null);
  const [activatingId, setActivatingId] = useState<number | null>(null);
  const [loadingDetailId, setLoadingDetailId] = useState<number | null>(null);

  const fetchConfigs = useCallback(async () => {
    try {
      const data = await taxConfigsApi.list();
      setConfigs(data.tax_configs);
    } catch (error) {
      notify({ tone: 'error', message: error instanceof Error ? error.message : 'Failed to fetch tax configs. Check the entered values and try again.' });
    } finally {
      setLoading(false);
    }
  }, [notify]);

  useEffect(() => { void fetchConfigs(); }, [fetchConfigs]);

  const fetchConfigDetails = async (id: number, preserveSelection = false) => {
    if (!preserveSelection) {
      setSelectedConfig(null);
      setIsEditingGlobal(false);
      setEditableConfig(null);
    }
    setLoadingDetailId(id);
    try {
      const data = await taxConfigsApi.get(id);
      setLoadingDetailId((prev) => {
        if (prev === id) { setSelectedConfig(data.tax_config); setPreviousConfig(data.previous_year); }
        return prev;
      });
    } catch (error) {
      notify({ tone: 'error', message: error instanceof Error ? error.message : 'Failed to fetch config details. Check the entered values and try again.' });
      if (preserveSelection) throw error;
    } finally {
      setLoadingDetailId((prev) => (prev === id ? null : prev));
    }
  };

  const fetchAuditLogs = async (id: number) => {
    try {
      const data = await taxConfigsApi.auditLogs(id);
      setAuditLogs(data.audit_logs);
      setShowAuditModal(true);
    } catch (error) {
      notify({ tone: 'error', message: error instanceof Error ? error.message : 'Failed to fetch audit logs. Check the entered values and try again.' });
    }
  };

  const createConfig = async () => {
    setCreating(true);
    try {
      const created = await taxConfigsApi.create({
        tax_year: newYear,
        copy_from_year: copyFromYear ?? undefined,
      });
      setShowCreateModal(false);
      await fetchConfigDetails(created.tax_config.id);
      notify({ tone: 'success', message: 'Draft tax year added. Review and verify before payroll. Retirement limits are configured separately below.' });
      fetchConfigs();
    } catch (error) {
      notify({ tone: 'error', message: error instanceof Error ? error.message : 'Failed to create config. Check the entered values and try again.' });
    } finally {
      setCreating(false);
    }
  };

  const activateConfig = async (id: number) => {
    setActivatingId(id);
    try {
      await taxConfigsApi.activate(id);
      notify({ tone: 'success', message: 'Tax configuration activated.' });
      fetchConfigs();
    } catch (error) {
      notify({ tone: 'error', message: error instanceof Error ? error.message : 'Failed to activate config. Check the entered values and try again.' });
    } finally {
      setActivatingId(null);
    }
  };

  const deleteConfig = async (id: number, year: number) => {
    if (!confirm(`Are you sure you want to delete the ${year} tax configuration?`)) return;
    setDeletingId(id);
    try {
      await taxConfigsApi.delete(id);
      notify({ tone: 'success', message: 'Tax configuration deleted.' });
      fetchConfigs();
      if (selectedConfig?.id === id) {
        setSelectedConfig(null);
      }
    } catch (error) {
      notify({ tone: 'error', message: error instanceof Error ? error.message : 'Failed to delete config. Check the entered values and try again.' });
    } finally {
      setDeletingId(null);
    }
  };

  // Start editing global config settings
  const startEditingGlobal = () => {
    if (!selectedConfig) return;
    setEditableConfig({
      ss_wage_base: selectedConfig.ss_wage_base,
      ss_rate: selectedConfig.ss_rate,
      medicare_rate: selectedConfig.medicare_rate,
      additional_medicare_rate: selectedConfig.additional_medicare_rate,
      additional_medicare_threshold: selectedConfig.additional_medicare_threshold
    });
    setIsEditingGlobal(true);
  };

  // Save global config settings
  const saveGlobalConfig = async () => {
    if (!selectedConfig || !editableConfig) return;
    setSaving(true);
    
    try {
      await taxConfigsApi.update(selectedConfig.id, editableConfig);
      notify({ tone: 'success', message: 'Tax rates saved.' });
      await fetchConfigDetails(selectedConfig.id);
      fetchConfigs();
      setIsEditingGlobal(false);
      setEditableConfig(null);
    } catch (error) {
      notify({ tone: 'error', message: error instanceof Error ? error.message : 'Failed to save config. Check the entered values and try again.' });
    } finally {
      setSaving(false);
    }
  };

  // Start editing filing status standard deduction
  const startEditingFilingStatus = (fs: TaxConfigFilingStatus) => {
    setEditingFilingStatus(fs.filing_status);
    setEditableStandardDeduction(fs.standard_deduction);
  };

  // Save filing status standard deduction
  const saveFilingStatus = async () => {
    if (!selectedConfig || !editingFilingStatus) return;
    setSaving(true);
    
    try {
      await taxConfigsApi.updateFilingStatus(selectedConfig.id, editingFilingStatus, {
        standard_deduction: editableStandardDeduction,
      });
      notify({ tone: 'success', message: 'Filing status deduction saved.' });
      await fetchConfigDetails(selectedConfig.id);
      await fetchConfigs();
      setEditingFilingStatus(null);
    } catch (error) {
      notify({ tone: 'error', message: error instanceof Error ? error.message : 'Failed to save filing status. Check the entered values and try again.' });
    } finally {
      setSaving(false);
    }
  };

  // Start editing brackets
  const startEditingBrackets = (fs: TaxConfigFilingStatus) => {
    if (!fs.brackets) return;
    setEditingBrackets(fs.filing_status);
    setEditableBrackets(fs.brackets.map(b => ({ ...b })));
  };

  // Update a bracket in edit mode
  const updateBracket = (order: number, field: keyof TaxConfigBracket, value: number | null) => {
    setEditableBrackets(prev => 
      prev.map(b => b.bracket_order === order ? { ...b, [field]: value } : b)
    );
  };

  // Save brackets
  const saveBrackets = async () => {
    if (!selectedConfig || !editingBrackets) return;
    setSaving(true);
    
    try {
      await taxConfigsApi.updateBrackets(selectedConfig.id, editingBrackets, {
        brackets: editableBrackets.map(b => ({
          bracket_order: b.bracket_order,
          min_income: b.min_income,
          max_income: b.max_income,
          rate: b.rate,
        })),
      });
      notify({ tone: 'success', message: 'Tax brackets saved.' });
      await fetchConfigDetails(selectedConfig.id);
      await fetchConfigs();
      setEditingBrackets(null);
      setEditableBrackets([]);
    } catch (error) {
      notify({ tone: 'error', message: error instanceof Error ? error.message : 'Failed to save brackets. Check the entered values and try again.' });
    } finally {
      setSaving(false);
    }
  };

  const formatCurrency = (amount: number) => {
    return new Intl.NumberFormat('en-US', {
      style: 'currency',
      currency: 'USD',
      minimumFractionDigits: 0,
      maximumFractionDigits: 0
    }).format(amount);
  };

  const formatPercent = (rate: number) => {
    return `${(rate * 100).toFixed(2)}%`;
  };

  const formatFilingStatus = (status: string) => {
    return status.split('_').map(word => 
      word.charAt(0).toUpperCase() + word.slice(1)
    ).join(' ');
  };

  const canEditGlobal = selectedConfig && (selectedConfig.tax_year <= 2026 ||
    (selectedConfig.verification_status === 'draft' && !selectedConfig.withholding_source));

  if (loading) {
    return (
      <div className="flex items-center justify-center h-64">
        <div className="animate-spin rounded-full h-8 w-8 border-b-2 border-indigo-600"></div>
      </div>
    );
  }

  return (
    <div>
      <Header
        title="Tax rates & tables"
        organizationWide
        description="Manage annual tax rates, brackets, deductions, and retirement limits"
        actions={
          <Button onClick={() => setShowCreateModal(true)}>
            <Plus className="h-4 w-4 mr-2" />
            Add tax year
          </Button>
        }
      />

      <div className="space-y-6 p-4 sm:p-6 lg:p-8">
      <AnnualRetirementLimitsPanel />

      {/* Tax years List */}
      <div className="space-y-3 sm:hidden">
        {configs.map((config) => (
          <MobileRecordCard
            key={config.id}
            tone={selectedConfig?.id === config.id ? 'primary' : 'default'}
          >
            <div className="flex items-start justify-between gap-3">
              <div>
                <p className="text-lg font-semibold text-neutral-950">{config.tax_year}</p>
                <p className="text-sm text-neutral-600">Updated {formatGuamDate(config.updated_at)}</p>
              </div>
              {config.is_active ? (
                <span className="rounded-full bg-green-100 px-2.5 py-1 text-xs font-semibold text-green-800">Active</span>
              ) : (
                <span className="rounded-full bg-neutral-100 px-2.5 py-1 text-xs font-semibold text-neutral-700">Inactive</span>
              )}
            </div>
            <div className="mt-4 grid grid-cols-2 gap-3">
              <MobileField label="SS wage base" value={formatCurrency(config.ss_wage_base)} />
              <MobileField label="Verification" value={verificationStatusLabel(config)} />
            </div>
            <MobileCardActions>
              <Button size="sm" variant="outline" onClick={() => fetchConfigDetails(config.id)}>
                View details
              </Button>
              {!config.is_active && (
                <Button size="sm" variant="outline" onClick={() => activateConfig(config.id)} disabled={activatingId === config.id}>
                  Activate
                </Button>
              )}
              <Button size="sm" variant="outline" onClick={() => fetchAuditLogs(config.id)}>
                <History className="mr-1 h-4 w-4" />
                History
              </Button>
              {!config.is_active && !config.withholding_source && (config.tax_year <= 2026 || config.verification_status === 'draft') && (
                <Button size="sm" variant="ghost" className="text-danger-700" onClick={() => deleteConfig(config.id, config.tax_year)} disabled={deletingId === config.id}>
                  Delete
                </Button>
              )}
            </MobileCardActions>
          </MobileRecordCard>
        ))}
      </div>
      <div className="hidden overflow-x-auto rounded-lg bg-white shadow sm:block">
        <table className="min-w-full divide-y divide-neutral-200">
          <thead className="bg-neutral-50">
            <tr>
              <th className="px-6 py-3 text-left text-xs font-medium text-neutral-600">
                Tax year
              </th>
              <th className="px-6 py-3 text-left text-xs font-medium text-neutral-600">
                SS wage base
              </th>
              <th className="px-6 py-3 text-left text-xs font-medium text-neutral-600">
                Status
              </th>
              <th className="px-6 py-3 text-left text-xs font-medium text-neutral-600">
                Last updated
              </th>
              <th className="px-6 py-3 text-right text-xs font-medium text-neutral-600">
                Actions
              </th>
            </tr>
          </thead>
          <tbody className="bg-white divide-y divide-neutral-200">
            {configs.map((config) => (
              <tr
                key={config.id}
                className={`hover:bg-neutral-50 cursor-pointer ${
                  selectedConfig?.id === config.id ? 'bg-indigo-50' : ''
                }`}
                onClick={() => fetchConfigDetails(config.id)}
              >
                <td className="px-6 py-4 whitespace-nowrap">
                  <div className="flex items-center">
                    <span className="text-lg font-semibold text-neutral-900">
                      {config.tax_year}
                    </span>
                    {config.is_active && (
                      <CheckCircle className="ml-2 h-5 w-5 text-green-500" />
                    )}
                  </div>
                </td>
                <td className="px-6 py-4 whitespace-nowrap text-sm text-neutral-900">
                  {formatCurrency(config.ss_wage_base)}
                </td>
                <td className="px-6 py-4 whitespace-nowrap">
                  <p className="text-sm font-medium">{verificationStatusLabel(config)}</p>
                  {config.is_active ? (
                    <span className="inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium bg-green-100 text-green-800">
                      Active
                    </span>
                  ) : (
                    <span className="inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium bg-neutral-100 text-neutral-800">
                      Inactive
                    </span>
                  )}
                </td>
                <td className="px-6 py-4 whitespace-nowrap text-sm text-neutral-600">
                  {formatGuamDate(config.updated_at)}
                </td>
                <td className="px-6 py-4 whitespace-nowrap text-right text-sm font-medium">
                  <div className="flex justify-end space-x-2" onClick={(e) => e.stopPropagation()}>
                    {!config.is_active && (
                      <button
                        onClick={() => activateConfig(config.id)}
                        className="text-success-800 hover:text-green-900"
                        aria-label="Activate" title="Activate"
                        disabled={activatingId === config.id}
                      >
                        {activatingId === config.id ? (
                          <div className="h-5 w-5 animate-spin rounded-full border-2 border-green-300 border-t-green-600" />
                        ) : (
                          <CheckCircle className="h-5 w-5" />
                        )}
                      </button>
                    )}
                    <button
                      onClick={() => fetchAuditLogs(config.id)}
                      className="text-neutral-600 hover:text-neutral-900"
                      aria-label="View History" title="View History"
                    >
                      <History className="h-5 w-5" />
                    </button>
                    {!config.is_active && !config.withholding_source && (config.tax_year <= 2026 || config.verification_status === 'draft') && (
                      <button
                        onClick={() => deleteConfig(config.id, config.tax_year)}
                        className="text-red-600 hover:text-red-900"
                        aria-label="Delete" title="Delete"
                        disabled={deletingId === config.id}
                      >
                        {deletingId === config.id ? (
                          <div className="h-5 w-5 animate-spin rounded-full border-2 border-red-300 border-t-red-600" />
                        ) : (
                          <Trash2 className="h-5 w-5" />
                        )}
                      </button>
                    )}
                  </div>
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>

      {/* Selected Config Details */}
      {loadingDetailId && !selectedConfig && (
        <div className="bg-white shadow rounded-lg p-6 flex items-center justify-center py-12">
          <div className="text-center">
            <div className="animate-spin rounded-full h-6 w-6 border-b-2 border-indigo-600 mx-auto" />
            <p className="mt-2 text-sm text-neutral-600">Loading configuration...</p>
          </div>
        </div>
      )}
      {selectedConfig && (
        <div className="bg-white shadow rounded-lg p-6">
          <div className="flex justify-between items-start mb-6">
            <h2 className="text-xl font-bold text-neutral-900">
              {selectedConfig.tax_year} Configuration
              {loadingDetailId && <span className="ml-2 inline-block w-4 h-4 animate-spin rounded-full border-2 border-indigo-300 border-t-indigo-600 align-middle" />}
            </h2>
            <button
              aria-label="Close tax configuration"
              onClick={() => setSelectedConfig(null)}
              className="text-neutral-600 hover:text-neutral-900"
            >
              ✕
            </button>
          </div>

          <TaxYearVerification key={selectedConfig.id} config={selectedConfig} previous={previousConfig} onReload={() => fetchConfigDetails(selectedConfig.id, true)} onSaved={async () => { await fetchConfigDetails(selectedConfig.id); await fetchConfigs(); }} />
          {/* Global Settings */}
          <div className="mb-8 p-4 bg-neutral-50 rounded-lg">
            <div className="flex justify-between items-center mb-4">
              <h3 className="text-sm font-medium text-neutral-700">Tax Rates & Thresholds</h3>
              {canEditGlobal && (!isEditingGlobal ? (
                <button
                  onClick={startEditingGlobal}
                  className="inline-flex items-center text-sm text-indigo-600 hover:text-indigo-800"
                >
                  <Edit className="h-4 w-4 mr-1" />
                  Edit
                </button>
              ) : (
                <div className="flex space-x-2">
                  <button
                    onClick={() => { setIsEditingGlobal(false); setEditableConfig(null); }}
                    className="inline-flex items-center text-sm text-neutral-600 hover:text-neutral-800"
                    disabled={saving}
                  >
                    <X className="h-4 w-4 mr-1" />
                    Cancel
                  </button>
                  <button
                    onClick={saveGlobalConfig}
                    className="inline-flex items-center text-sm text-success-800 hover:text-success-900"
                    disabled={saving}
                  >
                    <Save className="h-4 w-4 mr-1" />
                    {saving ? 'Saving...' : 'Save'}
                  </button>
                </div>
              ))}
            </div>
            
            <div className="grid gap-4 sm:grid-cols-2 md:grid-cols-5">
              <div>
                <label htmlFor="tax-ss_wage_base" className="block text-xs font-medium text-neutral-600">
                  SS wage base
                </label>
                {canEditGlobal && isEditingGlobal && editableConfig ? (
                  <NumericInput
                    id="tax-ss_wage_base"
                    value={editableConfig.ss_wage_base}
                    onValueChange={(value) => setEditableConfig({ ...editableConfig, ss_wage_base: value ?? 0 })}
                    fixedDecimalsOnBlur={2}
                    className="mt-1"
                  />
                ) : (
                  <p className="mt-1 text-lg font-semibold text-neutral-900">
                    {formatCurrency(selectedConfig.ss_wage_base)}
                  </p>
                )}
              </div>
              <div>
                <label htmlFor="tax-ss_rate" className="block text-xs font-medium text-neutral-600">
                  SS rate
                </label>
                {canEditGlobal && isEditingGlobal && editableConfig ? (
                  <NumericInput
                    id="tax-ss_rate"
                    value={editableConfig.ss_rate}
                    onValueChange={(value) => setEditableConfig({ ...editableConfig, ss_rate: value ?? 0 })}
                    fixedDecimalsOnBlur={3}
                    className="mt-1"
                  />
                ) : (
                  <p className="mt-1 text-lg font-semibold text-neutral-900">
                    {formatPercent(selectedConfig.ss_rate)}
                  </p>
                )}
              </div>
              <div>
                <label htmlFor="tax-medicare_rate" className="block text-xs font-medium text-neutral-600">
                  Medicare rate
                </label>
                {canEditGlobal && isEditingGlobal && editableConfig ? (
                  <NumericInput
                    id="tax-medicare_rate"
                    value={editableConfig.medicare_rate}
                    onValueChange={(value) => setEditableConfig({ ...editableConfig, medicare_rate: value ?? 0 })}
                    fixedDecimalsOnBlur={3}
                    className="mt-1"
                  />
                ) : (
                  <p className="mt-1 text-lg font-semibold text-neutral-900">
                    {formatPercent(selectedConfig.medicare_rate)}
                  </p>
                )}
              </div>
              <div>
                <label htmlFor="tax-additional_medicare_rate" className="block text-xs font-medium text-neutral-600">
                  Add'l Medicare rate
                </label>
                {canEditGlobal && isEditingGlobal && editableConfig ? (
                  <NumericInput
                    id="tax-additional_medicare_rate"
                    value={editableConfig.additional_medicare_rate}
                    onValueChange={(value) => setEditableConfig({ ...editableConfig, additional_medicare_rate: value ?? 0 })}
                    fixedDecimalsOnBlur={3}
                    className="mt-1"
                  />
                ) : (
                  <p className="mt-1 text-lg font-semibold text-neutral-900">
                    {formatPercent(selectedConfig.additional_medicare_rate)}
                  </p>
                )}
              </div>
              <div>
                <label htmlFor="tax-additional_medicare_threshold" className="block text-xs font-medium text-neutral-600">
                  Add'l Medicare threshold
                </label>
                {canEditGlobal && isEditingGlobal && editableConfig ? (
                  <NumericInput
                    id="tax-additional_medicare_threshold"
                    value={editableConfig.additional_medicare_threshold}
                    onValueChange={(value) => setEditableConfig({ ...editableConfig, additional_medicare_threshold: value ?? 0 })}
                    fixedDecimalsOnBlur={2}
                    className="mt-1"
                  />
                ) : (
                  <p className="mt-1 text-lg font-semibold text-neutral-900">
                    {formatCurrency(selectedConfig.additional_medicare_threshold)}
                  </p>
                )}
              </div>
            </div>
          </div>

          {/* Legacy filing status editor */}
          {selectedConfig.tax_year <= 2026 && <div className="space-y-6">
            {selectedConfig.filing_statuses.map((fs) => (
              <div key={fs.id} className="border rounded-lg p-4">
                <div className="flex justify-between items-center mb-4">
                  <h3 className="text-lg font-medium text-neutral-900">
                    {formatFilingStatus(fs.filing_status)}
                  </h3>
                  <div className="flex items-center space-x-4">
                    {editingFilingStatus === fs.filing_status ? (
                      <div className="flex items-center space-x-2">
                        <label htmlFor={`standard-deduction-${fs.id}`} className="text-xs font-medium text-neutral-600">Standard deduction ($)</label>
                        <NumericInput
                          id={`standard-deduction-${fs.id}`}
                          value={editableStandardDeduction}
                          onValueChange={(value) => setEditableStandardDeduction(value ?? 0)}
                          fixedDecimalsOnBlur={2}
                          className="w-32"
                        />
                        <button
                          aria-label={`Cancel ${formatFilingStatus(fs.filing_status)} deduction edit`}
                          onClick={() => setEditingFilingStatus(null)}
                          className="text-neutral-600 hover:text-neutral-800"
                          disabled={saving}
                        >
                          <X className="h-4 w-4" />
                        </button>
                        <button
                          aria-label={`Save ${formatFilingStatus(fs.filing_status)} deduction`}
                          onClick={saveFilingStatus}
                          className="text-success-800 hover:text-success-900"
                          disabled={saving}
                        >
                          <Save className="h-4 w-4" />
                        </button>
                      </div>
                    ) : (
                      <div className="flex items-center space-x-2">
                        <span className="text-sm text-neutral-600">
                          Standard Deduction: <span className="font-semibold text-neutral-900">{formatCurrency(fs.standard_deduction)}</span>
                        </span>
                        <button
                          onClick={() => startEditingFilingStatus(fs)}
                          className="text-indigo-600 hover:text-indigo-800"
                          title="Edit Standard Deduction"
                        >
                          <Edit className="h-4 w-4" />
                        </button>
                      </div>
                    )}
                  </div>
                </div>

                {fs.brackets && editingBrackets !== fs.filing_status && (
                  <>
                    <div className="flex justify-between items-center mb-2">
                      <span className="text-sm text-neutral-600">Tax Brackets</span>
                      <button
                        onClick={() => startEditingBrackets(fs)}
                        className="inline-flex items-center text-sm text-indigo-600 hover:text-indigo-800"
                      >
                        <Edit className="h-4 w-4 mr-1" />
                        Edit Brackets
                      </button>
                    </div>
                    <div className="overflow-x-auto">
                    <table className="min-w-full">
                      <thead>
                        <tr className="text-xs font-medium text-neutral-600">
                          <th className="text-left py-2">Rate</th>
                          <th className="text-right py-2">Min Income</th>
                          <th className="text-right py-2">Max Income</th>
                          <th className="text-right py-2">Biweekly Min</th>
                          <th className="text-right py-2">Biweekly Max</th>
                        </tr>
                      </thead>
                      <tbody className="divide-y divide-neutral-100">
                        {fs.brackets.map((bracket) => (
                          <tr key={bracket.id} className="text-sm">
                            <td className="py-2 font-medium text-indigo-600">
                              {bracket.rate_percent}%
                            </td>
                            <td className="py-2 text-right text-neutral-900">
                              {formatCurrency(bracket.min_income)}
                            </td>
                            <td className="py-2 text-right text-neutral-900">
                              {bracket.max_income ? formatCurrency(bracket.max_income) : '∞'}
                            </td>
                            <td className="py-2 text-right text-neutral-600">
                              {formatCurrency(bracket.min_income / 26)}
                            </td>
                            <td className="py-2 text-right text-neutral-600">
                              {bracket.max_income ? formatCurrency(bracket.max_income / 26) : '∞'}
                            </td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                    </div>
                  </>
                )}

                {/* Editable Brackets */}
                {editingBrackets === fs.filing_status && (
                  <>
                    <div className="flex justify-between items-center mb-2">
                      <span className="text-sm text-neutral-600">Tax Brackets (Editing)</span>
                      <div className="flex space-x-2">
                        <button
                          onClick={() => { setEditingBrackets(null); setEditableBrackets([]); }}
                          className="inline-flex items-center text-sm text-neutral-600 hover:text-neutral-800"
                          disabled={saving}
                        >
                          <X className="h-4 w-4 mr-1" />
                          Cancel
                        </button>
                        <button
                          onClick={saveBrackets}
                          className="inline-flex items-center text-sm text-success-800 hover:text-success-900"
                          disabled={saving}
                        >
                          <Save className="h-4 w-4 mr-1" />
                          {saving ? 'Saving...' : 'Save Brackets'}
                        </button>
                      </div>
                    </div>
                    <div className="overflow-x-auto">
                    <table className="min-w-full">
                      <thead>
                        <tr className="text-xs font-medium text-neutral-600">
                          <th className="text-left py-2">Rate</th>
                          <th className="text-right py-2">Min Income</th>
                          <th className="text-right py-2">Max Income</th>
                        </tr>
                      </thead>
                      <tbody className="divide-y divide-neutral-100">
                        {editableBrackets.map((bracket) => (
                          <tr key={bracket.bracket_order} className="text-sm">
                            <td className="py-2">
                              <NumericInput
                                aria-label={`${formatFilingStatus(fs.filing_status)} bracket ${bracket.bracket_order} rate (%)`}
                                value={bracket.rate * 100}
                                onValueChange={(value) => updateBracket(bracket.bracket_order, 'rate', (value ?? 0) / 100)}
                                fixedDecimalsOnBlur={1}
                                className="w-20"
                              />
                              <span className="ml-1 text-neutral-600">%</span>
                            </td>
                            <td className="py-2 text-right">
                              <NumericInput
                                aria-label={`${formatFilingStatus(fs.filing_status)} bracket ${bracket.bracket_order} minimum income`}
                                value={bracket.min_income}
                                onValueChange={(value) => updateBracket(bracket.bracket_order, 'min_income', value ?? 0)}
                                fixedDecimalsOnBlur={2}
                                className="w-32 text-right"
                              />
                            </td>
                            <td className="py-2 text-right">
                              <NumericInput
                                aria-label={`${formatFilingStatus(fs.filing_status)} bracket ${bracket.bracket_order} maximum income`}
                                value={bracket.max_income}
                                emptyValue={null}
                                placeholder="∞"
                                onValueChange={(value) => updateBracket(bracket.bracket_order, 'max_income', value)}
                                fixedDecimalsOnBlur={2}
                                className="w-32 text-right"
                              />
                            </td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                    </div>
                    <p className="mt-2 text-xs text-neutral-600">
                      Leave "Max Income" empty for the top bracket (no upper limit).
                    </p>
                  </>
                )}
              </div>
            ))}
          </div>}
        </div>
      )}

      </div>

      {/* Create Modal */}
      {showCreateModal && (
        <div data-scroll-lock className="fixed inset-0 bg-black bg-opacity-50 flex items-center justify-center z-50">
          <div role="dialog" aria-modal="true" aria-labelledby="tax-config-create-title" className="bg-white rounded-lg p-6 w-full max-w-md">
            <h3 id="tax-config-create-title" className="text-lg font-medium text-neutral-900 mb-4">
              Create New Tax year
            </h3>
            
            <div className="space-y-4">
              <div>
                <label htmlFor="new-tax-year" className="block text-xs font-medium text-neutral-600">
                  Tax year
                </label>
                <NumericInput
                  id="new-tax-year"
                  value={newYear}
                  onValueChange={(value) => setNewYear(Math.round(value ?? new Date().getFullYear() + 1))}
                  fixedDecimalsOnBlur={0}
                  inputMode="numeric"
                  className="mt-1"
                />
              </div>

              <div>
                <label htmlFor="copy-tax-year" className="block text-xs font-medium text-neutral-600">
                  Copy from (optional)
                </label>
                <select
                  id="copy-tax-year"
                  value={copyFromYear || ''}
                  onChange={(e) => setCopyFromYear(e.target.value ? parseInt(e.target.value) : null)}
                  className={controlClassName('mt-1')}
                >
                  <option value="">Start from scratch</option>
                  {configs.map((c) => (
                    <option key={c.id} value={c.tax_year}>
                      Copy from {c.tax_year}
                    </option>
                  ))}
                </select>
                <p className="mt-1 text-xs text-neutral-600">
                  Copying will duplicate all brackets and settings, then you can update the values.
                </p>
              </div>
            </div>

            <div className="mt-6 flex justify-end space-x-3">
              <button
                onClick={() => setShowCreateModal(false)}
                className="px-4 py-2 text-sm font-medium text-neutral-700 bg-white border border-neutral-300 rounded-md hover:bg-neutral-50"
                disabled={creating}
              >
                Cancel
              </button>
              <button
                onClick={createConfig}
                className="px-4 py-2 text-sm font-medium text-white bg-indigo-600 rounded-md hover:bg-indigo-700 disabled:opacity-50"
                disabled={creating}
              >
                {creating ? (
                  <>
                    <div className="h-4 w-4 inline-block animate-spin rounded-full border-2 border-white/30 border-t-white mr-2 align-middle" />
                    Creating...
                  </>
                ) : (
                  <>
                    <Copy className="h-4 w-4 inline mr-2" />
                    Create
                  </>
                )}
              </button>
            </div>
          </div>
        </div>
      )}

      {/* Audit Log Modal */}
      {showAuditModal && (
        <div data-scroll-lock className="fixed inset-0 bg-black bg-opacity-50 flex items-center justify-center z-50">
          <div role="dialog" aria-modal="true" aria-labelledby="tax-config-history-title" className="bg-white rounded-lg p-6 w-full max-w-2xl max-h-[80dvh] overflow-auto">
            <div className="flex justify-between items-center mb-4">
              <h3 id="tax-config-history-title" className="text-lg font-medium text-neutral-900">
                Change History
              </h3>
              <button
                aria-label="Close tax configuration history"
                onClick={() => setShowAuditModal(false)}
                className="text-neutral-600 hover:text-neutral-900"
              >
                ✕
              </button>
            </div>
            
            {auditLogs.length === 0 ? (
              <p className="text-neutral-600 text-center py-8">No changes recorded yet.</p>
            ) : (
              <div className="space-y-3">
                {auditLogs.map((log) => (
                  <div key={log.id} className="border-l-4 border-indigo-500 pl-4 py-2">
                    <div className="flex justify-between text-sm">
                      <span className="font-medium text-neutral-900 capitalize">
                        {log.action}
                        {log.field_name && `: ${log.field_name}`}
                      </span>
                      <span className="text-neutral-600">
                        {formatGuamDateTime(log.created_at)}
                      </span>
                    </div>
                    {log.old_value && (
                      <p className="text-sm text-neutral-600">
                        Changed from <span className="text-red-600">{log.old_value}</span> to{' '}
                        <span className="text-success-800">{log.new_value}</span>
                      </p>
                    )}
                    {!log.old_value && log.new_value && (
                      <p className="text-sm text-neutral-600">{log.new_value}</p>
                    )}
                  </div>
                ))}
              </div>
            )}
          </div>
        </div>
      )}
    </div>
  );
}
