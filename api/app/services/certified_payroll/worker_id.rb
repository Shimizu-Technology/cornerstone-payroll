# frozen_string_literal: true

require "openssl"

module CertifiedPayroll
  # The worker identifier a certified payroll prints for a worker with no SSN
  # on file (WH-347 column 1E; SPEC §6 item 1). Payroll has no
  # company-scoped employee number, and the employees table's primary key
  # is global, so printing it would tell an agency how many employees every
  # client has and link a worker across clients. Instead the ID is a keyed
  # digest of (company, employee): "W-" and 8 Crockford base32 characters.
  #
  # Stability: the same company and employee always give the same ID while
  # secret_key_base stays the same (it does across restarts and deploys; the
  # key is derived with a dedicated salt, like TaxIdDigest). A report keeps
  # the ID it was built with in its frozen snapshot, so a rotated secret only
  # changes reports built afterwards. Different companies get unrelated IDs
  # for the same employee row, and the primary key can't be read back.
  # 40 bits make a clash within one company's workers vanishingly unlikely.
  module WorkerId
    SALT = "certified-payroll worker id v1"
    ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

    module_function

    def call(company_id:, employee_id:)
      digest = OpenSSL::HMAC.digest("SHA256", key, "company:#{Integer(company_id)}:employee:#{Integer(employee_id)}")
      bits = digest.unpack1("B40")
      "W-#{bits.scan(/.{5}/).map { |chunk| ALPHABET[chunk.to_i(2)] }.join}"
    end

    def key
      @key ||= Rails.application.key_generator.generate_key(SALT, 32)
    end
  end
end
