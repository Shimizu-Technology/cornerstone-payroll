# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261222120000_add_w9_links_to_onboarding_form_sends")

RSpec.describe AddW9LinksToOnboardingFormSends do
  def migrate(direction)
    migration = described_class.new
    migration.suppress_messages { migration.public_send(direction) }
  end

  let(:company) { create(:company) }
  let(:staff) { create(:user, company: company, role: :admin) }

  it "reverses and reinstalls cleanly while no W-9 send exists" do
    ApplicationRecord.with_connection do |connection|
      migrate(:down)
      expect(connection.column_exists?(:onboarding_form_sends, :employee_w9_invite_id)).to be(false)
      migrate(:up)
      expect(connection.column_exists?(:onboarding_form_sends, :recipient_email_digest)).to be(true)
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "keeps a W-4 send from naming a W-9 link or address digest" do
    employee = create(:employee, company: company)
    expect do
      OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w4", wording: "please_complete",
        status: "queued", sent_by: staff, recipient_email_digest: "a" * 64)
    end.to raise_error(ActiveRecord::StatementInvalid, /onboarding_form_sends_kind_link_check/)
  end

  it "refuses to roll back once a W-9 send exists" do
    employee = create(:employee, :contractor, company: company)
    OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w9", wording: "w9_required",
      status: "queued", sent_by: staff)
    expect { migrate(:down) }.to raise_error(ActiveRecord::IrreversibleMigration, /W-9 sends/)
  end
end
