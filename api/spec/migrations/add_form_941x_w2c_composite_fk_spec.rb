# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261206130000_add_form_941x_w2c_composite_fk")

RSpec.describe AddForm941xW2cCompositeFk, :ddl do
  self.use_transactional_tests = false

  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  let(:connection) { ApplicationRecord.connection }

  def fk_exists?
    connection.foreign_key_exists?(:form_941x_corrections, name: described_class::FK_NAME)
  end

  def index_exists?
    connection.index_exists?(:form_941x_corrections, name: described_class::INDEX_NAME)
  end

  it "enforces same-company composite FK and ON DELETE RESTRICT on linked_w2c_batch_id" do
    token = SecureRandom.hex(4)
    organization = nil
    company_a = nil
    company_b = nil

    TenantScope.as_system(reason: "Create composite FK migration spec fixtures") do
      organization = create(:organization, slug: "f941x-w2c-fk-#{token}")
      company_a = create(:company, organization: organization, name: "FK Alpha Co #{token}")
      company_b = create(:company, organization: organization, name: "FK Beta Co #{token}")

      batch_a = W2cCorrectionBatch.create!(
        company: company_a,
        tax_year: 2026,
        sequence_number: 1,
        target_agencies: %w[ssa drt],
        reason_summary: "Social security wage correction"
      )
      batch_b = W2cCorrectionBatch.create!(
        company: company_b,
        tax_year: 2026,
        sequence_number: 1,
        target_agencies: %w[ssa drt],
        reason_summary: "Other company batch"
      )

      correction = Form941xCorrection.create!(
        company: company_a,
        tax_year: 2026,
        quarter: 2,
        sequence_number: 1,
        process_type: "underreported",
        amendment_track: "adjustment",
        linked_w2c_batch_id: batch_a.id
      )
      expect(correction.reload.linked_w2c_batch_id).to eq(batch_a.id)

      # Cross-company link must be rejected at the database layer.
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          connection.execute(
            "UPDATE form_941x_corrections SET linked_w2c_batch_id = #{batch_b.id} WHERE id = #{correction.id}"
          )
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_form_941x_corrections_linked_w2c_batch_tenant/)

      # ON DELETE RESTRICT prevents deleting a linked W-2c batch.
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          connection.execute("DELETE FROM w2c_correction_batches WHERE id = #{batch_a.id}")
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_form_941x_corrections_linked_w2c_batch_tenant/)
    end

    expect(DatabaseIntegrity.verify!).to be(true)
  ensure
    if organization
      TenantScope.as_system(reason: "Clean composite FK migration spec fixtures") do
        Form941xCorrection.where(company_id: [ company_a&.id, company_b&.id ].compact).delete_all
        W2cCorrectionBatch.where(company_id: [ company_a&.id, company_b&.id ].compact).delete_all
        Organization.where(id: organization.id).update_all(primary_company_id: nil)
        FinanceBook.where(organization_id: organization.id).delete_all
        Company.where(id: [ company_a&.id, company_b&.id ].compact).delete_all
        Organization.where(id: organization.id).delete_all
      end
    end
  end

  it "rolls down and idempotently restores the composite FK and partial index on up" do
    ApplicationRecord.transaction do
      migration.down
      expect(fk_exists?).to be(false)
      expect(index_exists?).to be(false)

      # Second down is a no-op.
      migration.down
      expect(fk_exists?).to be(false)

      migration.up
      expect(fk_exists?).to be(true)
      expect(index_exists?).to be(true)

      # Second up is idempotent.
      migration.up
      expect(fk_exists?).to be(true)
      expect(index_exists?).to be(true)

      raise ActiveRecord::Rollback
    end

    expect(fk_exists?).to be(true)
    expect(index_exists?).to be(true)
    expect(DatabaseIntegrity.verify!).to be(true)
  end
end
