# frozen_string_literal: true

require "rails_helper"

# Exercise the guard inside the normal fixture transaction so even the
# deliberately leaked rows disappear when the outer example finishes.
RSpec.describe TenantRowGuard, :rls do
  let(:probe) { instance_double(RSpec::Core::Example::Procsy, location: "probe_spec.rb:12", full_description: "fixture cleanup") }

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

  context "outside transactional fixtures" do
    self.use_transactional_tests = false

    it "releases the system scope and table locks before the example and after the final count" do
      check_released = lambda do
        expect(TenantScope.current).to be_nil
        ApplicationRecord.with_connection do |connection|
          expect(connection.open_transactions).to eq(0)
          expect(connection.select_values(<<~SQL)).to be_empty
            SELECT relation::regclass::text FROM pg_locks
            WHERE pid = pg_backend_pid() AND relation = 'public.companies'::regclass
          SQL
        end
      end

      allow(probe).to receive(:run) { check_released.call }
      described_class.check(probe)
      check_released.call
    end
  end

  describe "RSpec hook" do
    # Subscribe outside the example so we can observe its initial snapshot.
    before(:context) do
      @snapshots = Hash.new(0)
      @subscription = ActiveSupport::Notifications.subscribe("sql.active_record") do |event|
        @snapshots[RSpec.current_example.id] += 1 if event.payload[:name] == "Tenant row guard"
      end
    end

    after(:context) { ActiveSupport::Notifications.unsubscribe(@subscription) }

    it "skips transactional examples" do |example|
      expect(@snapshots[example.id]).to eq(0)
    end

    context "without transactional fixtures" do
      self.use_transactional_tests = false

      around do |example|
        ApplicationRecord.transaction do
          example.run
          raise ActiveRecord::Rollback
        end
      end

      context "in a nested group" do
        it "takes one baseline and waits for the local rollback before comparing" do |example|
          expect(@snapshots[example.id]).to eq(1)
          TenantScope.as_system(reason: "Roll back a migration fixture") { create(:company) }
        end
      end
    end
  end
end
