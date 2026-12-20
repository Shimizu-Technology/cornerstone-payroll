# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261220170000_add_timekeeping_time_cutoff_mode")
require Rails.root.join("db/migrate/20261220170100_extend_timekeeping_cutoff_notices")

# W-D: the cutoff mode and the wider notice rules.
RSpec.describe "Time cutoff mode migrations" do
  let(:company) { create(:company) }
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company) }

  def migrate(migration, direction)
    migration.suppress_messages { migration.public_send(direction) }
  ensure
    [ TimekeepingPolicySetting, TimekeepingCutoffAcknowledgement, TimekeepingCutoffReminderDelivery ].each(&:reset_column_information)
  end

  describe AddTimekeepingTimeCutoffMode do
    it "keeps notices for every company whose cutoff controls are on, and leaves the rest off" do
      unset = create(:company, organization: company.organization)
      saved = create(:company, organization: company.organization)
      [ company, saved ].each do |target|
        CompanyModuleSwitch.create!(company: target, key: "timekeeping.cutoff_controls", turned_on_at: Time.current, turned_on_by: admin)
      end
      closed = create(:company, organization: company.organization)
      CompanyModuleSwitch.create!(company: closed, key: "timekeeping.cutoff_controls", turned_on_at: 1.day.ago, turned_on_by: admin,
        turned_off_at: Time.current, turned_off_by: admin, off_reason: "Paused")
      [ saved, unset ].each { |target| TimekeepingPolicySetting.create!(company: target, stale_shift_hours: 15) }

      migrate(described_class.new, :down)
      migrate(described_class.new, :up)

      modes = TimekeepingPolicySetting.where(company_id: [ company, saved, unset, closed ].map(&:id)).pluck(:company_id, :time_cutoff_mode, :version)
      expect(modes).to contain_exactly([ company.id, "remind", 1 ], [ saved.id, "remind", 2 ], [ unset.id, "off", 1 ])
      expect(TimekeepingPolicySetting.find_by!(company: saved).stale_shift_hours).to eq(15)
    end
  end

  describe ExtendTimekeepingCutoffNotices do
    let(:period) { create(:pay_period, company: company) }

    def acknowledgement(**attributes)
      TimekeepingCutoffAcknowledgement.insert({ company_id: company.id, pay_period_id: period.id, notice_version: 0, cutoff_at: Time.current,
        user_id: admin.id, acknowledged_at: Time.current, created_at: Time.current }.merge(attributes))
    end

    it "reverses while no row needs the wider rules, then refuses" do
      acknowledgement(stage: "24h", surface: "staff")
      migrate(described_class.new, :down)
      expect { ApplicationRecord.transaction(requires_new: true) { acknowledgement(stage: "48h", surface: "staff") } }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_cutoff_acks_stage_check/)
      migrate(described_class.new, :up)

      acknowledgement(stage: "48h", surface: "client")
      expect { migrate(described_class.new, :down) }.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
    end

    it "keeps client acknowledgements to managers, and days before 0 to the four-hour reminder" do
      # Created before any savepoint below rolls back.
      worker = create(:employee, company: period.company)
      admin
      expect { ApplicationRecord.transaction(requires_new: true) { acknowledgement(stage: "24h", surface: "client", user_id: nil, employee_id: worker.id) } }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_cutoff_acks_actor_check/)
      reminder = { company_id: company.id, pay_period_id: period.id, recipient_user_id: admin.id, cutoff_at: Time.current, notice_version: 0,
        pending_shift_count: 1, created_at: Time.current, updated_at: Time.current }
      [ [ "day", 0 ], [ "four_hour", 1 ] ].each do |kind, days|
        expect { ApplicationRecord.transaction(requires_new: true) { TimekeepingCutoffReminderDelivery.insert(reminder.merge(reminder_kind: kind, days_before: days)) } }
          .to raise_error(ActiveRecord::StatementInvalid, /tk_cutoff_reminders_days_check/)
      end
      expect { TimekeepingCutoffReminderDelivery.insert(reminder.merge(reminder_kind: "four_hour", days_before: 0)) }
        .to change(TimekeepingCutoffReminderDelivery, :count).by(1)
    end
  end
end
