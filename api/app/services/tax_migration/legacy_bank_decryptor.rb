# frozen_string_literal: true

module TaxMigration
  # Reads a cornerstone-tax refund bank value (clients.bank_*_encrypted) in
  # memory (#994). The legacy app encrypted those columns with Active Record
  # Encryption when its keys were set, and stored them as plaintext when they
  # weren't, so a snapshot can hold both. read returns [value, kind] with kind
  # :encrypted, :plaintext or :blank; the caller writes the value through
  # Payroll's own encrypted attributes and drops it.
  #
  # The legacy keys come only from the caller (an escrowed key provider in
  # p4.07, a synthetic keyset in tests), are derived in memory exactly as the
  # legacy app derived them, and never appear in inspect, logs or errors.
  class LegacyBankDecryptor
    Result = Data.define(:value, :kind)

    # The legacy app runs config.load_defaults 8.1, so its derived keys use
    # SHA256 like Payroll's.
    def initialize(primary_keys:, key_derivation_salt:, hash_digest_class: OpenSSL::Digest::SHA256)
      passwords = Array(primary_keys).map(&:to_s).compact_blank
      raise ArgumentError, "Legacy encryption keys are required" if passwords.empty? || key_derivation_salt.to_s.empty?

      length = ActiveRecord::Encryption.cipher.key_length
      keys = passwords.map do |password|
        secret = ActiveSupport::KeyGenerator.new(password, hash_digest_class: hash_digest_class)
          .generate_key(key_derivation_salt.to_s, length)
        ActiveRecord::Encryption::Key.new(secret)
      end
      @key_provider = ActiveRecord::Encryption::KeyProvider.new(keys)
      @encryptor = ActiveRecord::Encryption::Encryptor.new
    end

    def read(value)
      return Result.new(nil, :blank) if value.nil? || value.to_s.strip.empty?
      return Result.new(value.to_s.strip, :plaintext) unless @encryptor.encrypted?(value)

      Result.new(@encryptor.decrypt(value, key_provider: @key_provider), :encrypted)
    rescue ActiveRecord::Encryption::Errors::Base
      # Decryption, Encoding or EncryptedContentIntegrity; cause: nil keeps
      # the ciphertext's own error off the chain.
      raise DecryptionFailed, "A legacy bank value could not be decrypted with the legacy keys", cause: nil
    end

    # Encrypts value the way the legacy app stored it. Only the synthetic
    # fixture calls this, to build encrypted legacy rows.
    def legacy_ciphertext(value)
      @encryptor.encrypt(value.to_s, key_provider: @key_provider)
    end

    def inspect
      "#<#{self.class.name} keys=[FILTERED]>"
    end
    alias to_s inspect
  end
end
