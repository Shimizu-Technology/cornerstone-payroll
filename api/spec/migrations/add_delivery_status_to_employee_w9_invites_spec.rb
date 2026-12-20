# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261218235000_add_delivery_status_to_employee_w9_invites")

RSpec.describe AddDeliveryStatusToEmployeeW9Invites do
  include W9SpecHelpers

  before { stub_w9_fingerprint_key! }

  let(:company) { create(:company) }
  let(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization) }
  let(:contractor) do
    create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
      email: "migration-w9@example.test", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, w9_on_file: false)
  end

  def create_invite(token_hex:, provider_message_id: nil, delivery_status: "unknown")
    EmployeeW9Invite.create!(
      company: company,
      employee: contractor,
      invited_by: admin,
      recipient_email: contractor.email,
      email_binding_confirmed_at: Time.current,
      email_binding_confirmed_by: admin,
      token_digest: token_hex,
      status: "pending",
      expires_at: 7.days.from_now,
      provider_message_id: provider_message_id,
      delivery_status: delivery_status
    )
  end

  it "enforces valid delivery_status values and unique non-null provider_message_id at the database boundary" do
    TenantScope.with_company(company.id) do
      # Multiple NULL provider_message_id rows are allowed.
      first = create_invite(token_hex: "a" * 64, provider_message_id: nil)
      second = create_invite(token_hex: "b" * 64, provider_message_id: nil)
      expect([ first.provider_message_id, second.provider_message_id ]).to eq([ nil, nil ])

      # Non-null provider_message_id is unique.
      create_invite(token_hex: "c" * 64, provider_message_id: "re_unique_1", delivery_status: "sent")
      expect do
        EmployeeW9Invite.transaction(requires_new: true) do
          create_invite(token_hex: "d" * 64, provider_message_id: "re_unique_1", delivery_status: "sent")
        end
      end.to raise_error(ActiveRecord::RecordNotUnique, /idx_employee_w9_invites_provider_message/)

      # Invalid delivery_status is rejected by the check constraint even when bypassing validations.
      expect do
        EmployeeW9Invite.transaction(requires_new: true) do
          first.update_column(:delivery_status, "invalid_status")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /w9_invites_delivery_status_check/)
    end
  end

  it "reverts and re-applies cleanly on an isolated schema" do
    ApplicationRecord.with_connection do |connection|
      original_path = connection.schema_search_path
      schema = "w9_delivery_mig_#{SecureRandom.hex(6)}"
      connection.create_schema(schema)
      connection.schema_search_path = schema
      connection.execute("CREATE TABLE employee_w9_invites (id bigserial PRIMARY KEY)")

      migration = described_class.new
      migration.up
      expect(connection.columns(:employee_w9_invites).map(&:name)).to include(
        "provider_message_id", "delivery_status", "delivery_status_at", "bounce_type"
      )
      expect(connection.indexes(:employee_w9_invites).map(&:name)).to include("idx_employee_w9_invites_provider_message")
      expect(connection.check_constraints(:employee_w9_invites).map(&:name)).to include("w9_invites_delivery_status_check")

      migration.down
      expect(connection.columns(:employee_w9_invites).map(&:name)).to eq([ "id" ])
      expect(connection.indexes(:employee_w9_invites)).to be_empty
      expect(connection.check_constraints(:employee_w9_invites)).to be_empty

      migration.up
      expect(connection.columns(:employee_w9_invites).map(&:name)).to include("provider_message_id", "delivery_status")
    ensure
      connection.schema_search_path = original_path
      connection.drop_schema(schema, if_exists: true)
    end
  end
end
