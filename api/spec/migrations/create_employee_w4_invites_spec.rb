# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261222120000_add_w9_links_to_onboarding_form_sends")
require Rails.root.join("db/migrate/20261222130000_create_employee_w4_invites")

RSpec.describe CreateEmployeeW4Invites do
  def migrate(migration, direction)
    migration.suppress_messages { migration.public_send(direction) }
  end

  def channel_check(connection)
    connection.select_value(<<~SQL)
      SELECT pg_get_constraintdef(oid) FROM pg_constraint
      WHERE conrelid = 'onboarding_form_sends'::regclass AND conname = 'onboarding_form_sends_channel_check'
    SQL
  end

  let(:company) { create(:company) }
  let(:staff) { create(:user, company: company, role: :admin) }
  let(:employee) { create(:employee, company: company) }

  # Inserted directly: the W-9 case needs a W-4 link on a contractor, which
  # the model refuses, so only the database's checks are in play.
  def w4_link!(worker = employee)
    now = Time.current
    id = EmployeeW4Invite.insert_all!([ {
      company_id: company.id, employee_id: worker.id, invited_by_id: staff.id, recipient_email: "worker@example.test",
      token_digest: EmployeeW4Invite.digest_token(SecureRandom.urlsafe_base64(32)), status: "pending",
      expires_at: 14.days.from_now, created_at: now, updated_at: now
    } ], returning: :id).rows.dig(0, 0)
    EmployeeW4Invite.find(id)
  end

  def app_link!(worker = employee)
    user = create(:user, company: company, organization: company.organization, role: :portal_employee)
    EmployeeAccountLink.create!(company: company, employee: worker, user: user, status: "active")
  end

  def queued_send!(form_kind: "w4", worker: employee)
    OnboardingFormSend.create!(company_id: company.id, employee: worker, form_kind: form_kind,
      wording: form_kind == "w9" ? "w9_required" : "please_complete", status: "queued", sent_by: staff)
  end

  # update_columns skips the model's validations, so only the database decides.
  def write!(send, **columns)
    OnboardingFormSend.transaction(requires_new: true) { send.update_columns(columns) }
  end

  # install_rls_policies enforces the new table only where the database
  # already enforces company RLS (non_employee_checks is the marker).
  [ false, true ].each do |enforced|
    it "rolls back and reinstalls with company RLS enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE non_employee_checks ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE non_employee_checks FORCE ROW LEVEL SECURITY")
        else
          connection.execute("ALTER TABLE non_employee_checks NO FORCE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE non_employee_checks DISABLE ROW LEVEL SECURITY")
        end
        migration = described_class.new
        migrate(migration, :down)
        expect(connection.table_exists?(:employee_w4_invites)).to be(false)
        expect(connection.column_exists?(:onboarding_form_sends, :employee_w4_invite_id)).to be(false)
        expect(connection.column_exists?(:onboarding_form_settings, :w4_link_delivery)).to be(false)
        # Back to the bulk W-9 migration's channel list, w9_link and all.
        expect(channel_check(connection)).to include("w9_link")
        expect(channel_check(connection)).not_to include("w4_link")

        migrate(migration, :up)
        expect(connection.table_exists?(:employee_w4_invites)).to be(true)
        expect(channel_check(connection)).to include("w9_link", "w4_link")
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        status = RlsDatabase.table_status(connection).find { |row| row.fetch("table") == "employee_w4_invites" }
        expect(status).to include("policy" => true, "enabled" => enforced, "forced" => enforced)
      end
    end
  end

  it "restores the channel list from before bulk W-9 when that migration is rolled back too" do
    ApplicationRecord.with_connection do |connection|
      w4 = described_class.new
      w9 = AddW9LinksToOnboardingFormSends.new
      migrate(w4, :down)
      migrate(w9, :down)
      migrate(w4, :up)
      migrate(w4, :down)
      expect(channel_check(connection)).to include("app_request")
      expect(channel_check(connection)).not_to include("w9_link")
      migrate(w9, :up)
      migrate(w4, :up)
      expect(channel_check(connection)).to include("w9_link", "w4_link")
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "refuses to roll back once a W-4 link exists" do
    w4_link!
    expect { migrate(described_class.new, :down) }.to raise_error(ActiveRecord::IrreversibleMigration, /W-4 links must be retained/)
    expect(ActiveRecord::Base.connection.table_exists?(:employee_w4_invites)).to be(true)
  end

  it "allows every channel the two send kinds use" do
    w4_send = queued_send!
    w9_send = queued_send!(form_kind: "w9", worker: create(:employee, :contractor, company: company))
    expect { write!(w4_send, channel: "w4_link", employee_w4_invite_id: w4_link!.id) }.not_to raise_error
    %w[invite resend app_request].each do |channel|
      expect { write!(queued_send!(worker: create(:employee, company: company)), channel: channel) }.not_to raise_error
    end
    expect { write!(w9_send, channel: "w9_link") }.not_to raise_error
    expect { write!(queued_send!, channel: "paper") }.to raise_error(ActiveRecord::StatementInvalid, /onboarding_form_sends_channel_check/)
  end

  # Three-valued logic: a NULL channel must not let a W-4 link through.
  it "refuses a send that names a W-4 link without the w4_link channel" do
    send = queued_send!
    link = w4_link!
    [ nil, "invite", "resend", "app_request" ].each do |channel|
      expect { write!(send, channel: channel, employee_w4_invite_id: link.id) }
        .to raise_error(ActiveRecord::StatementInvalid, /onboarding_form_sends_channel_check/)
    end
    expect(send.reload.employee_w4_invite_id).to be_nil
  end

  it "refuses a w4_link send that also names an app link, with or without a W-4 link" do
    send = queued_send!
    account_link = app_link!
    expect { write!(send, channel: "w4_link", employee_account_link_id: account_link.id) }
      .to raise_error(ActiveRecord::StatementInvalid, /onboarding_form_sends_channel_check/)
    expect { write!(send, channel: "w4_link", employee_account_link_id: account_link.id, employee_w4_invite_id: w4_link!.id) }
      .to raise_error(ActiveRecord::StatementInvalid, /onboarding_form_sends_channel_check/)
  end

  it "refuses a W-9 send that names a W-4 link" do
    contractor = create(:employee, :contractor, company: company)
    send = queued_send!(form_kind: "w9", worker: contractor)
    link = w4_link!(contractor)
    [ nil, "w9_link", "w4_link" ].each do |channel|
      expect { write!(send, channel: channel, employee_w4_invite_id: link.id) }
        .to raise_error(ActiveRecord::StatementInvalid, /onboarding_form_sends_(channel|kind_link)_check/)
    end
  end
end
