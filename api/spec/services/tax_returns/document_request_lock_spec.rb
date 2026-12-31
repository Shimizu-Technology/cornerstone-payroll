# frozen_string_literal: true

require "rails_helper"
require "timeout"

# Two people acting on one document request at the same moment, on two real
# connections (p2.56): whoever holds the request's row first wins, and the
# other is told what happened instead of overwriting it.
RSpec.describe "Document request locking", :postgres_concurrency do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }

  before do
    @workers = []
    @organization = create(:organization)
    @staff = create(:user, organization: @organization, company: nil, role: :tax_only)
    @taxpayer = create(:user, organization: @organization, company: nil, role: :tax_client)
    TenantScope.with_tax_staff(@organization.id) do
      @client = TaxClient.create!(organization: @organization, first_name: "Sample", last_name: "Lock")
      @tax_return = TaxReturn.create!(organization: @organization, tax_client: @client, tax_year: 2026, portal_visible: true)
      @link = TaxClientAccountLink.create!(organization: @organization, tax_client: @client, user: @taxpayer, relationship: "self",
        status: "active", accepted_at: Time.current)
      @request = TaxDocumentRequest.create!(organization: @organization, tax_client: @client, tax_return: @tax_return, label: "1099-INT",
        asked_at: Time.current)
    end
  end

  after do
    @workers.each do |thread|
      Timeout.timeout(10) { thread.join }
    rescue StandardError
      raise if thread.alive?
    end

    ApplicationRecord.transaction do
      connection = ApplicationRecord.connection
      connection.execute("SET LOCAL session_replication_role = replica")
      RlsTables::RLS_TAX_PROTECTED_TABLES.each do |table|
        connection.execute("DELETE FROM #{connection.quote_table_name(table)} WHERE organization_id = #{@organization.id}")
      end
      User.where(organization_id: @organization.id).delete_all
      FinanceBook.where(organization_id: @organization.id).delete_all
      Organization.where(id: @organization.id).delete_all
    end
  end

  def worker(scope)
    thread = Thread.new do
      pool.with_connection do |connection|
        connection.execute("SET lock_timeout = '10s'")
        scope.call { ApplicationRecord.transaction { yield connection } }
      rescue StandardError => error
        error
      ensure
        connection.execute("RESET lock_timeout")
      end
    end
    @workers << thread
    thread
  end

  def portal
    ->(&block) { TenantScope.with_tax_portal(@organization.id, @client.id, link_id: @link.id, &block) }
  end

  def staff
    ->(&block) { TenantScope.with_tax_staff(@organization.id, &block) }
  end

  # What the portal upload does inside its transaction: save the file, then settle the request.
  def upload!
    key = TaxDocumentStorage.key_for(TaxDocumentStorage::QUARANTINE_PREFIX, organization_id: @organization.id,
      tax_return_id: @tax_return.id, filename: "x.pdf")
    answer = TaxPortal::DocumentRequestAnswer.new(@request, 1)
    document = TaxReturnDocument.create!(organization_id: @organization.id, tax_return_id: @tax_return.id, tax_client_id: @client.id,
      filename: "x.pdf", content_type: "application/pdf", byte_size: 10, checksum_sha256: "a" * 64, client_visible: true,
      scan_status: "pending", upload_source: "portal", quarantine_key: key)
    [ answer.settle!(document).first, document.id ]
  end

  def change!(verb, **options)
    expected = { status: "needed", ask_round: 1 }
    TaxReturns::DocumentRequests.new(tax_return: TaxReturn.find(@tax_return.id), actor: @staff)
      .public_send(verb, @request.id, expected: expected, **options) { nil }
    verb
  end

  # The first worker takes the row and holds it, the second blocks on it, then the first finishes.
  def one_then_other(first_scope, first_step, second_scope, second_step)
    holding = Queue.new
    release = Queue.new
    second_pid = Queue.new
    first = worker(first_scope) do
      value = first_step.call
      holding << true
      Timeout.timeout(10) { release.pop }
      value
    end
    Timeout.timeout(10) { holding.pop }
    second = worker(second_scope) do |connection|
      second_pid << connection.select_value("SELECT pg_backend_pid()")
      second_step.call
    end
    pid = Timeout.timeout(10) { second_pid.pop }
    Timeout.timeout(10) do
      sleep 0.02 until pool.with_connection { |c| c.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}") } == "Lock"
    end
    release << true
    [ first, second ].map { |thread| Timeout.timeout(15) { thread.value } }
  end

  def settled
    TenantScope.with_tax_staff(@organization.id) { TaxDocumentRequest.find(@request.id) }
  end

  it "gives a request to the first of two uploads and keeps the second file too" do
    first, second = one_then_other(portal, -> { upload! }, portal, -> { upload! })
    expect(first.first).to eq("received")
    expect(second.first).to eq("already_received")
    expect(settled).to have_attributes(status: "received", tax_return_document_id: first.last)
    expect(TenantScope.with_tax_staff(@organization.id) { TaxReturnDocument.count }).to eq(2)
  end

  it "refuses a cancel that was waiting behind the client's upload" do
    uploaded, refused = one_then_other(portal, -> { upload! }, staff, -> { change!(:cancel!) })
    expect(uploaded.first).to eq("received")
    expect(refused).to be_a(TaxReturns::DocumentRequests::Refused)
    expect(refused.code).to eq("document_request_changed")
    expect(settled.status).to eq("received")
  end

  it "keeps the file but not the request when staff cancelled while it was being sent" do
    cancelled, uploaded = one_then_other(staff, -> { change!(:cancel!) }, portal, -> { upload! })
    expect(cancelled).to eq(:cancel!)
    expect(uploaded.first).to eq("not_needed")
    expect(settled).to have_attributes(status: "cancelled", tax_return_document_id: nil)
    expect(TenantScope.with_tax_staff(@organization.id) { TaxReturnDocument.exists?(uploaded.last) }).to be(true)
  end

  # The virus check refuses the first file while staff ask for the same name again.
  def refuse_file!(document_id)
    document = TenantScope.with_tax_staff(@organization.id) { TaxReturnDocument.find(document_id) }
    ScanTaxReturnDocumentJob.new.send(:settle!, document, "infected")
  end

  def ask_same_name!
    TaxReturns::DocumentRequests.new(tax_return: TaxReturn.find(@tax_return.id), actor: @staff)
      .ask!([ { label: "1099-int", category: "1099_int" } ]) { nil }
    :asked
  end

  it "settles a refused file when staff are asking for the same name at that moment" do
    document_id = nil
    portal.call { ApplicationRecord.transaction { document_id = upload!.last } }
    itself_scoped = ->(&block) { block.call }
    asked, refused = one_then_other(staff, -> { ask_same_name! }, itself_scoped, -> { refuse_file!(document_id) })
    expect(asked).to eq(:asked)
    expect(refused).to be(true)
    TenantScope.with_tax_staff(@organization.id) do
      expect(TaxReturnDocument.find(document_id).scan_status).to eq("infected")
      expect(TaxDocumentRequest.order(:id).pluck(:status, :file_problem)).to eq([ %w[cancelled infected], %w[needed infected] ])
    end
  end

  it "refuses the same name again when the refused file has just put it back" do
    document_id = nil
    portal.call { ApplicationRecord.transaction { document_id = upload!.last } }
    itself_scoped = ->(&block) { block.call }
    refused, asked = one_then_other(itself_scoped, -> { refuse_file!(document_id) }, staff, -> { ask_same_name! })
    expect(refused).to be(true)
    expect(asked).to be_a(TaxReturns::DocumentRequests::Refused)
    expect(asked.code).to eq("document_request_already_open")
    expect(settled).to have_attributes(status: "needed", file_problem: "infected")
  end
end
