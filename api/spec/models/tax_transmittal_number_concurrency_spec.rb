# frozen_string_literal: true

require "rails_helper"
require "timeout"

# p2.10 (#978): transmittals created at the same moment on separate
# connections each get their own TR-YYYY-NNNN number; the organization's
# settings lock makes them take turns, so none collides or fails.
RSpec.describe "Tax transmittal numbers created concurrently" do
  self.use_transactional_tests = false

  let!(:organization) { create(:organization, slug: "tax-number-race-#{SecureRandom.hex(6)}") }
  let!(:client) do
    TenantScope.with_tax_staff(organization.id) do
      TaxClient.create!(organization: organization, client_type: "individual", first_name: "Race", last_name: "Sample")
    end
  end

  # Raw SQL as the owner: entering as_tax_system here would commit a
  # tax_audit_logs entry, which is append-only and would outlive this spec.
  after do
    raw = ActiveRecord::Base.connection.raw_connection
    %w[tax_transmittals tax_practice_settings tax_clients organizations].each do |table|
      column = table == "organizations" ? "id" : "organization_id"
      raw.exec_params("DELETE FROM #{table} WHERE #{column} = $1", [ organization.id ])
    end
  end

  it "gives each of several simultaneous creates its own number" do
    workers = 4
    ready = Queue.new
    go = Queue.new
    threads = Array.new(workers) do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          Timeout.timeout(10) { go.pop }
          TenantScope.with_tax_staff(organization.id) do
            TaxTransmittal.create_numbered!({ tax_client_id: client.id }, organization: organization,
              today: Date.new(2026, 6, 1)).transmittal_number
          end
        rescue StandardError => error
          error.class
        end
      end
    end
    workers.times { Timeout.timeout(10) { ready.pop } }
    workers.times { go << true }
    results = threads.map { |thread| thread.join(30)&.value || (thread.kill && :stuck) }

    expect(results).to match_array((1..workers).map { |number| format("TR-2026-%04d", number) })
    stored = TenantScope.with_tax_staff(organization.id) { TaxPracticeSetting.for_organization(organization).sole }
    expect(stored).to have_attributes(transmittal_sequence_year: 2026, transmittal_sequence_last: workers)
  end
end
