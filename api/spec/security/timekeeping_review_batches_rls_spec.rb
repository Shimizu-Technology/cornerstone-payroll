# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping review batches RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:table) { "timekeeping_review_batches" }
  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { demo_company_for(create(:organization), "review-batches-rls-a") }
  let!(:company_b) { demo_company_for(create(:organization), "review-batches-rls-b") }
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }

  around do |example|
    travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 7, 10, 0, 0))
    example.run
  ensure
    travel_back
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  it "registers timekeeping_review_batches as direct-protected in RlsTables" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
    expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
  end

  it "isolates review batches by company and enforces retention/immutability triggers under RLS" do
    batch_id = TenantScope.with_company(company_a.id) do
      activation = ModuleSwitch.turn_on_for_demo!(company_a, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin_a, expected_id: nil)
      batch = TimekeepingReviewBatch.create!(
        company: company_a,
        module_switch: activation,
        actor_user: admin_a,
        actor_role: "org_admin",
        review_status: "approved",
        reason: "Routine approvals",
        action_key: "rls-batch-1",
        request_fingerprint: "a" * 64,
        status: "active",
        requested_count: 1,
        saved_count: 1,
        refused_count: 0,
        review_group_ids: [ 1 ],
        results_snapshot: [],
        finalized_at: Time.current.floor(6)
      )

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("DELETE FROM timekeeping_review_batches WHERE id = #{batch.id}")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /retained/)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("UPDATE timekeeping_review_batches SET reason = 'tampered' WHERE id = #{batch.id}")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /identity is immutable/)

      batch.update!(
        status: "undone",
        undone_at: Time.current.floor(6),
        undone_by_user: admin_a,
        undo_reason: "Undo test",
        undo_action_key: "rls-undo-1",
        undo_request_fingerprint: "b" * 64,
        reverted_count: 1,
        preserved_count: 0,
        undo_results_snapshot: []
      )

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("UPDATE timekeeping_review_batches SET undo_reason = 'changed' WHERE id = #{batch.id}")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Undone timekeeping review batches are immutable/)

      batch.id
    end

    TenantScope.with_company(company_a.id) do
      expect(TimekeepingReviewBatch.where(id: batch_id).count).to eq(1)
    end
    TenantScope.with_company(company_b.id) do
      expect(TimekeepingReviewBatch.where(id: batch_id).count).to eq(0)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(
            "INSERT INTO timekeeping_review_batches " \
            "(company_id, module_switch_id, actor_user_id, actor_role, review_status, reason, action_key, request_fingerprint, status, created_at, updated_at) " \
            "VALUES (#{company_a.id}, 1, #{admin_a.id}, 'org_admin', 'approved', 'x', 'cross-tenant', '#{'c' * 64}', 'active', NOW(), NOW())"
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end
  end
end
