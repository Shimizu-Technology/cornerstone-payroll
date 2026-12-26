# frozen_string_literal: true

require "rails_helper"

# p1.08 B5 (defaults-policy-research-memo 2.4, 3, 5.2).
RSpec.describe Timekeeping::PolicySettings do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, role: "org_admin") }

  def update(attributes, expected_version: 1, target: company)
    described_class.update!(company: target, actor: actor, attributes: attributes, expected_version: expected_version)
  end

  def audit_rows(action)
    AuditLog.where(company_id: company.id, action: action).order(:id)
  end

  it "saves offerings and lengths atomically, scopes manager writes and preserves the wording approval" do
    expect(described_class.break_settings(company)).to include("break_types" => %w[unpaid_meal],
      "rest_break_minutes" => 15, "meal_relief_question" => false, "custom_break_types" => false)
    expect(described_class.break_settings(company)).not_to have_key("minimum_unpaid_meal_minutes")
    described_class.record_wording_approval!(company: company, actor: actor, expected_version: 1,
      expected_wording_revision: described_class::KIOSK_WORDING_REVISION)
    args = { company: company, authorize: ->(locked) { actor if locked == company }, expected_version: 2 }
    attributes = { rest_break_minutes: 10, break_types: %w[unpaid_meal on_duty_meal] }
    result = described_class.update_break_settings!(**args, attributes: attributes)
    expect(result).to include(attributes.stringify_keys.merge("version" => 3))
    expect(result).not_to have_key("kiosk_wording")
    expect(described_class.for(company)).to be_kiosk_wording_approved
    expect(audit_rows("timekeeping_policy#settings_updated").sole.metadata.dig("changes", "break_types", "from")).to eq(%w[unpaid_meal])
    expect { described_class.update_break_settings!(**args, attributes: attributes) }.to raise_error(described_class::Error, /Reload/)
    expect { described_class.update_break_settings!(**args.merge(expected_version: 3), attributes: { stale_shift_hours: 15 }) }
      .to raise_error(described_class::Error, /only break/)
    [ { rest_break_minutes: 31 },
      { rest_break_minutes: 1.5 }, { break_types: %w[nap] }, { break_types: %w[paid_rest paid_rest] } ].each do |invalid|
      expect { update({ break_types: [] }.merge(invalid), expected_version: 3) }.to raise_error(described_class::Error)
      expect(described_class.break_settings(company)).to eq(result)
    end
  end

  it "accepts and ignores the lunch minimum an older page still sends, which is no longer a setting" do
    args = { company: company, authorize: ->(locked) { actor if locked == company }, expected_version: 1 }
    result = described_class.update_break_settings!(**args, attributes: { minimum_unpaid_meal_minutes: 45, rest_break_minutes: 10 })
    expect(result).to include("rest_break_minutes" => 10, "version" => 2)
    expect(result).not_to have_key("minimum_unpaid_meal_minutes")
    expect(audit_rows("timekeeping_policy#settings_updated").sole.metadata["changes"].keys).to eq(%w[rest_break_minutes])
    expect(update({ minimum_unpaid_meal_minutes: 29 }, expected_version: 2).fetch(:version)).to eq(2)
    expect(described_class.for(company).settings).not_to have_key("minimum_unpaid_meal_minutes")
  end

  it "lets the long-lunch limit go below a lunch minimum a company chose before Dec 26, 2026" do
    TimekeepingPolicySetting.create!(company: company, long_meal_threshold_minutes: 150)
    ApplicationRecord.connection.execute("UPDATE timekeeping_policy_settings SET minimum_unpaid_meal_minutes = 120, version = version + 1 WHERE company_id = #{company.id}")
    expect(update({ long_meal_threshold_minutes: 60 }, expected_version: 2).dig(:settings, "long_meal_threshold_minutes")).to eq(60)
  end

  describe ".for" do
    it "reads the defaults without writing a row, and the saved row once there is one" do
      value = nil
      expect { value = described_class.for(company) }.not_to change(TimekeepingPolicySetting, :count)
      expect(value).to have_attributes(persisted: false, version: 1, long_break_pay_policy: "paid_until_reviewed",
        long_meal_threshold_minutes: 90, long_rest_threshold_minutes: 30, stale_shift_hours: 14,
        stale_shift_post_schedule_hours: 3, unscheduled_long_shift_hours: 12, late_delivery_review_seconds: 120,
        meal_pay_reporting_mode: "separate", kiosk_wording_approved?: false, kiosk_wording_approved_revision: nil)
      expect(value.break_limit_seconds("unpaid_meal")).to eq(90 * 60)
      expect(value.break_limit_seconds("on_duty_meal")).to eq(90 * 60)
      expect(value.break_limit_seconds("paid_rest")).to eq(30 * 60)
      expect { value.break_limit_seconds("lunch") }.to raise_error(KeyError)

      TimekeepingPolicySetting.create!(company: company, long_meal_threshold_minutes: 60, long_rest_threshold_minutes: 20)
      expect(described_class.for(company.id)).to have_attributes(persisted: true, long_meal_threshold_minutes: 60)
      expect(described_class.for(company).break_limit_seconds("paid_rest")).to eq(20 * 60)
    end
  end

  describe ".update!" do
    it "saves the changes, bumps the version and audits every changed field old to new in the same transaction" do
      payload = update({ "long_meal_threshold_minutes" => 120, stale_shift_hours: 16, "meal_pay_reporting_mode" => "separate" })

      row = TimekeepingPolicySetting.find_by!(company_id: company.id)
      expect(row).to have_attributes(long_meal_threshold_minutes: 120, stale_shift_hours: 16, version: 2, updated_by_user_id: actor.id)
      expect(payload).to include(version: 2, persisted: true)
      expect(payload[:settings]).to include("long_meal_threshold_minutes" => 120, "stale_shift_hours" => 16)
      audit = audit_rows("timekeeping_policy#settings_updated").sole
      expect(audit).to have_attributes(user_id: actor.id, record_type: "TimekeepingPolicySetting", record_id: row.id,
        event_category: "configuration")
      expect(audit.metadata).to include(
        "changes" => {
          "long_meal_threshold_minutes" => { "from" => 90, "to" => 120 },
          "stale_shift_hours" => { "from" => 14, "to" => 16 }
        },
        "version_from" => 1, "version_to" => 2
      )

      update({ "long_meal_threshold_minutes" => 60 }, expected_version: 2)
      expect(row.reload).to have_attributes(long_meal_threshold_minutes: 60, version: 3)
      expect(audit_rows("timekeeping_policy#settings_updated").last.metadata["changes"])
        .to eq("long_meal_threshold_minutes" => { "from" => 120, "to" => 60 })
    end

    it "writes nothing when no value changes" do
      expect { update({ "long_meal_threshold_minutes" => 90 }) }.not_to change(TimekeepingPolicySetting, :count)
      expect(audit_rows("timekeeping_policy#settings_updated")).to be_empty
    end

    it "answers 409 to a stale version, so two editors can't overwrite each other" do
      update({ "long_rest_threshold_minutes" => 40 })
      expect { update({ "long_rest_threshold_minutes" => 45 }) }.to raise_error(described_class::Error) { |error|
        expect(error.status).to eq(:conflict)
        expect(error.code).to eq("policy_settings_conflict")
      }
      expect(TimekeepingPolicySetting.find_by!(company_id: company.id).long_rest_threshold_minutes).to eq(40)
    end

    it "refuses unpaid_until_reviewed with a 422 that explains the follow-up it waits for" do
      expect { update({ "long_break_pay_policy" => "unpaid_until_reviewed" }) }.to raise_error(described_class::Error) { |error|
        expect(error.status).to eq(:unprocessable_entity)
        expect(error.code).to eq("long_break_pay_policy_unavailable")
        expect(error.message).to eq(TimekeepingPolicySetting::UNPAID_UNTIL_REVIEWED_UNAVAILABLE)
      }
      expect(TimekeepingPolicySetting.where(company_id: company.id)).to be_empty
    end

    it "refuses out-of-range values, the cross-column rule, unknown keys, wrong types and a bad version with 422" do
      {
        { "long_meal_threshold_minutes" => 45 } => "invalid_policy_settings",
        { "late_delivery_review_seconds" => 1200 } => "invalid_policy_settings",
        { "unscheduled_long_shift_hours" => 14 } => "invalid_policy_settings",
        { "stale_shift_hours" => "14" } => "invalid_policy_settings",
        { "meal_relief_minutes" => 20 } => "unknown_policy_setting",
        {} => "invalid_policy_settings"
      }.each do |attributes, code|
        expect { update(attributes) }.to raise_error(described_class::Error) { |error|
          expect([ error.code, error.status ]).to eq([ code, :unprocessable_entity ]), attributes.inspect
        }
      end
      expect { update({ "stale_shift_hours" => 20 }, expected_version: "two") }
        .to raise_error(described_class::Error, /Reload/)
      expect(TimekeepingPolicySetting.where(company_id: company.id)).to be_empty
    end

    it "has no lunch minimum setting; the only relief setting is the opt-in question (W-B1)" do
      expect(TimekeepingPolicySetting::SETTING_FIELDS.grep(/relief|qualifying|floor|minimum/)).to eq(%w[meal_relief_question])
      expect(TimekeepingPolicySetting::DEFAULTS["meal_relief_question"]).to be(false)
      expect(TimekeepingBreak::UNPAID_MEAL_MINIMUM_SECONDS).to eq(0)
    end

    it "takes the organization and company locks, then authorizes, then locks the row" do
      order = []
      allow(OrganizationLock).to receive(:acquire!).and_wrap_original do |original, *args, **kwargs|
        order << :organization
        original.call(*args, **kwargs)
      end
      authorize = lambda do |locked_company|
        order << :authorize
        expect(locked_company.id).to eq(company.id)
        actor
      end
      described_class.update!(company: company, attributes: { "stale_shift_hours" => 20 }, expected_version: 1, authorize: authorize)
      expect(order).to eq(%i[organization authorize])
    end

    it "refuses an authorizer that doesn't return a user" do
      expect do
        described_class.update!(company: company, attributes: { "stale_shift_hours" => 20 }, expected_version: 1,
          authorize: ->(_locked) { nil })
      end.to raise_error(described_class::Error) { |error| expect(error.status).to eq(:forbidden) }
    end
  end

  describe ".record_wording_approval!" do
    it "records who approved, when and the note, audits it, and can be withdrawn" do
      payload = described_class.record_wording_approval!(company: company, actor: actor, note: "  Client confirmed by phone ",
        expected_version: 1, expected_wording_revision: described_class::KIOSK_WORDING_REVISION)

      row = TimekeepingPolicySetting.find_by!(company_id: company.id)
      expect(row).to have_attributes(kiosk_wording_approved_by_user_id: actor.id, kiosk_wording_approval_note: "Client confirmed by phone",
        kiosk_wording_approved_revision: "revision-8", version: 2)
      expect(row.kiosk_wording_approved_at).to be_within(5.seconds).of(Time.current)
      expect(payload[:kiosk_wording]).to include(approved: true, approved_by: { id: actor.id, name: actor.name },
        note: "Client confirmed by phone", revision: described_class::KIOSK_WORDING_REVISION, approved_revision: "revision-8",
        required_for_switch_on: true)
      audit = audit_rows("timekeeping_policy#kiosk_wording_approved").sole
      expect(audit.metadata).to include("wording_revision" => "revision-8", "note" => "Client confirmed by phone",
        "version_from" => 1, "version_to" => 2)
      expect(audit.metadata["settings"]).to eq(TimekeepingPolicySetting::DEFAULTS)
      expect(described_class.kiosk_wording_approved_for_switch_on?(company)).to be(true)

      described_class.record_wording_approval!(company: company, actor: actor, approved: false, expected_version: 2)
      expect(row.reload).to have_attributes(kiosk_wording_approved_at: nil, kiosk_wording_approved_by_user_id: nil,
        kiosk_wording_approved_revision: nil, kiosk_wording_approval_note: nil, version: 3)
      expect(audit_rows("timekeeping_policy#kiosk_wording_approval_revoked").sole.metadata["previously_approved_at"]).to be_present
      expect(described_class.kiosk_wording_approved_for_switch_on?(company)).to be(false)
    end

    it "requires re-approval against revision-8 when only a prior revision-7 approval is recorded" do
      TimekeepingPolicySetting.create!(
        company: company,
        kiosk_wording_approved_at: 1.day.ago,
        kiosk_wording_approved_by_user: actor,
        kiosk_wording_approved_revision: "revision-7",
        kiosk_wording_approval_note: "Approved prior revision"
      )

      expect(described_class.for(company)).to have_attributes(
        kiosk_wording_approved?: false,
        kiosk_wording_approval_recorded?: true,
        kiosk_wording_approved_revision: "revision-7"
      )
      expect(described_class.kiosk_wording_approved_for_switch_on?(company)).to be(false)

      payload = described_class.payload(described_class.for(company), company: company)
      expect(payload[:kiosk_wording]).to include(
        approved: false,
        approved_revision: "revision-7",
        revision: "revision-8",
        required_for_switch_on: true
      )
    end

    it "rejects missing or stale expected_wording_revision with 409 without recording approval" do
      [ nil, "", "  ", "revision-7" ].each do |stale_revision|
        expect do
          described_class.record_wording_approval!(
            company: company,
            actor: actor,
            note: "Confirmed on stale tab",
            expected_version: 1,
            expected_wording_revision: stale_revision
          )
        end.to raise_error(described_class::Error) { |error|
          expect(error.status).to eq(:conflict)
          expect(error.code).to eq("wording_revision_changed")
          expect(error.message).to include("Reload the timekeeping policy")
        }
      end

      expect(TimekeepingPolicySetting.where(company_id: company.id)).to be_empty
      expect(audit_rows("timekeeping_policy#kiosk_wording_approved")).to be_empty
    end

    context "when the wording revision changes after an approval" do
      before do
        described_class.record_wording_approval!(company: company, actor: actor, note: "Dafne confirmed", expected_version: 1,
          expected_wording_revision: described_class::KIOSK_WORDING_REVISION)
        stub_const("Timekeeping::PolicySettings::KIOSK_WORDING_REVISION", "revision-9")
      end

      it "fails closed: the earlier approval no longer counts, and the payload names the revision on record" do
        expect(described_class.for(company)).to have_attributes(kiosk_wording_approved?: false, kiosk_wording_approval_recorded?: true,
          kiosk_wording_approved_revision: "revision-8")
        expect(described_class.kiosk_wording_approved_for_switch_on?(company)).to be(false)

        payload = described_class.payload(described_class.for(company), company: company)
        expect(payload[:kiosk_wording]).to include(approved: false, approved_revision: "revision-8", revision: "revision-9",
          required_for_switch_on: true)
      end

      it "lets the superseded approval be withdrawn, then recorded again for the new revision" do
        described_class.record_wording_approval!(company: company, actor: actor, approved: false, expected_version: 2)
        row = TimekeepingPolicySetting.find_by!(company_id: company.id)
        expect(row).to have_attributes(kiosk_wording_approved_at: nil, kiosk_wording_approved_revision: nil, version: 3)
        expect(audit_rows("timekeeping_policy#kiosk_wording_approval_revoked").sole.metadata)
          .to include("wording_revision" => "revision-9", "previously_approved_revision" => "revision-8")

        described_class.record_wording_approval!(company: company, actor: actor, expected_version: 3,
          expected_wording_revision: "revision-9")
        expect(row.reload.kiosk_wording_approved_revision).to eq("revision-9")
        expect(described_class.kiosk_wording_approved_for_switch_on?(company)).to be(true)
        expect(described_class.for(company).kiosk_wording_approved?).to be(true)
      end

      it "lets a new approval replace the superseded one without withdrawing it first" do
        described_class.record_wording_approval!(company: company, actor: actor, expected_version: 2,
          expected_wording_revision: "revision-9")
        expect(TimekeepingPolicySetting.find_by!(company_id: company.id)).to have_attributes(
          kiosk_wording_approved_revision: "revision-9", version: 3
        )
        expect(described_class.kiosk_wording_approved_for_switch_on?(company)).to be(true)
      end
    end

    it "refuses withdrawing an approval that isn't there, a long note and a stale version" do
      expect do
        described_class.record_wording_approval!(company: company, actor: actor, approved: false, expected_version: 1)
      end.to raise_error(described_class::Error, /no recorded approval/)
      expect do
        described_class.record_wording_approval!(company: company, actor: actor, note: "x" * 501, expected_version: 1,
          expected_wording_revision: described_class::KIOSK_WORDING_REVISION)
      end.to raise_error(described_class::Error, /500 characters/)
      update({ "stale_shift_hours" => 20 })
      expect do
        described_class.record_wording_approval!(company: company, actor: actor, expected_version: 1,
          expected_wording_revision: described_class::KIOSK_WORDING_REVISION)
      end.to raise_error(described_class::Error) { |error| expect(error.status).to eq(:conflict) }
    end

    it "marks the approval not required for demo companies and practice copies" do
      demo = create_live_demo_company(organization: company.organization)
      payload = described_class.payload(described_class.for(demo), company: demo)
      expect(payload[:kiosk_wording]).to include(approved: false, required_for_switch_on: false)

      practice = instance_double(Company, demo?: false, practice_copy?: true)
      expect(described_class.payload(described_class.default, company: practice)[:kiosk_wording])
        .to include(required_for_switch_on: false)
    end
  end

  describe ".payload" do
    it "returns every default and bound, the unavailable unpaid option and the version" do
      payload = described_class.payload(described_class.for(company), company: company)

      expect(payload[:defaults]).to eq(TimekeepingPolicySetting::DEFAULTS)
      expect(payload[:bounds]).to eq(
        "rest_break_minutes" => { min: 1, max: 60, unit: "minutes" },
        "long_meal_threshold_minutes" => { min: 60, max: 180, unit: "minutes" },
        "long_rest_threshold_minutes" => { min: 20, max: 60, unit: "minutes" },
        "stale_shift_hours" => { min: 13, max: 24, unit: "hours" },
        "stale_shift_post_schedule_hours" => { min: 1, max: 8, unit: "hours" },
        "unscheduled_long_shift_hours" => { min: 8, max: 23, unit: "hours" },
        "late_delivery_review_seconds" => { min: 60, max: 600, unit: "seconds" }
      )
      expect(payload[:long_break_pay_policy_options]).to eq([
        { value: "paid_until_reviewed", available: true, unavailable_reason: nil },
        { value: "unpaid_until_reviewed", available: false, unavailable_reason: TimekeepingPolicySetting::UNPAID_UNTIL_REVIEWED_UNAVAILABLE }
      ])
      expect(payload).to include(version: 1, persisted: false, meal_pay_reporting_modes: %w[separate combined])
    end
  end
end
