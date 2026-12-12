# frozen_string_literal: true

require "rails_helper"

# Exercise the guard inside the normal fixture transaction so even the
# deliberately leaked rows disappear when the outer example finishes.
RSpec.describe TenantRowGuard, :rls do
  let(:probe) { instance_double(RSpec::Core::Example, location: "probe_spec.rb:12", full_description: "fixture cleanup") }

  it "reports the source and only the tables still changed after rollback" do
    before = described_class.counts
    allow(probe).to receive(:run) do
      TenantScope.as_system(reason: "Reproduce a misplaced migration fixture") do
        company = create(:company)
        ApplicationRecord.transaction(requires_new: true) do
          create(:user, company: company, organization: company.organization)
          raise ActiveRecord::Rollback
        end
      end
    end

    expect { described_class.check(probe) }.to raise_error(RSpec::Expectations::ExpectationNotMetError) do |error|
      expect(error.message).to include("probe_spec.rb:12", "rolled_back", "create_company_module_switches_spec.rb")
      %w[organizations companies].each do |table|
        expect(error.message).to include("#{table} #{before.fetch(table)} -> #{before.fetch(table) + 1}")
      end
      expect(error.message).not_to include("users")
    end
  end

  it "accepts fixtures created inside the rollback block" do
    allow(probe).to receive(:run) do
      ApplicationRecord.transaction(requires_new: true) do
        TenantScope.as_system(reason: "Roll back a migration fixture") { create(:company) }
        raise ActiveRecord::Rollback
      end
    end

    described_class.check(probe)
  end
end
