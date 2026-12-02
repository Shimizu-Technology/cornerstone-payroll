# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261202150100_create_w4_review_evidence")
require Rails.root.join("db/migrate/20261202150300_index_w4_evidence_links")

RSpec.describe CreateW4ReviewEvidence do
  include W4ReviewSpecHelpers

  it "replaces the legacy pending index with separate unique slots for W-4 and other requests" do
    ApplicationRecord.with_connection do |connection|
      legacy_name = :idx_employee_change_requests_one_pending
      staged_name = :idx_employee_change_requests_pending_other
      connection.rename_index(:employee_change_requests, legacy_name, staged_name)
      connection.add_index(:employee_change_requests, :employee_id, name: legacy_name, unique: true, where: "status = 0")

      described_class.new.send(:swap_pending_index)

      indexes = connection.indexes(:employee_change_requests).index_by(&:name)
      expect(indexes).not_to have_key(staged_name.to_s)
      expect(indexes.fetch(legacy_name.to_s)).to have_attributes(unique: true, columns: [ "employee_id" ], where: /status = 0.*request_kind.*<>.*'w4'/)
      expect(indexes.fetch("idx_employee_change_requests_one_pending_w4"))
        .to have_attributes(unique: true, columns: [ "employee_id" ], where: /status = 0.*request_kind.*=.*'w4'/)
    end
  end

  it "cannot restore a single pending slot after W-4 review evidence is in use" do
    expect { described_class.new.down }.to raise_error(ActiveRecord::IrreversibleMigration, /evidence.*retained/)
  end

  it "rejects an account link to a different worker in the same company at the database boundary" do
    company = create(:company)
    employee = create(:employee, company: company, ssn_encrypted: "900-46-1111")
    signature = e_signed_w4_evidence!(employee, signed_on: "2026-02-01")
    other_worker = create(:employee, company: company)
    other_user = create(:user, company: company, organization: company.organization, role: :portal_employee)
    wrong_link = EmployeeAccountLink.create!(company: company, employee: other_worker, user: other_user, status: "active")
    values = signature.attributes.except("id").merge("employee_account_link_id" => wrong_link.id,
      "pdf_storage_key" => "w4/spec/#{SecureRandom.uuid}.pdf")

    expect do
      EmployeeW4Signature.transaction(requires_new: true) { EmployeeW4Signature.insert_all!([ values ]) }
    end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_w4_signatures_employee_account_link/)
  end
end

RSpec.describe IndexW4EvidenceLinks do
  self.use_transactional_tests = false

  it "removes an invalid concurrent index and can rerun after all indexes are valid" do
    ApplicationRecord.with_connection do |connection|
      original_path = connection.schema_search_path
      schema = "w4_index_retry_#{SecureRandom.hex(6)}"
      connection.create_schema(schema)
      connection.schema_search_path = schema
      connection.execute(<<~SQL)
        CREATE TABLE employee_change_requests (id bigint PRIMARY KEY, employee_w4_signature_id bigint);
        CREATE TABLE employee_w4_elections (employee_change_request_id bigint);
        CREATE TABLE employee_signed_form_uploads (employee_change_request_id bigint, sha256 text);
        INSERT INTO employee_change_requests VALUES (1, 7), (2, 7);
      SQL
      index_valid = lambda do
        connection.select_value(<<~SQL)
          SELECT indisvalid FROM pg_index WHERE indexrelid = to_regclass('idx_change_requests_once_per_w4_signature')
        SQL
      end

      migration = described_class.new
      expect { migration.up }.to raise_error(ActiveRecord::RecordNotUnique)
      expect(index_valid.call).to be(false)
      connection.execute("DELETE FROM employee_change_requests WHERE id = 2")

      migration.up
      migration.up

      expect(index_valid.call).to be(true)
      expect(connection.indexes(:employee_w4_elections).map(&:name)).to eq([ "idx_w4_elections_once_per_request" ])
      expect(connection.indexes(:employee_signed_form_uploads).map(&:name)).to eq([ "idx_signed_form_uploads_request_unique_sha256" ])
    ensure
      connection.schema_search_path = original_path
      connection.drop_schema(schema, if_exists: true)
    end
  end
end
