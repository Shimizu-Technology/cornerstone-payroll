# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261215110000_create_timekeeping_handoff_rehearsals")

# p3.17 (#890): the clock handoff rehearsal tables reverse cleanly while empty,
# refuse to roll back once retained evidence exists (even with FORCE RLS and no
# company scope), enforce demo-only inserts, disburses_money = false, and
# append-only immutability at the database layer.
RSpec.describe CreateTimekeepingHandoffRehearsals do
  let(:tables) { %w[timekeeping_handoff_rehearsals timekeeping_handoff_rehearsal_items] }
  let(:functions) do
    %w[
      guard_timekeeping_handoff_rehearsal_demo_only
      protect_timekeeping_handoff_rehearsals
      protect_timekeeping_handoff_rehearsal_items
    ]
  end
  let!(:demo_company) { create(:company, demo: true, payroll_environment: "live") }
  let!(:live_company) { create(:company, demo: false, payroll_environment: "live") }
  let!(:admin) { create(:user, role: :org_admin, organization: demo_company.organization, company: demo_company) }
  let(:checksum) { "a" * 64 }
  let(:clearance) { "b" * 64 }

  def migrate(direction)
    migration = described_class.new
    migration.suppress_messages { migration.public_send(direction) }
  end

  def create_rehearsal!(company: demo_company, **overrides)
    TenantScope.with_company(company.id) do
      TimekeepingHandoffRehearsal.create!(
        {
          company_id: company.id,
          actor_user: admin,
          request_id: SecureRandom.uuid,
          mode: "readiness_check",
          rehearsal_only: true,
          disburses_money: false,
          native_effective_on: Date.new(2026, 12, 16),
          fence_generation: 0,
          outcome: "cleared",
          blocking_count: 0,
          blocking_codes: [],
          inventory_checksum: checksum,
          clearance_digest: clearance,
          check_results: {},
          summary: {},
          reason: "Rehearsal check",
          created_at: Time.current
        }.merge(overrides)
      )
    end
  end

  [ false, true ].each do |enforced|
    it "reverses and reinstalls tables, triggers, and tenant policies with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE non_employee_checks ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE non_employee_checks FORCE ROW LEVEL SECURITY")
        end

        migrate(:down)
        tables.each { |table| expect(connection.table_exists?(table)).to be(false) }
        functions.each { |name| expect(connection.select_value("SELECT to_regprocedure('#{name}()')::text")).to be_nil }

        migrate(:up)
        tables.each { |table| expect(connection.table_exists?(table)).to be(true) }
        tables.each do |table|
          keys = connection.foreign_keys(table)
          expect(keys.length).to eq(3)
          expect(keys).to all(be_validated)
        end
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
        tables.each do |table|
          expect(status.fetch(table)).to include("policy" => true, "enabled" => enforced, "forced" => enforced)
        end
        expect(connection.columns(:timekeeping_handoff_rehearsals).find { |c| c.name == "company_id" }.null).to be(false)
        expect(connection.columns(:timekeeping_handoff_rehearsal_items).find { |c| c.name == "company_id" }.null).to be(false)
      end
    end
  end

  describe "database guards" do
    it "refuses rehearsal rows for non-demo companies and practice copies at the database level" do
      expect { create_rehearsal!(company: live_company) }
        .to raise_error(ActiveRecord::StatementInvalid, /demo companies during Phase 3/)

      practice_copy = create(
        :company,
        organization: live_company.organization,
        name: "Practice Copy Co",
        payroll_environment: "migration_rehearsal",
        demo: false,
        test_workspace_purpose: "sandbox",
        migration_source_company: live_company,
        migration_rehearsal_status: "ready"
      )
      expect(practice_copy).to be_practice_copy
      expect { create_rehearsal!(company: practice_copy) }
        .to raise_error(ActiveRecord::StatementInvalid, /non-practice demo companies during Phase 3/)

      fn_def = ApplicationRecord.connection.select_value(
        "SELECT pg_get_functiondef('guard_timekeeping_handoff_rehearsal_demo_only()'::regprocedure)"
      )
      expect(fn_def).to include("demo = true")
      expect(fn_def).to include("payroll_environment = 'live'")
      expect(fn_def).to include("test_workspace_purpose IS NULL")
      expect(fn_def).to include("migration_source_company_id IS NULL")
    end

    it "enforces disburses_money = false and outcome/clearance check constraints" do
      expect do
        TenantScope.with_company(demo_company.id) do
          ApplicationRecord.transaction(requires_new: true) do
            ApplicationRecord.connection.execute(<<~SQL)
              INSERT INTO timekeeping_handoff_rehearsals
                (company_id, actor_user_id, request_id, mode, rehearsal_only, disburses_money, native_effective_on,
                 fence_generation, outcome, blocking_count, blocking_codes, inventory_checksum, clearance_digest,
                 check_results, summary, reason, created_at)
              VALUES
                (#{demo_company.id}, #{admin.id}, '#{SecureRandom.uuid}', 'readiness_check', true, true, '2026-12-16',
                 0, 'cleared', 0, '[]'::jsonb, '#{checksum}', '#{clearance}', '{}'::jsonb, '{}'::jsonb, 'Bad', NOW())
            SQL
          end
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /tk_hr_no_disbursement_check/)

      expect do
        TenantScope.with_company(demo_company.id) do
          ApplicationRecord.transaction(requires_new: true) do
            ApplicationRecord.connection.execute(<<~SQL)
              INSERT INTO timekeeping_handoff_rehearsals
                (company_id, actor_user_id, request_id, mode, rehearsal_only, disburses_money, native_effective_on,
                 fence_generation, outcome, blocking_count, blocking_codes, inventory_checksum, clearance_digest,
                 check_results, summary, reason, created_at)
              VALUES
                (#{demo_company.id}, #{admin.id}, '#{SecureRandom.uuid}', 'readiness_check', true, false, '2026-12-16',
                 0, 'blocked', 1, '["unexplained_difference"]'::jsonb, '#{checksum}', '#{clearance}', '{}'::jsonb, '{}'::jsonb, 'Bad', NOW())
            SQL
          end
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /tk_hr_clearance_presence_check/)
    end

    it "rejects cleared receipts and blocking items missing their required evidence" do
      rehearsal = create_rehearsal!
      TenantScope.with_company(demo_company.id) do
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            TimekeepingHandoffRehearsal.insert!(rehearsal.attributes.except("id").merge(
              "request_id" => SecureRandom.uuid, "clearance_digest" => nil
            ))
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /tk_hr_clearance_presence_check/)

        expect do
          ApplicationRecord.transaction(requires_new: true) do
            TimekeepingHandoffRehearsalItem.insert!({
              company_id: demo_company.id, rehearsal_id: rehearsal.id, check_code: "precreated_draft",
              item_key: "draft:1", source_record_type: "PayPeriod", source_record_id: "1",
              status: "blocking", blocking: true, blocking_code: nil, disposition: "pending", created_at: Time.current
            })
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /tk_hri_blocking_code_check/)
      end
    end

    it "keeps rehearsals and items strictly append-only (no UPDATE, DELETE, or TRUNCATE)" do
      rehearsal = create_rehearsal!
      item = TenantScope.with_company(demo_company.id) do
        TimekeepingHandoffRehearsalItem.create!(
          company_id: demo_company.id,
          rehearsal: rehearsal,
          check_code: "precreated_draft",
          item_key: "precreated_draft:1",
          source_record_type: "PayPeriod",
          source_record_id: "1",
          status: "pinned",
          blocking: false,
          disposition: "pinned_to_native_timekeeping",
          paying_path: "native_next_regular",
          paying_path_count: 1,
          evidence_checksum: checksum,
          details: {},
          created_at: Time.current
        )
      end

      TenantScope.with_company(demo_company.id) do
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            ApplicationRecord.connection.execute("UPDATE timekeeping_handoff_rehearsals SET reason = 'Tampered' WHERE id = #{rehearsal.id}")
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)

        expect do
          ApplicationRecord.transaction(requires_new: true) do
            ApplicationRecord.connection.execute("DELETE FROM timekeeping_handoff_rehearsals WHERE id = #{rehearsal.id}")
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)

        expect do
          ApplicationRecord.transaction(requires_new: true) do
            ApplicationRecord.connection.execute("UPDATE timekeeping_handoff_rehearsal_items SET status = 'verified' WHERE id = #{item.id}")
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)

        expect do
          ApplicationRecord.transaction(requires_new: true) do
            ApplicationRecord.connection.execute("DELETE FROM timekeeping_handoff_rehearsal_items WHERE id = #{item.id}")
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      end

      expect do
        ApplicationRecord.transaction(requires_new: true) do
          ApplicationRecord.connection.execute("TRUNCATE timekeeping_handoff_rehearsals CASCADE")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
    end

    it "refuses migration rollback when retained rehearsal rows exist even with FORCE RLS, no company scope, and NOBYPASSRLS" do
      create_rehearsal!
      ApplicationRecord.with_connection do |connection|
        tables.each do |table|
          connection.execute("ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY")
        end

        expect do
          ApplicationRecord.transaction(requires_new: true) do
            connection.execute("RESET app.current_company_id")
            connection.execute("RESET app.rls_mode")
            migrate(:down)
          end
        end.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)

        # Also verify under a NOBYPASSRLS role owning the tables (managed Postgres shape).
        ApplicationRecord.transaction(requires_new: true) do
          connection.execute(<<~SQL)
            DO $$
            BEGIN
              IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'p317_nobypass_owner') THEN
                CREATE ROLE p317_nobypass_owner NOLOGIN NOBYPASSRLS;
              END IF;
            END $$;
          SQL
          connection.execute("GRANT USAGE ON SCHEMA public TO p317_nobypass_owner")
          tables.each { |table| connection.execute("ALTER TABLE #{table} OWNER TO p317_nobypass_owner") }
          connection.execute("SET LOCAL ROLE p317_nobypass_owner")
          connection.execute("RESET app.current_company_id")
          connection.execute("RESET app.rls_mode")
          expect { migrate(:down) }.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
          raise ActiveRecord::Rollback
        end

        tables.each { |table| expect(connection.table_exists?(table)).to be(true) }
      end
    end
  end
end
