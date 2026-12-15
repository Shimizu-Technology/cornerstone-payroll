# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261215010000_create_timekeeping_final_pay_rehearsals")

RSpec.describe CreateTimekeepingFinalPayRehearsals do
  include EnforcedRlsHelpers
  include NativeTimePayFixture
  include FinalPayRehearsalFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:tables) { %i[timekeeping_final_pay_rehearsals timekeeping_final_pay_rehearsal_events] }

  def schema_intact?
    tables.all? { |table| connection.table_exists?(table) }
  end

  around do |example|
    ensure_verified_test_tax_years(2026)
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 20, 9)) { example.run }
  end

  it "rolls back and reapplies cleanly on an empty database" do
    ApplicationRecord.transaction(requires_new: true) do
      migration.suppress_messages { migration.down }
      expect(tables.none? { |table| connection.table_exists?(table) }).to be(true)
      expect(connection.select_value("SELECT to_regprocedure('guard_final_pay_rehearsal_change()')::text")).to be_nil
      migration.suppress_messages { migration.up }
      expect(schema_intact?).to be(true)
      raise ActiveRecord::Rollback
    end
    expect(schema_intact?).to be(true)
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
  end

  it "refuses to roll back while rehearsal evidence exists, including under a NOBYPASSRLS runtime role" do
    organization = create(:organization)
    company = native_pay_company!(organization: organization)
    admin = create(:user, role: :org_admin, organization: organization, company: company)
    final_pay_rehearsal!(company, admin)

    expect { ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } } }
      .to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
    expect(schema_intact?).to be(true)

    enforce_as_runtime_role!
    expect { ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } } }
      .to raise_error(ActiveRecord::ActiveRecordError)
    TenantScope.as_system(reason: "Verify final pay rehearsal evidence survived a refused rollback") do
      expect(schema_intact?).to be(true)
      expect(TimekeepingFinalPayRehearsal.where(company_id: company.id).count).to eq(1)
    end
  end

  describe "installed guards" do
    let(:organization) { create(:organization) }
    let(:company) { native_pay_company!(organization: organization) }
    let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }
    let!(:rehearsal) { final_pay_rehearsal!(company, admin) }

    def raw_update(sql_set, id: rehearsal.id)
      raw("UPDATE timekeeping_final_pay_rehearsals SET #{sql_set} WHERE id = #{id}")
    end

    def raw(sql)
      ApplicationRecord.transaction(requires_new: true) { connection.execute(sql) }
    end

    it "refuses a rehearsal for a company that is not a demo company, in the database, even when its worker and run belong to it" do
      real = create(:company, organization: organization, name: "Real Client", payroll_environment: "live")
      worker = TenantScope.as_system(reason: "p3.11 real client fixture") { create(:employee, :hourly, company: real, department: nil) }
      period = TenantScope.as_system(reason: "p3.11 real client fixture") { create(:pay_period, company: real, run_purpose: "final", status: "calculated") }
      attributes = rehearsal.attributes.except("id").merge("company_id" => real.id, "employee_id" => worker.id, "pay_period_id" => period.id)

      # The composite foreign keys hold, so only the demo guard can refuse this row.
      expect(Employee.unscoped.where(id: worker.id, company_id: real.id)).to exist
      expect(PayPeriod.unscoped.where(id: period.id, company_id: real.id)).to exist
      expect { ApplicationRecord.transaction(requires_new: true) { TimekeepingFinalPayRehearsal.insert_all!([ attributes ]) } }
        .to raise_error(ActiveRecord::CheckViolation, /demo company/i)
    end

    it "keeps the calculation facts and every recorded piece of evidence" do
      expect { raw_update("earned_gross_cents = 1") }.to raise_error(ActiveRecord::StatementInvalid, /calculation facts are kept/)
      expect { raw_update("deadline_at = deadline_at + interval '1 day'") }.to raise_error(ActiveRecord::StatementInvalid, /calculation facts/)
      expect { raw("DELETE FROM timekeeping_final_pay_rehearsals WHERE id = #{rehearsal.id}") }
        .to raise_error(ActiveRecord::StatementInvalid, /kept as evidence/)
      expect { raw("TRUNCATE timekeeping_final_pay_rehearsals CASCADE") }.to raise_error(ActiveRecord::StatementInvalid)

      delivered = "status = 'delivered', delivery_method = 'paper_check', delivered_at = '2026-12-14 02:00:00+00', " \
        "delivery_reference = 'CHK-1042', on_time = true, delivery_recorded_by_id = #{admin.id}"
      raw_update(delivered)
      expect { raw_update("delivered_at = '2026-12-15 02:00:00+00', on_time = false") }
        .to raise_error(ActiveRecord::StatementInvalid, /kept once recorded/)
    end

    it "refuses a dispute that is conditional, over-conceded, left with nothing open or missing a notice at resolution" do
      claim = "status = 'disputed_open', disputed_at = now(), disputed_by_id = #{admin.id}, total_claimed_cents = 100000, " \
        "conceded_amount_cents = 80000, disputed_open_amount_cents = 20000"
      expect { raw_update("#{claim}, conceded_unconditional = false") }.to raise_error(ActiveRecord::StatementInvalid, /dispute_amounts_check/)
      expect { raw_update(claim.sub("conceded_amount_cents = 80000", "conceded_amount_cents = 100001") + ", conceded_unconditional = true") }
        .to raise_error(ActiveRecord::StatementInvalid, /dispute_amounts_check/)
      expect { raw_update(claim.sub("disputed_open_amount_cents = 20000", "disputed_open_amount_cents = 0") + ", conceded_unconditional = true") }
        .to raise_error(ActiveRecord::StatementInvalid, /dispute_amounts_check/)
      resolved = claim.sub("status = 'disputed_open'", "status = 'resolved'") + ", conceded_unconditional = true, " \
        "resolved_at = now(), resolved_by_id = #{admin.id}, resolution_kind = 'paid_in_full', " \
        "resolution_note = 'Paid after review', resolution_reference = 'Case 55'"
      expect { raw_update(resolved) }.to raise_error(ActiveRecord::StatementInvalid, /resolution_check/)
      expect { raw_update("worker_notice_recorded_at = now()") }.to raise_error(ActiveRecord::StatementInvalid, /notice_shape_check|no_dispute_check/)
      expect(rehearsal.reload.status).to eq("calculated")
      raw_update("#{claim}, conceded_unconditional = true")
      expect { raw_update("disputed_open_amount_cents = 0, conceded_amount_cents = 100000") }.to raise_error(ActiveRecord::StatementInvalid)
    end

    it "needs both notices and, only when something was conceded, the conceded payment to resolve, and no resolution columns without one" do
      claim = "disputed_at = now(), disputed_by_id = #{admin.id}, total_claimed_cents = 100000, " \
        "conceded_unconditional = true, worker_notice_recorded_at = now(), worker_notice_reference = 'Letter worker', " \
        "director_notice_recorded_at = now(), director_notice_reference = 'Letter director'"
      resolution = "resolved_at = now(), resolved_by_id = #{admin.id}, resolution_kind = 'determined_not_owed', " \
        "resolution_note = 'Nothing further is owed', resolution_reference = 'Case 56'"
      owed = "conceded_amount_cents = 80000, disputed_open_amount_cents = 20000"
      nothing_conceded = "conceded_amount_cents = 0, disputed_open_amount_cents = 100000"

      expect { raw_update("#{claim}, #{owed}, status = 'resolved', #{resolution}") }.to raise_error(ActiveRecord::StatementInvalid, /resolution_check/)
      # Resolution columns without a resolution are refused.
      expect { raw_update("resolved_by_id = #{admin.id}") }.to raise_error(ActiveRecord::StatementInvalid, /resolution_check|no_dispute_check/)
      expect { raw_update("resolution_note = 'Nothing further is owed'") }.to raise_error(ActiveRecord::StatementInvalid, /resolution_check/)
      expect { raw_update("#{claim}, status = 'disputed_open', #{nothing_conceded}, #{resolution}") }
        .to raise_error(ActiveRecord::StatementInvalid, /resolved_status_check/)
      expect(rehearsal.reload.status).to eq("calculated")

      raw_update("#{claim}, #{nothing_conceded}, status = 'resolved', #{resolution}")
      expect(rehearsal.reload).to have_attributes(status: "resolved", conceded_amount_cents: 0, conceded_delivered_at: nil)
    end

    # A CHECK passes when it evaluates to NULL, so each of these needs its own IS NOT NULL.
    it "refuses a dispute with no open amount, and a resolution with no kind or no note" do
      claim = "status = 'disputed_open', disputed_at = now(), disputed_by_id = #{admin.id}, total_claimed_cents = 100000, " \
        "conceded_amount_cents = 0, conceded_unconditional = true"
      expect { raw_update("#{claim}, disputed_open_amount_cents = NULL") }.to raise_error(ActiveRecord::StatementInvalid, /dispute_amounts_check/)

      resolved = claim.sub("status = 'disputed_open'", "status = 'resolved'") + ", disputed_open_amount_cents = 100000, " \
        "worker_notice_recorded_at = now(), worker_notice_reference = 'Letter worker', " \
        "director_notice_recorded_at = now(), director_notice_reference = 'Letter director', " \
        "resolved_at = now(), resolved_by_id = #{admin.id}, resolution_reference = 'Case 57'"
      expect { raw_update("#{resolved}, resolution_kind = NULL, resolution_note = 'Nothing further is owed'") }
        .to raise_error(ActiveRecord::StatementInvalid, /resolution_check/)
      expect { raw_update("#{resolved}, resolution_kind = 'determined_not_owed', resolution_note = NULL") }
        .to raise_error(ActiveRecord::StatementInvalid, /resolution_check/)
      expect(rehearsal.reload.status).to eq("calculated")

      raw_update("#{resolved}, resolution_kind = 'determined_not_owed', resolution_note = 'Nothing further is owed'")
      expect(rehearsal.reload.status).to eq("resolved")
    end

    it "keeps events append-only" do
      event = rehearsal.events.first
      expect { raw("UPDATE timekeeping_final_pay_rehearsal_events SET payload = '{}' WHERE id = #{event.id}") }
        .to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect { raw("DELETE FROM timekeeping_final_pay_rehearsal_events WHERE id = #{event.id}") }
        .to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect { raw("TRUNCATE timekeeping_final_pay_rehearsal_events") }.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
    end

    it "keeps one rehearsal per worker and run, and ties the worker and run to the same company" do
      duplicate = rehearsal.attributes.except("id")
      expect { ApplicationRecord.transaction(requires_new: true) { TimekeepingFinalPayRehearsal.insert_all!([ duplicate ]) } }
        .to raise_error(ActiveRecord::RecordNotUnique)
      other_org = create(:organization)
      other_company = native_pay_company!(organization: other_org, name: "Other Demo Kitchen")
      other_period = native_pay_period!(other_company, run_purpose: "final")
      cross = rehearsal.attributes.except("id").merge("company_id" => other_company.id, "pay_period_id" => other_period.id)
      expect { ApplicationRecord.transaction(requires_new: true) { TimekeepingFinalPayRehearsal.insert_all!([ cross ]) } }
        .to raise_error(ActiveRecord::InvalidForeignKey)
    end
  end
end
