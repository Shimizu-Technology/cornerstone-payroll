# frozen_string_literal: true

require "rails_helper"

RSpec.describe AuditLogPresenter, "forms events" do
  # Actions built with interpolation ("onboarding_form#w4_invite_#{status}").
  DYNAMIC_FORM_ACTIONS = %w[
    onboarding_form#w4_invite_sent onboarding_form#w4_invite_skipped onboarding_form#w4_invite_failed
    onboarding_form#w9_invite_sent onboarding_form#w9_invite_skipped onboarding_form#w9_invite_failed
    onboarding_form#redo_all_on onboarding_form#redo_all_off
    employee_w4#masked_copy employee_w9#masked_copy employee_w9#agency_copy employee_w9#apply_tin_read
    employee_w9#invite_bounced employee_w9#invite_complained
  ].freeze

  def literal_form_actions
    Dir[Rails.root.join("app/**/*.rb")].flat_map do |path|
      File.read(path).scan(/"((?:onboarding_form|employee_w4|employee_w9)#[a-z_]+)"/).flatten
    end.uniq
  end

  def headline(action, subject_name: "Jordan Kline")
    log = AuditLog.new(action: action, actor_name: "Dana Cruz", subject_name: subject_name,
      record_type: "Employee", record_id: 1, metadata: {})
    described_class.new(log).headline
  end

  it "labels every forms action the app records" do
    actions = (literal_form_actions + DYNAMIC_FORM_ACTIONS).uniq.sort
    expect(actions).to include("onboarding_form#batch_started", "employee_w4#link_created")

    labelled = described_class::VERBS.keys + described_class::FORM_VERBS.keys + described_class::NOTICE_OUTCOME_VERBS.keys
    unlabelled = actions.reject { |action| action.in?(labelled) }
    expect(unlabelled).to eq([])

    actions.each do |action|
      text = headline(action)
      expect(text).not_to match(/\bw[49]\b/i), "#{action} read #{text.inspect}"
      expect(text).not_to include("_")
    end
  end

  it "reads W-4 and W-9 invites in plain words" do
    expect(headline("onboarding_form#w4_invite_sent")).to eq("Dana Cruz sent a W-4 invite to Jordan Kline")
    expect(headline("onboarding_form#w9_invite_sent")).to eq("Dana Cruz sent a W-9 invite to Jordan Kline")
    expect(headline("onboarding_form#w4_invite_failed")).to eq("Dana Cruz couldn't email a W-4 invite to Jordan Kline")
  end

  it "labels W-9 notice attempts by their recorded outcome, never 'sent' for a failed or skipped one" do
    expectations = {
      "employee_w9#quarantined_notice" => "the W-9 quarantine notice for Jordan Kline",
      "employee_w9#tin_replaced_notice" => "the W-9 TIN change notice for Jordan Kline"
    }
    expectations.each do |action, rest|
      text = lambda do |outcome|
        log = AuditLog.new(action: action, actor_name: "W-9 notice", subject_name: "Jordan Kline",
          record_type: "EmployeeW9Review", record_id: 3, metadata: { "outcome" => outcome, "attempt" => 1 })
        described_class.new(log).headline
      end
      expect(text.call("sent")).to eq("W-9 notice sent #{rest}")
      expect(text.call("captured")).to eq("W-9 notice sent #{rest}")
      expect(text.call("failed")).to eq("W-9 notice couldn't send #{rest}")
      expect(text.call("skipped")).to eq("W-9 notice skipped #{rest}")
    end
  end

  it "reads a worker's own W-4 copy download without a record name after it" do
    log = AuditLog.new(action: "employee_w4#employee_copy", actor_name: "Jordan Kline",
      record_type: "EmployeeW4Signature", record_id: 9, metadata: {})
    expect(described_class.new(log).headline).to eq("Jordan Kline downloaded their W-4 copy")
  end

  it "names the form in an unlisted forms action and record type" do
    log = AuditLog.new(action: "employee_w4#future_thing", actor_name: "Dana Cruz",
      record_type: "EmployeeW4Signature", record_id: 9, metadata: {})
    expect(described_class.new(log).headline).to eq("Dana Cruz recorded “future thing” for the signed W-4")
  end

  it "names someone practicing as a worker who signs their own form once" do
    log = lambda do |subject|
      AuditLog.new(action: "employee_w9#signed", actor_name: "Jordan Kline", subject_name: subject, practice_session_id: 5,
        real_user: build(:user, name: "Dana Cruz"), record_type: "Employee", record_id: 1, metadata: {})
    end
    own = described_class.new(log.call("Jordan Kline"), staff_view: true).headline
    expect(own).to start_with("Jordan Kline (practice, by Dana Cruz) ")
    expect(own).not_to include(" for ")
    expect(own.scan("Jordan Kline").size).to eq(1)
    expect(described_class.new(log.call("Bo Tamura"), staff_view: true).headline).to end_with("for Bo Tamura")
  end
end
