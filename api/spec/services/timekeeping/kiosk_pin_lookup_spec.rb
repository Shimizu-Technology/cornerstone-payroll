# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::KioskPinLookup do
  let(:organization) { create(:organization) }
  let(:company) do
    create(:company, organization: organization, name: "PIN Lookup Demo", payroll_environment: "live", demo: true,
      subdomain_slug: "pin-lookup-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "pin-lookup" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company) }
  let(:verifier) { Timekeeping::KioskPinVerifier.hash_pin("482916") }

  # A random source that hands out the given numbers in order.
  def scripted(*numbers)
    queue = numbers.dup
    Object.new.tap { |source| source.define_singleton_method(:random_number) { |_limit| queue.shift || raise("out of numbers") } }
  end

  def credential!(pin:, version: 1, code: "C#{SecureRandom.hex(2).upcase}", status: "active")
    employee = create(:employee, company: company, department: nil)
    TenantScope.with_company(company.id) do
      subject = TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
      TimekeepingKioskWorkerCredential.create!(company: company, clock_subject: subject, employee: employee, worker_code: code,
        pin_verifier: verifier, status: status, configured_by_user: admin, configured_at: Time.current,
        disabled_at: status == "disabled" ? Time.current : nil, disabled_by_user: status == "disabled" ? admin : nil,
        pin_lookup_digest: described_class.compute(pin, company_id: company.id, version: version), pin_lookup_key_version: version)
    end
  end

  it "computes a kiosk-pin digest per company and version through KioskLookupKey" do
    digest = described_class.compute("246810", company_id: company.id)
    expect(digest).to eq(Timekeeping::KioskLookupKey.digest(purpose: "kiosk-pin", company_id: company.id, value: "246810", version: 1))
    expect(described_class.compute("246810", company_id: company.id, version: 2)).not_to eq(digest)
    expect(Timekeeping::KioskLookupKey.digest(purpose: "kiosk-code", company_id: company.id, value: "246810")).not_to eq(digest)
  end

  it "treats all-same digits and straight runs up or down as weak" do
    %w[000000 111111 999999 012345 123456 456789 987654 543210].each { |pin| expect(described_class.weak?(pin)).to be(true), pin }
    %w[246810 135792 112233 901234 123465].each { |pin| expect(described_class.weak?(pin)).to be(false), pin }
  end

  it "never yields a weak PIN and redraws one already used under any live key version" do
    TenantScope.with_company(company.id) do
      credential!(pin: "246810", version: 2)
      # A disabled credential's PIN is dead and may be drawn again.
      credential!(pin: "975318", status: "disabled")
      expect(described_class.live_versions(company.id)).to eq([ 1, 2 ])

      source = scripted(111_111, 123_456, 654_321, 246_810, 975_318)
      expect(described_class.generate!(company_id: company.id, random: source)).to eq("975318")

      source = scripted(7, 135_792)
      expect(described_class.generate!(company_id: company.id, random: source)).to eq("000007")
    end
  end

  it "gives up after a bounded number of draws" do
    TenantScope.with_company(company.id) do
      stub_const("#{described_class}::MAX_DRAWS", 3)
      expect { described_class.generate!(company_id: company.id, random: scripted(111_111, 222_222, 333_333)) }
        .to raise_error(described_class::GenerationFailed)
    end
  end

  it "lets the unique index refuse a duplicate active digest within a version, not across versions or once disabled" do
    TenantScope.with_company(company.id) do
      credential!(pin: "246810")
      expect { ActiveRecord::Base.transaction(requires_new: true) { credential!(pin: "246810") } }
        .to raise_error(ActiveRecord::RecordNotUnique, /idx_tk_kiosk_creds_pin_lookup/)
      expect { credential!(pin: "246810", version: 2) }.not_to raise_error
      expect { credential!(pin: "135792", status: "disabled") && credential!(pin: "135792") }.not_to raise_error
    end
  end

  it "keeps a digest and its key version together and well formed under the check constraints" do
    TenantScope.with_company(company.id) do
      credential = credential!(pin: "246810")
      [
        { pin_lookup_digest: nil },
        { pin_lookup_key_version: nil },
        { pin_lookup_digest: "Z" * 64 },
        { pin_lookup_digest: "a" * 63 },
        { pin_lookup_key_version: 0 }
      ].each do |change|
        expect do
          ActiveRecord::Base.transaction(requires_new: true) { credential.update_columns(change) }
        end.to raise_error(ActiveRecord::StatementInvalid, /tk_kiosk_creds_lookup/), change.inspect
      end
      expect { credential.update_columns(pin_lookup_digest: nil, pin_lookup_key_version: nil) }.not_to raise_error
    end
  end

  describe "KioskLookupKey.required_versions" do
    it "includes every version an active credential's PIN uses, even with the switch off" do
      TenantScope.with_company(company.id) do
        credential!(pin: "246810", version: 3)
        credential!(pin: "135792", version: 4, status: "disabled")
      end
      expect(Timekeeping::KioskLookupKey.required_versions).to eq([ 1, 3 ])
    end
  end
end
