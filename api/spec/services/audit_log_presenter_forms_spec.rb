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

    unlabelled = actions.reject { |action| described_class::VERBS.key?(action) || described_class::FORM_VERBS.key?(action) }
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

  it "reads a worker's own W-4 copy download without a record name after it" do
    log = AuditLog.new(action: "employee_w4#employee_copy", actor_name: "Jordan Kline",
      record_type: "EmployeeW4Signature", record_id: 9, metadata: {})
    expect(described_class.new(log).headline).to eq("Jordan Kline downloaded their W-4 copy")
  end

  it "names the form in an unlisted forms action and record type" do
    log = AuditLog.new(action: "employee_w4#future_thing", actor_name: "Dana Cruz",
      record_type: "EmployeeW4Signature", record_id: 9, metadata: {})
    expect(described_class.new(log).headline).to eq("Dana Cruz future thing employee W-4 signature record")
  end
end
