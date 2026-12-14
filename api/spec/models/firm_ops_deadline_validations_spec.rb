# frozen_string_literal: true

require "rails_helper"

RSpec.describe "C-01 firm deadline validations" do
  let(:company) { create(:company) }

  describe CompanyPaySchedule do
    def schedule(**attrs)
      company.company_pay_schedules.build({ frequency: "biweekly", period_rule: "manual", pay_date_rule: "manual",
        timezone: "Pacific/Guam", effective_on: Date.new(2026, 1, 1) }.merge(attrs))
    end

    it "keeps the locked 7-day payroll cutoff and leaves offsets nil by default" do
      record = schedule
      expect(record).to be_valid
      expect(record.payroll_cutoff_days_before).to eq(7)
      expect(record).to have_attributes(client_files_due_days_before_payday: nil, client_approval_due_days_before_payday: nil)
      expect(schedule(payroll_cutoff_days_before: 4)).not_to be_valid
    end

    it "accepts bounded whole-day offsets in order and rejects the rest" do
      expect(schedule(client_files_due_days_before_payday: 7, client_approval_due_days_before_payday: 2)).to be_valid
      expect(schedule(client_files_due_days_before_payday: 2, client_approval_due_days_before_payday: 2)).to be_valid
      expect(schedule(client_files_due_days_before_payday: 0, client_approval_due_days_before_payday: 0)).to be_valid
      expect(schedule(client_files_due_days_before_payday: -1)).not_to be_valid
      expect(schedule(client_approval_due_days_before_payday: 32)).not_to be_valid
      expect(schedule(client_files_due_days_before_payday: 2.5)).not_to be_valid

      reversed = schedule(client_files_due_days_before_payday: 2, client_approval_due_days_before_payday: 3)
      expect(reversed).not_to be_valid
      expect(reversed.errors[:client_files_due_days_before_payday]).to include("must be at least as many days before payday as client approval")
      # Compared against the default the other side falls back to.
      expect(schedule(client_files_due_days_before_payday: 1)).not_to be_valid
      expect(schedule(client_approval_due_days_before_payday: 5)).not_to be_valid
    end

    it "is enforced by the database" do
      record = schedule(client_files_due_days_before_payday: 2, client_approval_due_days_before_payday: 3)
      expect { record.save!(validate: false) }.to raise_error(ActiveRecord::StatementInvalid, /company_pay_schedules_deadline_offsets_ordered/)
    end
  end

  describe PayrollSubmissionPeriod do
    def period(**attrs)
      PayrollSubmissionPeriod.new({ company: company, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
        pay_date: Date.new(2026, 12, 18), source: "schedule" }.merge(attrs))
    end

    it "enforces end_date <= files_due_on <= approval_due_on <= pay_date" do
      expect(period).to be_valid
      expect(period(files_due_on: Date.new(2026, 12, 12), approval_due_on: Date.new(2026, 12, 18))).to be_valid
      expect(period(files_due_on: Date.new(2026, 12, 15))).to be_valid

      expect(period(files_due_on: Date.new(2026, 12, 11)).tap(&:valid?).errors[:base]).to include("Files due can't be before the period ends")
      expect(period(approval_due_on: Date.new(2026, 12, 19)).tap(&:valid?).errors[:base]).to include("Approve by can't be after the pay date")
      expect(period(files_due_on: Date.new(2026, 12, 16), approval_due_on: Date.new(2026, 12, 15)).tap(&:valid?).errors[:base])
        .to include("Approve by can't be before files are due")
    end

    it "is enforced by the database" do
      expect { period(files_due_on: Date.new(2026, 12, 19)).save!(validate: false) }
        .to raise_error(ActiveRecord::StatementInvalid, /payroll_submission_periods_deadlines_ordered/)
    end
  end
end
