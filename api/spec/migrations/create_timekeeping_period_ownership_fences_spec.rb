# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261208100010_create_timekeeping_period_ownership_fences")
require Rails.root.join("db/migrate/20261208140000_create_timekeeping_handoff_rehearsals")

# p3.16 (#889): the fence tables reverse cleanly while empty, refuse to roll
# back once evidence exists (even with RLS forced and no company scope), and
# the database itself enforces the handshake state machine.
RSpec.describe CreateTimekeepingPeriodOwnershipFences do
  let(:tables) { %w[timekeeping_period_ownership_fences timekeeping_period_ownership_fence_events] }
  let(:functions) { %w[protect_timekeeping_period_ownership_fences protect_timekeeping_period_ownership_fence_events] }
  let(:company) { create(:company, demo: true, payroll_environment: "live") }
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company) }

  def migrate(direction)
    migration = described_class.new
    migration.suppress_messages { migration.public_send(direction) }
  end

  [ false, true ].each do |enforced|
    it "reverses and reinstalls the tables, guards and tenant policies with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE non_employee_checks ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE non_employee_checks FORCE ROW LEVEL SECURITY")
        end

        rehearsals = CreateTimekeepingHandoffRehearsals.new
        rehearsals.suppress_messages { rehearsals.down }
        migrate(:down)
        tables.each { |table| expect(connection.table_exists?(table)).to be(false) }
        functions.each { |name| expect(connection.select_value("SELECT to_regprocedure('#{name}()')::text")).to be_nil }

        migrate(:up)
        rehearsals.suppress_messages { rehearsals.up }
        tables.each { |table| expect(connection.table_exists?(table)).to be(true) }
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
        tables.each do |table|
          expect(status.fetch(table)).to include("policy" => true, "enabled" => enforced, "forced" => enforced)
        end
        fence_index = connection.indexes(:timekeeping_period_ownership_fences).find { |index| index.name == "idx_tk_pof_company" }
        expect(fence_index).to have_attributes(unique: true, columns: %w[company_id])
        expect(connection.columns(:timekeeping_period_ownership_fences).map(&:name)).to include(
          "company_id", "native_effective_on", "state", "activation_generation", "external_fenced_at", "external_fence_checksum",
          "external_in_flight_accounted_at", "native_fenced_at", "native_in_flight_accounted_at", "lock_version", "updated_by_user_id"
        )
        expect(connection.columns(:timekeeping_period_ownership_fences).find { |c| c.name == "company_id" }.null).to be(false)
        expect(connection.columns(:timekeeping_period_ownership_fence_events).find { |c| c.name == "company_id" }.null).to be(false)
      end
    end
  end

  def create_fence!(**attributes)
    TenantScope.with_company(company.id) do
      TimekeepingPeriodOwnershipFence.create!({ company_id: company.id, native_effective_on: Date.new(2026, 12, 16),
        updated_by_user: admin }.merge(attributes))
    end
  end

  def sql_update(fence, set_clause)
    TenantScope.with_company(company.id) do
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.connection.execute("UPDATE timekeeping_period_ownership_fences SET #{set_clause} WHERE id = #{fence.id}")
      end
    end
  end

  describe "database guards" do
    let!(:fence) { create_fence! }

    it "refuses to delete or truncate retained fences" do
      expect { sql_update(fence, "state = 'legacy_only'") }.not_to raise_error
      expect do
        TenantScope.with_company(company.id) do
          ApplicationRecord.transaction(requires_new: true) { ApplicationRecord.connection.execute("DELETE FROM timekeeping_period_ownership_fences") }
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /retained evidence/)
      expect do
        ApplicationRecord.transaction(requires_new: true) { ApplicationRecord.connection.execute("TRUNCATE timekeeping_period_ownership_fences CASCADE") }
      end.to raise_error(ActiveRecord::StatementInvalid, /retained evidence/)
    end

    it "only moves through legacy_only -> activating_native -> native_active / rolling_back_to_legacy -> legacy_only" do
      expect { sql_update(fence, "state = 'native_active', activation_generation = 1") }
        .to raise_error(ActiveRecord::StatementInvalid, /cannot move from legacy_only to native_active/)
      expect { sql_update(fence, "state = 'rolling_back_to_legacy', activation_generation = 1") }
        .to raise_error(ActiveRecord::StatementInvalid, /cannot move from legacy_only to rolling_back_to_legacy/)
    end

    it "raises the generation by exactly one on every begin step and never otherwise" do
      expect { sql_update(fence, "state = 'activating_native', activation_generation = 0") }
        .to raise_error(ActiveRecord::StatementInvalid, /must raise the generation by one/)
      expect { sql_update(fence, "state = 'activating_native', activation_generation = 2") }
        .to raise_error(ActiveRecord::StatementInvalid, /must raise the generation by one/)
      expect { sql_update(fence, "activation_generation = 1") }
        .to raise_error(ActiveRecord::StatementInvalid, /Only beginning an activation or rollback changes the fence generation/)
      sql_update(fence, "state = 'activating_native', activation_generation = 1")
      expect { sql_update(fence, "activation_generation = 0") }
        .to raise_error(ActiveRecord::StatementInvalid, /cannot move backward/)
      expect { sql_update(fence, "state = 'rolling_back_to_legacy', activation_generation = 1") }
        .to raise_error(ActiveRecord::StatementInvalid, /must raise the generation by one/)
    end

    it "keeps the effective date fixed outside legacy_only and refuses native_active without verified proof" do
      sql_update(fence, "state = 'activating_native', activation_generation = 1")
      expect { sql_update(fence, "native_effective_on = '2026-12-31'") }
        .to raise_error(ActiveRecord::StatementInvalid, /effective date can change only while the fence is legacy_only/)
      expect { sql_update(fence, "state = 'native_active'") }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_pof_native_active_proof_check/)
    end

    it "keeps the fence identity immutable and one fence per company" do
      expect { sql_update(fence, "company_id = #{create(:company).id}") }
        .to raise_error(ActiveRecord::StatementInvalid, /identity is immutable/)
      expect { create_fence! }.to raise_error(ActiveRecord::RecordNotUnique)
    end

    it "makes fence events append-only and refuses a second use of a request id" do
      event = lambda do |request_id|
        TenantScope.with_company(company.id) do
          TimekeepingPeriodOwnershipFenceEvent.create!(
            company_id: company.id, fence: fence, actor_user: admin, event_type: "activation_begun", outcome: "applied",
            from_state: "legacy_only", to_state: "activating_native", activation_generation: 1,
            native_effective_on: fence.native_effective_on, request_id: request_id, reason: "Cut over"
          )
        end
      end
      request_id = SecureRandom.uuid
      recorded = event.call(request_id)
      expect { event.call(request_id) }.to raise_error(ActiveRecord::RecordNotUnique)
      expect do
        TenantScope.with_company(company.id) do
          ApplicationRecord.transaction(requires_new: true) do
            ApplicationRecord.connection.execute("UPDATE timekeeping_period_ownership_fence_events SET reason = 'x' WHERE id = #{recorded.id}")
          end
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect do
        TenantScope.with_company(company.id) do
          ApplicationRecord.transaction(requires_new: true) do
            ApplicationRecord.connection.execute("DELETE FROM timekeeping_period_ownership_fence_events WHERE id = #{recorded.id}")
          end
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          ApplicationRecord.connection.execute("TRUNCATE timekeeping_period_ownership_fence_events")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
    end
  end

  it "refuses to roll back once a fence exists, even with RLS forced and no company scope" do
    create_fence!
    ApplicationRecord.with_connection do |connection|
      tables.each do |table|
        connection.execute("ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY")
        connection.execute("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY")
      end
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          connection.execute("RESET app.current_company_id")
          migrate(:down)
        end
      end.to raise_error(ActiveRecord::IrreversibleMigration, /evidence must be retained/)
      tables.each { |table| expect(connection.table_exists?(table)).to be(true) }
    end
  end
end
