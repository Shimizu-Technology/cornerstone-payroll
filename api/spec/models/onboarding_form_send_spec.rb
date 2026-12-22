# frozen_string_literal: true

require "rails_helper"

RSpec.describe OnboardingFormSend do
  let(:company) { create(:company) }
  let(:staff) { create(:user, company: company, role: :admin) }
  let(:employee) { create(:employee, company: company) }

  # Only the ids matter here: the validation reads no linked row.
  def send_with(form_kind: "w4", **attributes)
    described_class.new(company_id: company.id, employee: employee, form_kind: form_kind,
      wording: form_kind == "w9" ? "w9_required" : "please_complete", status: "queued", sent_by: staff, **attributes)
  end

  def problems(record)
    record.validate
    record.errors.attribute_names
  end

  it "accepts each shape the senders write" do
    [
      send_with,
      send_with(channel: "invite", employee_account_link_id: 1),
      send_with(channel: "app_request", employee_account_link_id: 1),
      send_with(channel: "w4_link", employee_w4_invite_id: 1),
      send_with(channel: "w4_link"),
      send_with(form_kind: "w9", recipient_email_digest: "a" * 64),
      send_with(form_kind: "w9", channel: "w9_link", employee_w9_invite_id: 1, recipient_email_digest: "a" * 64)
    ].each { |record| expect(problems(record)).to be_empty, record.attributes.compact.inspect }
  end

  it "keeps W-9 links, address digests and the W-9 channel off a W-4 send" do
    expect(problems(send_with(employee_w9_invite_id: 1))).to include(:employee_w9_invite)
    expect(problems(send_with(recipient_email_digest: "a" * 64))).to include(:recipient_email_digest)
    expect(problems(send_with(channel: "w9_link"))).to include(:channel)
  end

  it "keeps W-4 links, app links and every other channel off a W-9 send" do
    expect(problems(send_with(form_kind: "w9", employee_w4_invite_id: 1, channel: "w4_link"))).to include(:employee_w4_invite)
    expect(problems(send_with(form_kind: "w9", employee_account_link_id: 1))).to include(:employee_account_link)
    %w[invite resend app_request w4_link].each do |channel|
      expect(problems(send_with(form_kind: "w9", channel: channel))).to include(:channel)
    end
  end

  it "names a W-4 link only on the w4_link channel" do
    [ nil, "invite", "resend", "app_request" ].each do |channel|
      expect(problems(send_with(channel: channel, employee_w4_invite_id: 1))).to include(:employee_w4_invite)
    end
  end

  it "never names an app link on a w4_link send" do
    expect(problems(send_with(channel: "w4_link", employee_account_link_id: 1))).to include(:employee_account_link)
    expect(problems(send_with(channel: "w4_link", employee_account_link_id: 1, employee_w4_invite_id: 1)))
      .to include(:employee_account_link)
  end
end
