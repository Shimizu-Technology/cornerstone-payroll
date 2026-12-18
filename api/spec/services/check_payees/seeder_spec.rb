# frozen_string_literal: true

require "rails_helper"

RSpec.describe CheckPayees::Seeder do
  let(:company) { create(:company) }
  let(:other_company) { create(:company) }
  let(:seeder) { described_class.new(company: company) }

  def payment(payable_to, check_type: "grt", company: self.company, **attrs)
    create(:non_employee_check, { company: company, payable_to: payable_to, check_type: check_type }.merge(attrs))
  end

  it "suggests names with 2 or more active, non-contractor payments, normalizing case and whitespace" do
    payment("Treasurer of Guam")
    payment("TREASURER OF GUAM ", check_type: "tax_deposit", payment_period_type: "none")
    payment("Treasurer  of Guam")
    payment("Treasurer of Guan") # a one-off typo stays out
    payment("Island Supply", check_type: "vendor", payment_period_type: "none")

    expect(seeder.candidates.map(&:to_h)).to eq([
      { name: "Treasurer of Guam", payments: 3, default_check_type: "grt" }
    ])
  end

  it "counts only active payments and leaves out contractor payments" do
    payment("Guam Power Authority", check_type: "vendor", payment_period_type: "none")
    payment("Guam Power Authority", check_type: "vendor", payment_period_type: "none", voided: true, voided_at: Time.current)
    superseded = payment("Guam Power Authority", check_type: "vendor", payment_period_type: "none")
    allow(NonEmployeeCheckSupersession).to receive(:select).with(:non_employee_check_id)
      .and_return(NonEmployeeCheck.where(id: superseded.id).select(:id))
    2.times { payment("Pat Contractor", check_type: "contractor", payment_period_type: "none") }

    expect(seeder.candidates).to be_empty
  end

  it "uses only this company's payments" do
    2.times { payment("Treasurer of Guam", company: other_company) }
    payment("Treasurer of Guam")

    expect(seeder.candidates).to be_empty
  end

  it "previews without saving, saves with apply, and adds nothing on a rerun" do
    2.times { payment("Treasurer of Guam") }
    2.times { payment("Island Supply", check_type: "vendor", payment_period_type: "none") }

    expect(seeder.call.except(:candidates)).to eq(created: [ "Island Supply", "Treasurer of Guam" ], existing: [], invalid: [])
    expect(CheckPayee.count).to eq(0)

    expect { seeder.call(apply: true) }.to change(CheckPayee, :count).by(2).and change(AuditLog.where(action: "check_payees.seeded"), :count).by(1)
    expect(CheckPayee.find_by(name: "Treasurer of Guam")).to have_attributes(company_id: company.id, default_check_type: "grt", active: true)

    expect { seeder.call(apply: true) }.not_to change(CheckPayee, :count)
    expect(seeder.call(apply: true).except(:candidates)).to eq(created: [], existing: [ "Island Supply", "Treasurer of Guam" ], invalid: [])
  end

  it "leaves a deactivated or renamed-to-match saved payee as it is" do
    2.times { payment("Treasurer of Guam") }
    CheckPayee.create!(company: company, name: "treasurer of guam", active: false, deactivated_at: Time.current)

    expect(seeder.call(apply: true).except(:candidates)).to eq(created: [], existing: [ "Treasurer of Guam" ], invalid: [])
    expect(CheckPayee.sole).to have_attributes(name: "treasurer of guam", active: false)
  end

  it "reports a name too long to save separately, in the preview and on apply, and still saves the valid names" do
    long_name = "A#{'b' * 255}"
    expect(long_name.length).to eq(256)
    2.times { payment(long_name, check_type: "vendor", payment_period_type: "none") }
    2.times { payment("Treasurer of Guam") }
    invalid = [ { name: long_name, payments: 2, errors: [ "Name is too long (maximum is 255 characters)" ] } ]

    expect(seeder.call.except(:candidates)).to eq(created: [ "Treasurer of Guam" ], existing: [], invalid: invalid)
    expect(CheckPayee.count).to eq(0)

    expect { expect(seeder.call(apply: true).except(:candidates)).to eq(created: [ "Treasurer of Guam" ], existing: [], invalid: invalid) }
      .to change(CheckPayee, :count).by(1)
    expect(CheckPayee.pluck(:name)).to eq([ "Treasurer of Guam" ])
    expect(AuditLog.where(action: "check_payees.seeded").sole.metadata).to include(
      "created" => [ "Treasurer of Guam" ], "invalid" => [ include("name" => long_name, "payments" => 2) ]
    )
  end

  it "returns the candidates it read under the lock, reading them once" do
    2.times { payment("Treasurer of Guam") }
    3.times { payment("Island Supply", check_type: "vendor", payment_period_type: "none") }
    expect(seeder).to receive(:candidates).once.and_call_original

    result = seeder.call(apply: true)

    expect(result[:candidates].map(&:to_h)).to eq([
      { name: "Island Supply", payments: 3, default_check_type: "vendor" },
      { name: "Treasurer of Guam", payments: 2, default_check_type: "grt" }
    ])
    expect(AuditLog.where(action: "check_payees.seeded").sole.metadata.keys).to contain_exactly("created", "existing", "invalid")
  end

  it "takes the check write lock: organization before company" do
    2.times { payment("Treasurer of Guam") }
    expect(CheckWriteLock).to receive(:lock!).with(company_id: company.id).and_call_original

    seeder.call
  end

  it "audits under the organization the company belongs to once the lock is held" do
    2.times { payment("Treasurer of Guam") }
    stale_seeder = described_class.new(company: Company.find(company.id))
    new_org = create(:organization)
    company.update_columns(organization_id: new_org.id)

    stale_seeder.call(apply: true)

    expect(AuditLog.where(action: "check_payees.seeded").sole.organization_id).to eq(new_org.id)
  end
end
