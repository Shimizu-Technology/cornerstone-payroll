# frozen_string_literal: true

require "rails_helper"

# p1.08 B5 (defaults-policy-research-memo 3.3): every bound is a model
# validation and a database check.
RSpec.describe TimekeepingPolicySetting do
  let!(:company) { create(:company) }
  let(:user) { create(:user, company: company, role: "org_admin") }

  def build_setting(**attributes)
    described_class.new(company: company, **attributes)
  end

  it "defaults to the researched values" do
    setting = build_setting
    expect(setting).to be_valid
    expect(setting.attributes.slice(*described_class::SETTING_FIELDS)).to eq(described_class::DEFAULTS)
    expect(setting.version).to eq(1)
  end

  it "accepts each bound's edges and rejects one past them" do
    described_class::BOUNDS.each do |field, range|
      other = field == "unscheduled_long_shift_hours" ? { "stale_shift_hours" => 24 } : {}
      other = { "unscheduled_long_shift_hours" => 8 } if field == "stale_shift_hours"
      other = { "long_rest_threshold_minutes" => 60 } if field == "rest_break_minutes"
      other = { "long_meal_threshold_minutes" => 180 } if field == "minimum_unpaid_meal_minutes"
      [ range.min, range.max ].each do |value|
        expect(build_setting(**other, field => value)).to be_valid, "#{field}=#{value}"
      end
      [ range.min - 1, range.max + 1 ].each do |value|
        setting = build_setting(**other, field => value)
        expect(setting).not_to be_valid, "#{field}=#{value}"
        expect(setting.errors[field]).to be_present
      end
    end
  end

  it "rejects unpaid_until_reviewed with the reason, though the database allows it" do
    setting = build_setting(long_break_pay_policy: "unpaid_until_reviewed")
    expect(setting).not_to be_valid
    expect(setting.errors[:long_break_pay_policy]).to eq([ described_class::UNPAID_UNTIL_REVIEWED_UNAVAILABLE ])
    expect(described_class::UNPAID_UNTIL_REVIEWED_UNAVAILABLE).to include("long-break correction update")
    expect(build_setting(long_break_pay_policy: "unpaid_forever")).not_to be_valid

    described_class.insert_all!([ { company_id: company.id, long_break_pay_policy: "unpaid_until_reviewed" } ])
    expect(described_class.find_by!(company_id: company.id).long_break_pay_policy).to eq("unpaid_until_reviewed")
  end

  it "keeps the unscheduled review strictly below the stale-shift hours" do
    expect(build_setting(stale_shift_hours: 14, unscheduled_long_shift_hours: 13)).to be_valid
    setting = build_setting(stale_shift_hours: 14, unscheduled_long_shift_hours: 14)
    expect(setting).not_to be_valid
    expect(setting.errors[:unscheduled_long_shift_hours]).to include("must be less than the stale-shift hours")
  end

  it "lets a row set to unpaid_until_reviewed by hand save other fields, but checks the value whenever it changes" do
    described_class.insert_all!([ { company_id: company.id, long_break_pay_policy: "unpaid_until_reviewed" } ])
    row = described_class.find_by!(company_id: company.id)
    expect(row.update(long_meal_threshold_minutes: 120, version: 2)).to be(true)

    row.assign_attributes(long_break_pay_policy: "paid_until_reviewed", version: 3)
    expect(row).to be_valid
    row.save!
    row.long_break_pay_policy = "unpaid_until_reviewed"
    expect(row).not_to be_valid
    expect(row.errors[:long_break_pay_policy]).to eq([ described_class::UNPAID_UNTIL_REVIEWED_UNAVAILABLE ])
  end

  it "needs when, who and which wording revision together, and a note of at most 500 characters" do
    approved = { kiosk_wording_approved_at: Time.current, kiosk_wording_approved_by_user: user, kiosk_wording_approved_revision: "revision-5" }
    expect(build_setting(**approved.slice(:kiosk_wording_approved_at))).not_to be_valid
    expect(build_setting(**approved.slice(:kiosk_wording_approved_by_user))).not_to be_valid
    expect(build_setting(**approved.slice(:kiosk_wording_approved_revision))).not_to be_valid
    expect(build_setting(**approved.except(:kiosk_wording_approved_revision))).not_to be_valid
    expect(build_setting(**approved.merge(kiosk_wording_approved_revision: "  "))).not_to be_valid
    expect(build_setting(**approved)).to be_valid
    expect(build_setting(kiosk_wording_approval_note: "x" * 501)).not_to be_valid
    expect(build_setting(meal_pay_reporting_mode: "merged")).not_to be_valid
  end

  describe "database checks" do
    def insert!(**attributes)
      ActiveRecord::Base.transaction(requires_new: true) do
        described_class.insert_all!([ { company_id: company.id, **attributes } ])
      end
    end

    [
      [ :long_break_pay_policy, "unpaid_forever" ],
      [ :long_meal_threshold_minutes, 59 ],
      [ :long_meal_threshold_minutes, 181 ],
      [ :long_rest_threshold_minutes, 19 ],
      [ :long_rest_threshold_minutes, 61 ],
      [ :stale_shift_hours, 25 ],
      [ :stale_shift_post_schedule_hours, 0 ],
      [ :stale_shift_post_schedule_hours, 9 ],
      [ :unscheduled_long_shift_hours, 7 ],
      [ :late_delivery_review_seconds, 59 ],
      [ :late_delivery_review_seconds, 601 ],
      [ :meal_pay_reporting_mode, "merged" ],
      [ :version, 0 ]
    ].each do |column, value|
      it "refuses #{column} = #{value.inspect}" do
        expect { insert!(column => value) }.to raise_error(ActiveRecord::StatementInvalid, /check constraint/)
      end
    end

    it "refuses an unscheduled limit at or above the stale-shift hours, a half-recorded approval and a long note" do
      expect { insert!(stale_shift_hours: 13, unscheduled_long_shift_hours: 13) }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_policy_settings_unscheduled_long_shift_check/)
      expect { insert!(kiosk_wording_approved_at: Time.current) }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_policy_settings_wording_approval_pair_check/)
      expect { insert!(kiosk_wording_approved_revision: "revision-5") }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_policy_settings_wording_approval_pair_check/)
      expect { insert!(kiosk_wording_approved_at: Time.current, kiosk_wording_approved_by_user_id: user.id) }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_policy_settings_wording_approval_pair_check/)
      expect { insert!(kiosk_wording_approved_at: Time.current, kiosk_wording_approved_by_user_id: user.id,
                       kiosk_wording_approved_revision: "  ") }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_policy_settings_wording_approval_pair_check/)
      expect { insert!(kiosk_wording_approved_at: Time.current, kiosk_wording_approved_by_user_id: user.id,
                       kiosk_wording_approved_revision: "revision-5") }.not_to raise_error
      expect { insert!(kiosk_wording_approval_note: "x" * 501) }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_policy_settings_wording_note_check/)
    end

    it "allows one row per company, keeps its identity, moves version up by one and is never deleted" do
      setting = described_class.create!(company: company)
      expect { insert! }.to raise_error(ActiveRecord::RecordNotUnique)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) { setting.update_columns(long_meal_threshold_minutes: 120) }
      end.to raise_error(ActiveRecord::StatementInvalid, /version must increase by one/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { setting.update_columns(version: 3) }
      end.to raise_error(ActiveRecord::StatementInvalid, /version must increase by one/)
      setting.update_columns(long_meal_threshold_minutes: 120, version: 2)
      expect(setting.reload).to have_attributes(long_meal_threshold_minutes: 120, version: 2)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          setting.update_columns(company_id: create(:company).id, version: 3)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /identity is immutable/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { described_class.where(id: setting.id).delete_all }
      end.to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { described_class.connection.execute("TRUNCATE timekeeping_policy_settings") }
      end.to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted/)
    end
  end
end
