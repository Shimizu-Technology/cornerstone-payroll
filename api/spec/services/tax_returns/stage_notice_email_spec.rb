# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxReturns::StageNoticeEmail do
  def stage(**attributes)
    TaxWorkflowStage.new({ name: "Custom", portal_action_kind: "none" }.merge(attributes))
  end

  it "picks the email by the stage's default key, then its portal action, then the plain update" do
    expect(described_class.template_for(stage(platform_default_key: "ready_to_sign"))).to eq("ready_to_sign")
    expect(described_class.template_for(stage(platform_default_key: "in_review"))).to eq("update")
    expect(described_class.template_for(stage(portal_action_kind: "documents_needed"))).to eq("documents_pending")
    expect(described_class.template_for(stage)).to eq("update")
  end

  it "renders every preview email, linking the portal only when there is one" do
    messages = TaxReturns::StageNoticeEmailPreview.messages
    expect(messages.keys).to include("intake_received", "documents_pending", "ready_to_sign", "filing", "ready_for_pickup", "update")
    messages.each do |name, message|
      text = message.payload(to: "client@example.test")[:text]
      expect(text).not_to match(/\d{3}-\d{2}-\d{4}/)
      if name.end_with?("no_portal") || name.start_with?("ready_for_pickup")
        expect(text).not_to include("http")
        expect(text).to include("671-555-0100 (Mon–Fri, 8am to 5pm)")
      else
        expect(text).to include("Open my client portal: https://harbor-tax.example.test")
      end
    end
    expect(messages.fetch("ready_for_pickup_balance_due").payload(to: "client@example.test")[:text]).to include("$150.00")
    expect(messages.fetch("ready_for_pickup").payload(to: "client@example.test")[:text]).not_to include("$")
  end
end
