# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Payroll source seal RLS isolation (p2.10)", :rls, type: :model do
  include EnforcedRlsHelpers
  include PayrollSourceFreshnessFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization, slug: "seal-rls-org-a-#{SecureRandom.hex(4)}") }
  let!(:org_b) { create(:organization, slug: "seal-rls-org-b-#{SecureRandom.hex(4)}") }
  let!(:company_a) { native_company!(organization: org_a) }
  let!(:company_b) { create(:company, organization: org_b, name: "Seal RLS Live B") }
  let!(:admin_a) { create(:user, role: :admin, organization: org_a, company: company_a, name: "Admin A") }
  let!(:employee_a) { native_employee!(company_a) }
  let!(:verification_tables) { ensure_verified_test_tax_years(2026) }

  before do
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 11, 18, 9)
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  it "registers every table as a direct company-protected table with the append-only guards" do
    %w[payroll_source_seals payroll_late_correction_dispositions payroll_late_correction_deliveries].each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
    expect(DatabaseIntegrity.snapshot_sql).to include("payroll_source_seals_append_only", "payroll_late_correction_dispositions_append_only",
      "payroll_late_correction_deliveries_append_only", "payroll_late_correction_deliveries_no_truncate")
  end

  it "isolates seals and late-correction plans by company and refuses a cross-company seal" do
    activation = native_activation!(company_a, admin_a)
    subject_row = clock_subject!(company_a, employee_a)
    native_shift!(company: company_a, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 5))
    period = calculated_native_period!(company: company_a, employee: employee_a, actor: admin_a)

    ids = TenantScope.with_company(company_a.id) do
      lifecycle(period, admin_a).approve!
      native_shift!(company: company_a, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 12))
      service = PayrollSourceFreshness.new(period.reload)
      disposition = service.record_disposition!(actor: admin_a,
        expected_source_digest: service.status_payload.fetch("expected_source_digest"), paying_path: "next_regular_payroll",
        deliver_by: "2026-12-04", reason: "Pay the late shift on the next regular payroll")
      target = create(:pay_period, company: company_a, start_date: Date.new(2026, 11, 18), end_date: Date.new(2026, 12, 1),
        pay_date: Date.new(2026, 12, 4), status: "draft")
      delivery = PayrollSourceFreshness.new(period.reload).link_delivery!(actor: admin_a, disposition_id: disposition.id,
        target_pay_period_id: target.id)
      { seal: disposition.payroll_source_seal_id, disposition: disposition.id, delivery: delivery.id }
    end

    TenantScope.with_company(company_b.id) do
      expect(PayrollSourceSeal.count).to eq(0)
      expect(PayrollLateCorrectionDisposition.count).to eq(0)
      expect(PayrollLateCorrectionDelivery.count).to eq(0)
      expect(PayrollSourceSeal.find_by(id: ids[:seal])).to be_nil
    end

    TenantScope.with_company(company_a.id) do
      expect(PayrollSourceSeal.count).to eq(1)
      expect(PayrollLateCorrectionDisposition.count).to eq(1)
      expect(PayrollLateCorrectionDelivery.count).to eq(1)
      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("UPDATE payroll_late_correction_dispositions SET reason = 'tampered with' WHERE id = #{ids[:disposition]}")
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
    end

    seal_row = TenantScope.with_company(company_a.id) { PayrollSourceSeal.find(ids[:seal]) }
    expect {
      TenantScope.with_company(company_b.id) do
        PayrollSourceSeal.transaction(requires_new: true) do
          PayrollSourceSeal.insert_all!([ seal_row.attributes.except("id").merge("company_id" => company_b.id) ])
        end
      end
    }.to raise_error(ActiveRecord::StatementInvalid, /fk_payroll_source_seals_pay_period|row-level security/)
  end

  # W-F PR 2: a release confirmation lives in the same table, so it inherits
  # company isolation, the append-only trigger and the composite foreign key.
  it "isolates a release confirmation, keeps it append-only, and refuses it for another company's payroll" do
    expect(DatabaseIntegrity.snapshot_sql).to include("payroll_source_seals_confirmation_guard",
      "guard_payroll_source_release_confirmation")
    period = calculated_native_period!(company: company_a, employee: employee_a, actor: admin_a)
    TenantScope.with_company(company_a.id) do
      lifecycle(period, admin_a).approve!
      lifecycle(period.reload, admin_a).commit!
    end
    activation = native_activation!(company_a, admin_a)
    native_shift!(company: company_a, subject: clock_subject!(company_a, employee_a), activation: activation,
      work_date: Date.new(2026, 11, 10))

    previous = ENV.fetch("PAYROLL_SOURCE_HOLD_RULE", nil)
    ENV["PAYROLL_SOURCE_HOLD_RULE"] = "on"
    seal = begin
      TenantScope.with_company(company_a.id) do
        service = PayrollSourceFreshness.new(period.reload)
        service.confirm_release!(actor: create(:user, role: :org_admin, organization: org_a, company: company_a, name: "Org Admin A"),
          expected_source_digest: service.status_payload.fetch("expected_source_digest"),
          decisions: [ { "employee_id" => employee_a.id, "decision" => "already_paid" } ],
          reason: "Checked the timesheets against the paid hours", idempotency_key: "rls-confirm-1").first
      end
    ensure
      previous.nil? ? ENV.delete("PAYROLL_SOURCE_HOLD_RULE") : ENV["PAYROLL_SOURCE_HOLD_RULE"] = previous
    end

    TenantScope.with_company(company_b.id) do
      expect(PayrollSourceSeal.where(stage: "release_confirmation").count).to eq(0)
      expect(PayrollSourceSeal.find_by(id: seal.id)).to be_nil
    end
    TenantScope.with_company(company_a.id) do
      expect(PayrollSourceSeal.find(seal.id)).to be_release_confirmation
      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("UPDATE payroll_source_seals SET confirmation_reason = 'tampered with this' WHERE id = #{seal.id}")
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
    end

    row = TenantScope.with_company(company_a.id) { PayrollSourceSeal.find(seal.id) }
    expect {
      TenantScope.with_company(company_b.id) do
        PayrollSourceSeal.transaction(requires_new: true) do
          PayrollSourceSeal.insert_all!([ row.attributes.except("id").merge("company_id" => company_b.id,
            "idempotency_key" => "rls-confirm-2") ])
        end
      end
    }.to raise_error(ActiveRecord::StatementInvalid, /fk_payroll_source_seals_pay_period|row-level security|committed payroll/)
  end
end
