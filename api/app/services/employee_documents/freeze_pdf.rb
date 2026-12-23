# frozen_string_literal: true

module EmployeeDocuments
  class FreezePdf
    # The caller owns the source lock and transaction. A tax form's source is
    # the employee, with its tax_year and tax_form: a W-2GU copy (M4-5) or a
    # contractor's 1099-NEC Copy B.
    def self.call(bytes:, source:, posted_at:, revision:, predecessor: nil, payment_line: nil, payroll_facts: nil, tax_year: nil)
      source_name = source.model_name.singular
      digest = Digest::SHA256.hexdigest(bytes)
      key = storage_key(source: source, revision: revision, digest: digest, tax_year: tax_year)
      if block_given?
        key = key.sub(/\.pdf\z/, "-#{SecureRandom.uuid}.pdf")
        yield key
      end
      document = EmployeeDocument.create!(
        source_name => source, company_id: source.company_id, revision: revision, tax_year: tax_year,
        storage_key: key, sha256: digest, posted_at: posted_at,
        **(payroll_facts || {}), payment_line: payment_line, corrected: predecessor.present?, replaces_document: predecessor
      )
      R2StorageService.new.upload(key, bytes, content_type: "application/pdf")
      document
    end

    # Call outside the write transaction so no lock is held while storage
    # is slow. record_staged! then writes
    # the row; a staged file whose row never commits is the caller's to
    # remove (remove_uncommitted_object).
    Staged = Struct.new(:key, :sha256, keyword_init: true)

    def self.stage(bytes:, source:, revision:, tax_year: nil, tax_form: nil)
      digest = Digest::SHA256.hexdigest(bytes)
      key = storage_key(source: source, revision: revision, digest: digest, tax_year: tax_year, tax_form: tax_form)
        .sub(/\.pdf\z/, "-#{SecureRandom.uuid}.pdf")
      R2StorageService.new.upload(key, bytes, content_type: "application/pdf")
      Staged.new(key: key, sha256: digest)
    rescue StandardError
      remove_uncommitted_object(key) if key
      raise
    end

    def self.record_staged!(staged, source:, posted_at:, revision:, payroll_facts: nil, tax_year: nil, tax_form: nil, predecessor: nil, payment_line: nil)
      EmployeeDocument.create!(
        source.model_name.singular => source, company_id: source.company_id, revision: revision, tax_year: tax_year, tax_form: tax_form,
        storage_key: staged.key, sha256: staged.sha256, posted_at: posted_at, **(payroll_facts || {}),
        payment_line: payment_line, corrected: predecessor.present?, replaces_document: predecessor
      )
    end

    def self.storage_key(source:, revision:, digest:, tax_year: nil, tax_form: nil)
      folder = "#{source.model_name.singular}_#{source.id}#{"/#{tax_form || EmployeeDocument::W2GU}_#{tax_year}" if tax_year}"
      StagingStoragePolicy.new_key("employee_documents/company_#{source.company_id}/#{folder}/#{revision}-#{digest}.pdf")
    end

    def self.remove_uncommitted_object(key)
      R2StorageService.new.delete(key)
    rescue StandardError => error
      Rails.logger.error("Employee document rollback cleanup failed (#{error.class})")
      Rails.error.report(error, handled: true)
    end
  end
end
