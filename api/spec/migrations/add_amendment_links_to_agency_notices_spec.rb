# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261206120000_add_amendment_links_to_agency_notices")

RSpec.describe AddAmendmentLinksToAgencyNotices, :ddl do
  self.use_transactional_tests = false

  let(:migration) { described_class.new }
  let(:connection) { ApplicationRecord.connection }

  def run_transactional(direction)
    ApplicationRecord.transaction do
      migration.suppress_messages { migration.public_send(direction) }
    end
  end

  def ensure_migration_up!
    run_transactional(:up) unless connection.column_exists?(:agency_notices, :linked_w2c_batch_id)
    AgencyNotice.reset_column_information
  end

  after do
    ensure_migration_up!
  end

  it "rolls down and back up cleanly when no amendment links exist" do
    run_transactional(:down)

    expect(connection.column_exists?(:agency_notices, :linked_w2c_batch_id)).to be(false)
    expect(connection.column_exists?(:agency_notices, :linked_form_941x_id)).to be(false)
    expect(connection.index_exists?(:agency_notices, name: :idx_agency_notices_company_w2c_batch)).to be(false)
    expect(connection.index_exists?(:agency_notices, name: :idx_agency_notices_company_form_941x)).to be(false)
    fk_names = connection.foreign_keys(:agency_notices).map(&:name)
    expect(fk_names).not_to include("fk_agency_notices_w2c_batch_tenant", "fk_agency_notices_form_941x_tenant")

    run_transactional(:up)
    AgencyNotice.reset_column_information

    expect(connection.column_exists?(:agency_notices, :linked_w2c_batch_id)).to be(true)
    expect(connection.column_exists?(:agency_notices, :linked_form_941x_id)).to be(true)
    expect(connection.index_exists?(:agency_notices, name: :idx_agency_notices_company_w2c_batch)).to be(true)
    expect(connection.index_exists?(:agency_notices, name: :idx_agency_notices_company_form_941x)).to be(true)
    restored_fk_names = connection.foreign_keys(:agency_notices).map(&:name)
    expect(restored_fk_names).to include("fk_agency_notices_w2c_batch_tenant", "fk_agency_notices_form_941x_tenant")
    expect(DatabaseIntegrity.verify!).to be(true)
  end

  it "enforces composite tenant FKs, restricts parent deletes, and blocks rollback when linked rows exist" do
    organization = nil
    company_a = nil
    company_b = nil
    admin = nil
    w2c_a = nil
    w2c_b = nil
    f941x_a = nil
    f941x_b = nil
    notice_a = nil

    TenantScope.as_system(reason: "Create amendment-link migration FK fixtures") do
      token = SecureRandom.hex(4)
      organization = create(:organization, slug: "an-link-mig-#{token}", client_limit: 5)
      company_a = create(:company, organization: organization, name: "Notice Link Co A #{token}")
      company_b = create(:company, organization: organization, name: "Notice Link Co B #{token}")
      admin = create(:user, role: :org_admin, organization: organization, company: company_a, email: "an-link-#{token}@example.test")

      w2c_a = W2cCorrectionBatch.create!(company: company_a, tax_year: 2025, sequence_number: 1)
      w2c_b = W2cCorrectionBatch.create!(company: company_b, tax_year: 2025, sequence_number: 1)
      f941x_a = Form941xCorrection.create!(
        company: company_a, tax_year: 2026, quarter: 2, sequence_number: 1,
        process_type: "underreported", amendment_track: "adjustment"
      )
      f941x_b = Form941xCorrection.create!(
        company: company_b, tax_year: 2026, quarter: 2, sequence_number: 1,
        process_type: "underreported", amendment_track: "adjustment"
      )
      notice_a = AgencyNotice.create!(
        company: company_a,
        created_by: admin,
        agency: "irs",
        notice_code: "CP161",
        title: "Form 941 Q2 discrepancy",
        tax_year: 2026,
        quarter: 2,
        notice_date: PayrollBusinessClock.today - 5,
        received_on: PayrollBusinessClock.today - 2
      )

      # Direct SQL cross-company W-2c FK must fail
      expect do
        ApplicationRecord.transaction do
          connection.execute(
            "UPDATE agency_notices SET linked_w2c_batch_id = #{w2c_b.id} WHERE id = #{notice_a.id}"
          )
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_agency_notices_w2c_batch_tenant/)

      # Direct SQL cross-company Form 941-X FK must fail
      expect do
        ApplicationRecord.transaction do
          connection.execute(
            "UPDATE agency_notices SET linked_form_941x_id = #{f941x_b.id} WHERE id = #{notice_a.id}"
          )
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_agency_notices_form_941x_tenant/)

      # Same-company links succeed
      ApplicationRecord.transaction do
        connection.execute(
          "UPDATE agency_notices SET linked_w2c_batch_id = #{w2c_a.id}, linked_form_941x_id = #{f941x_a.id} WHERE id = #{notice_a.id}"
        )
      end
      expect(notice_a.reload).to have_attributes(linked_w2c_batch_id: w2c_a.id, linked_form_941x_id: f941x_a.id)

      # Deleting linked parents is blocked by ON DELETE RESTRICT
      expect do
        ApplicationRecord.transaction do
          connection.execute("DELETE FROM w2c_correction_batches WHERE id = #{w2c_a.id}")
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_agency_notices_w2c_batch_tenant/)

      expect do
        ApplicationRecord.transaction do
          connection.execute("DELETE FROM form_941x_corrections WHERE id = #{f941x_a.id}")
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_agency_notices_form_941x_tenant/)

      # Rollback guard blocks #down when linked_w2c_batch_id or linked_form_941x_id is populated
      expect { run_transactional(:down) }.to raise_error(ActiveRecord::IrreversibleMigration, /amendment links must be retained/i)
      expect(connection.column_exists?(:agency_notices, :linked_w2c_batch_id)).to be(true)
      expect(connection.column_exists?(:agency_notices, :linked_form_941x_id)).to be(true)

      # Even if only linked_form_941x_id is populated, rollback guard still blocks #down
      ApplicationRecord.transaction do
        connection.execute("UPDATE agency_notices SET linked_w2c_batch_id = NULL WHERE id = #{notice_a.id}")
      end
      expect { run_transactional(:down) }.to raise_error(ActiveRecord::IrreversibleMigration, /amendment links must be retained/i)
    end
  ensure
    if organization&.persisted?
      TenantScope.as_system(reason: "Clean amendment-link migration FK fixtures") do
        ApplicationRecord.transaction do
          AgencyNotice.where(company_id: [ company_a&.id, company_b&.id ].compact).delete_all
          W2cCorrectionBatch.where(company_id: [ company_a&.id, company_b&.id ].compact).delete_all
          Form941xCorrection.where(company_id: [ company_a&.id, company_b&.id ].compact).delete_all
          with_audit_log_owner_escape_hatch { AuditLog.where(organization_id: organization.id).delete_all }
          User.where(organization_id: organization.id).delete_all
          Organization.where(id: organization.id).update_all(primary_company_id: nil)
          FinanceBook.where(organization_id: organization.id).delete_all
          Company.where(organization_id: organization.id).delete_all
          Organization.where(id: organization.id).delete_all
        end
      end
    end
  end
end
