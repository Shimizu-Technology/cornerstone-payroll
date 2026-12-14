# frozen_string_literal: true

require "rails_helper"

RSpec.describe CertifiedPayroll::Rules do
  # Databases built from schema.rb get the version 1 rows from the seed file.
  before { load Rails.root.join("db/seeds/certified_payroll_rule_sets.rb") }

  let(:v1) { CertifiedPayrollRuleSet.find_by!(regime_key: "federal_dbra", version: 1) }

  def add_version(version:, effective_from:, effective_to: nil, **param_changes)
    CertifiedPayrollRuleSet.create!(
      regime_key: "federal_dbra", version: version, effective_from: effective_from, effective_to: effective_to,
      params: v1.params.merge(param_changes.stringify_keys), source_citations: v1.source_citations,
      review_refs: v1.review_refs, approved_at: Time.current
    )
  end

  let(:append_only) { /certified_payroll_rule_sets are append-only; add a new version instead/ }
  let(:approver) { create(:user) }

  def statement_error(message, &block)
    expect { ApplicationRecord.transaction(requires_new: true, &block) }.to raise_error(ActiveRecord::StatementInvalid, message)
  end

  it "returns the version in effect on a date as an immutable value" do
    rules = described_class.for(:govguam_5gca_5801, on: Date.new(2026, 12, 7))
    expect(rules).to have_attributes(regime_key: "govguam_5gca_5801", version: 1, effective_from: Date.new(2026, 1, 1))
    expect(rules[:requires_weekly_pay]).to be(false)
    expect(rules[:excess_cash_offsets_fringe_allowed]).to be(false)
    expect(rules[:paid_holidays_per_year]).to eq(10)
    expect(rules.decimal(:ot_multiplier)).to eq(BigDecimal("1.5"))
    expect(rules.decimal(:liquidated_damages_per_day)).to be_nil
    expect(rules).to be_frozen
    expect(rules.params).to be_frozen
    expect(rules.params.values).to all(be_frozen)
    expect { rules[:ot_multiplier] << "0" }.to raise_error(FrozenError)
    expect { rules[:minimum_wage] }.to raise_error(KeyError)
  end

  it "picks the version whose range covers the date once a version is closed and replaced" do
    v1.update!(effective_to: Date.new(2027, 1, 14))
    v2 = add_version(version: 2, effective_from: Date.new(2027, 1, 15), liquidated_damages_per_day: "34.00")

    expect(described_class.for("federal_dbra", on: Date.new(2027, 1, 14))).to have_attributes(version: 1, rule_set_id: v1.id)
    later = described_class.for("federal_dbra", on: Time.zone.parse("2027-01-15 08:00"))
    expect(later).to have_attributes(version: 2, rule_set_id: v2.id)
    expect(later.decimal(:liquidated_damages_per_day)).to eq(BigDecimal("34"))
  end

  it "raises instead of guessing when no version is in effect, and refuses unknown regimes" do
    expect { described_class.for("federal_dbra", on: Date.new(2025, 12, 31)) }
      .to raise_error(described_class::NotFound, "No federal_dbra rule set is in effect on 2025-12-31")
    expect { described_class.for("federal_sca", on: Date.new(2026, 6, 1)) }.to raise_error(ArgumentError)
  end

  it "rejects overlapping ranges for one regime in the database" do
    statement_error(/certified_payroll_rule_sets_no_overlap/) { add_version(version: 2, effective_from: Date.new(2027, 1, 1)) }
    v1.update!(effective_to: Date.new(2026, 12, 31))
    statement_error(/certified_payroll_rule_sets_no_overlap/) { add_version(version: 2, effective_from: Date.new(2026, 12, 31)) }
    expect(add_version(version: 2, effective_from: Date.new(2027, 1, 1))).to be_persisted
  end

  it "is append-only: params, citations and dates can't change, rows can't be deleted, and a version closes once" do
    changed_params = v1.params.merge("liquidated_damages_per_day" => "34.00")
    approver
    statement_error(append_only) { v1.update_columns(params: changed_params) }
    statement_error(append_only) { v1.update_columns(source_citations: v1.source_citations.merge("ot_multiplier" => "changed")) }
    statement_error(append_only) { v1.update_columns(effective_from: Date.new(2025, 1, 1)) }
    statement_error(append_only) { v1.update_columns(approved_by_id: approver.id) }
    statement_error(append_only) { v1.update_columns(approved_by_id: approver.id, effective_to: Date.new(2027, 1, 14)) }
    statement_error(append_only) { v1.update_columns(params: changed_params, effective_to: Date.new(2027, 1, 14)) }
    statement_error(append_only) { CertifiedPayrollRuleSet.where(id: v1.id).delete_all }
    statement_error(append_only) { ApplicationRecord.connection.execute("TRUNCATE certified_payroll_rule_sets") }

    # A refused update_columns leaves its values in memory, so start from the stored row.
    v1.reload.update!(effective_to: Date.new(2027, 1, 14))
    statement_error(append_only) { v1.update_columns(effective_to: Date.new(2027, 6, 30)) }
    statement_error(append_only) { v1.reload.update_columns(effective_to: nil) }
    expect(v1.reload.effective_to).to eq(Date.new(2027, 1, 14))
  end

  it "is classified as global reference data" do
    expect(RlsTables::RLS_GLOBAL_TABLES).to include("certified_payroll_rule_sets")
    expect(RlsTables::PROTECTED_TABLES).not_to include("certified_payroll_rule_sets")
  end
end
