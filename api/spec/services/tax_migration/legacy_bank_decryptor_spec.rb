# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxMigration::LegacyBankDecryptor do
  let(:decryptor) { TaxMigrationFixture.decryptor }

  it "reads legacy ciphertext, legacy plaintext and blanks in memory" do
    ciphertext = decryptor.legacy_ciphertext(TaxMigrationFixture::ENCRYPTED_ROUTING)

    expect(ciphertext).not_to include(TaxMigrationFixture::ENCRYPTED_ROUTING)
    expect(decryptor.read(ciphertext)).to eq(described_class::Result.new(TaxMigrationFixture::ENCRYPTED_ROUTING, :encrypted))
    expect(decryptor.read(" #{TaxMigrationFixture::PLAINTEXT_ACCOUNT} "))
      .to eq(described_class::Result.new(TaxMigrationFixture::PLAINTEXT_ACCOUNT, :plaintext))
    expect(decryptor.read(nil).kind).to eq(:blank)
    expect(decryptor.read("  ").kind).to eq(:blank)
  end

  it "derives keys exactly as the legacy app did, so its Active Record ciphertext decrypts" do
    legacy_app = ActiveRecord::Encryption::DerivedSecretKeyProvider.new(
      TaxMigrationFixture::LEGACY_PRIMARY_KEY,
      key_generator: Class.new(ActiveRecord::Encryption::KeyGenerator) do
        def key_derivation_salt = TaxMigrationFixture::LEGACY_SALT
      end.new(hash_digest_class: OpenSSL::Digest::SHA256)
    )
    ciphertext = ActiveRecord::Encryption::Encryptor.new.encrypt(TaxMigrationFixture::ENCRYPTED_ACCOUNT, key_provider: legacy_app)

    expect(decryptor.read(ciphertext).value).to eq(TaxMigrationFixture::ENCRYPTED_ACCOUNT)
  end

  it "refuses ciphertext from other keys without naming any value or key" do
    payroll_ciphertext = TaxClient.new.tap { |client| client.bank_account_number = TaxMigrationFixture::ENCRYPTED_ACCOUNT }
      .ciphertext_for(:bank_account_number)
    wrong = described_class.new(primary_keys: [ "another-synthetic-key-0001" ], key_derivation_salt: "another-synthetic-salt")

    [ payroll_ciphertext, decryptor.legacy_ciphertext(TaxMigrationFixture::ENCRYPTED_ACCOUNT) ].zip([ decryptor, wrong ])
      .each do |ciphertext, reader|
        expect { reader.read(ciphertext) }.to raise_error(TaxMigration::DecryptionFailed) do |error|
          expect(error.message).not_to include(TaxMigrationFixture::ENCRYPTED_ACCOUNT)
          expect(error.message).not_to include(TaxMigrationFixture::LEGACY_PRIMARY_KEY)
        end
      end
  end

  it "refuses tampered legacy ciphertext without chaining the cipher's own error" do
    envelope = JSON.parse(decryptor.legacy_ciphertext(TaxMigrationFixture::ENCRYPTED_ROUTING))
    envelope["p"] = Base64.strict_encode64("tampered-synthetic-payload")

    expect { decryptor.read(envelope.to_json) }.to raise_error(TaxMigration::DecryptionFailed) do |error|
      expect(error.cause).to be_nil
    end
  end

  it "never shows its keys" do
    [ decryptor.inspect, decryptor.to_s ].each do |shown|
      expect(shown).not_to include(TaxMigrationFixture::LEGACY_PRIMARY_KEY, TaxMigrationFixture::LEGACY_SALT)
      expect(shown).to include("[FILTERED]")
    end
    expect { described_class.new(primary_keys: [], key_derivation_salt: "salt") }.to raise_error(ArgumentError)
  end
end
