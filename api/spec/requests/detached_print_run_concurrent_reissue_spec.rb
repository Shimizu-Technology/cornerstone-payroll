# frozen_string_literal: true

require "rails_helper"

# p5.04 (#901): a print-run download that starts before a detached reissue
# and reads its stored package while the reissue commits on another
# connection. With the query cache on, the download's final decision under
# the check write lock must read what is committed then, not the cached
# "no proof" it read before the download.
RSpec.describe "Print-run download after a concurrent detached reissue", :postgres_concurrency, :detached_check_corrections,
  type: :request do
  self.use_transactional_tests = false

  prepend_before { @floor = committed_floor }
  after { purge_committed_rows!(@floor) }

  let(:policy) { Timekeeping::Retirement::DetachedInstrumentRetirementPolicy }
  let!(:check) { build_legacy_check! }
  let(:bytes) { "%PDF-1.4 detached package" }
  let!(:run) do
    CheckPrintRun.create!(company: check.company, pay_period: check.period, created_by: check.admin, status: "confirmed",
      check_stock_type: check.company.check_stock_type, starting_slot: 1, selected_count: 1,
      manifest: [ { "source_type" => "payroll_item", "source_id" => check.item.id, "check_number" => "9000", "amount" => "512.34" } ],
      storage_key: "check-print-runs/p504-#{SecureRandom.hex(4)}.pdf", filename: "p504.pdf", sha256: Digest::SHA256.hexdigest(bytes),
      byte_size: bytes.bytesize, generated_at: Time.current, confirmed_at: Time.current, confirmed_by: check.admin)
  end

  before do
    controller = Api::V1::Admin::CheckPrintRunsController
    allow_any_instance_of(controller).to receive(:current_company_id).and_return(check.company.id)
    allow_any_instance_of(controller).to receive(:current_user).and_return(check.admin)
    allow_any_instance_of(controller).to receive(:current_user_id).and_return(check.admin.id)
  end

  it "refuses the package when the reissue commits on another connection during the storage read" do
    expect(policy.print_run_applies?(run)).to be(false)
    request_connection = nil
    reissue_connection = nil
    allow_any_instance_of(R2StorageService).to receive(:download) do
      request_connection = ApplicationRecord.connection
      enable_detached_gate!
      worker = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          reissue_connection = connection
          reissue!(check)
        end
      end
      raise "The concurrent reissue did not finish" unless worker.join(30)

      bytes
    end

    # The final decision reads past the query cache, whatever else clears it.
    expect(ApplicationRecord).to receive(:uncached).at_least(:once).and_call_original
    ApplicationRecord.cache do
      expect(ApplicationRecord.connection.query_cache_enabled).to be(true)
      get "/api/v1/admin/check_print_runs/#{run.id}/pdf"
    end

    expect(reissue_connection).not_to equal(request_connection)
    expect(PayrollItem.find(check.item.id).check_number).to eq("9001")
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["error"]).to eq(policy::STALE_PDF)
    expect(response.body).not_to include(bytes)
  end
end
