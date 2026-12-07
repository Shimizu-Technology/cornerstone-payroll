# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::KioskPinVerifier do
  it "answers false from the dummy derivation when scrypt fails, as verify_pin does" do
    verifier = described_class.hash_pin("2468")
    allow(OpenSSL::KDF).to receive(:scrypt).and_raise(OpenSSL::KDF::KDFError, "memory limit exceeded")

    expect(described_class.dummy_verify!).to be(false)
    expect(described_class.verify_pin("2468", verifier)).to be(false)
  end
end
