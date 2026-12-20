# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Check catch-up isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }

  it "isolates reads and writes under the runtime role and rejects foreign check, preview and payroll keys" do
    first, other, preview, record, foreign_check, foreign_preview, foreign_period = TenantScope.as_system(reason: "Fixtures") do
      first = create(:company)
      other = create(:company)
      actor = create(:user, :admin, company: first)
      check = create(:non_employee_check, company: first)
      preview = CheckCatchUpPreview.create!(company: first, created_by: actor, rows: [], cutoff: PayrollBusinessClock.today)
      record = CheckCatchUp.create!(company: first, preview:, non_employee_check: check, recorded_by: actor,
        confirmed_by: "staff", note: "Reviewed", assumed_date: preview.cutoff, recorded_digest: "snapshot")
      [ first, other, preview, record, create(:non_employee_check, company: other),
        CheckCatchUpPreview.create!(company: other, created_by: create(:user, company: other), rows: [], cutoff: preview.cutoff),
        create(:pay_period, company: other) ]
    end
    enforce_as_runtime_role!

    TenantScope.with_company(first.id) do
      expect(CheckCatchUpPreview.ids).to eq([ preview.id ])
      expect(CheckCatchUp.ids).to eq([ record.id ])
      { non_employee_check_id: foreign_check.id, preview_id: foreign_preview.id, pay_period_id: foreign_period.id }.each do |key, value|
        expect do
          ApplicationRecord.transaction(requires_new: true) { CheckCatchUp.where(id: record.id).update_all(key => value) }
        end.to raise_error(ActiveRecord::InvalidForeignKey)
      end
    end

    TenantScope.with_company(other.id) do
      [ preview, record ].each do |row|
        scope = row.class.where(id: row.id)
        expect(scope).to be_empty
        expect(scope.update_all(updated_at: Time.current)).to eq(0)
        expect do
          ApplicationRecord.transaction(requires_new: true) { row.class.insert_all!([ row.attributes.except("id") ]) }
        end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
      end
    end
  end
end
