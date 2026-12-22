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
    attributes = { company_id: company.id, employee_id: employee.id, form_kind: "w4", wording: "please_complete",
      status: "queued", sent_by_id: staff.id, recipient_email_digest: "a" * 64 }
    expect(OnboardingFormSend.new(attributes)).not_to be_valid
    # Inserted directly, past the model's own check: the database refuses it too.
    expect do
      now = Time.current
      OnboardingFormSend.insert_all!([ attributes.merge(created_at: now, updated_at: now) ])
    end.to raise_error(ActiveRecord::StatementInvalid, /onboarding_form_sends_kind_link_check/)
  end

  # An owner the forced policy applies to sees no rows under another tenant's
  # scope and would drop the W-9 columns. With row_security off it fails closed.
  it "turns row security off for its check, so a NOSUPERUSER NOBYPASSRLS owner fails closed instead of seeing no rows" do
    employee = create(:employee, :contractor, company: company)
    OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w9", wording: "w9_required",
      status: "queued", sent_by: staff)
    ApplicationRecord.with_connection do |connection|
      connection.execute("ALTER TABLE onboarding_form_sends ENABLE ROW LEVEL SECURITY")
      connection.execute("ALTER TABLE onboarding_form_sends FORCE ROW LEVEL SECURITY")
      role = "w9_sends_owner_#{SecureRandom.hex(4)}"
      connection.execute("CREATE ROLE #{role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
      connection.execute("ALTER TABLE onboarding_form_sends OWNER TO #{role}")
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          connection.execute("SET LOCAL app.current_company_id = '#{company.id + 1_000_000}'")
          connection.execute("SET LOCAL ROLE #{role}")
          expect(connection.select_value("SELECT count(*) FROM onboarding_form_sends")).to eq(0)
          migrate(:down)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
      expect(connection.column_exists?(:onboarding_form_sends, :employee_w9_invite_id)).to be(true)
    end
  end

  it "refuses to roll back once a W-9 send exists" do
    employee = create(:employee, :contractor, company: company)
    OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w9", wording: "w9_required",
      status: "queued", sent_by: staff)
    expect { migrate(:down) }.to raise_error(ActiveRecord::IrreversibleMigration, /W-9 sends/)
  end
end
