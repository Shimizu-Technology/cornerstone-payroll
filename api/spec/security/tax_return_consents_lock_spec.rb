# frozen_string_literal: true

require "rails_helper"
require "timeout"

# p2.07 (#974): guard_tax_return_consent_change locks a consent's signed
# document FOR NO KEY UPDATE before it checks it, for every caller (a request,
# a console, a job or the Tax system scope). On two real connections:
# - two consents of different kinds citing one document serialize, and the
#   second is refused once the first commits;
# - a document delete holding FOR UPDATE makes a consent citing it wait, and
#   the consent is refused once the delete commits;
# - a delete waiting on a consent's lock finds the consent once it commits
#   and is refused, never a deadlock;
# - the lock never waits on a foreign key's FOR KEY SHARE.
RSpec.describe "Tax return consent evidence locking", :postgres_concurrency do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }

  before do
    @workers = []
    @organization = create(:organization)
    @client = TenantScope.with_tax_staff(@organization.id) do
      TaxClient.create!(organization: @organization, client_type: "business", business_name: "Lock Sample LLC")
    end
    @tax_return = TenantScope.with_tax_staff(@organization.id) do
      TaxReturn.create!(organization: @organization, tax_client: @client, tax_year: 2026)
    end
    @document = clean_document!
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
      FinanceBook.where(organization_id: @organization.id).delete_all
      Organization.where(id: @organization.id).delete_all
    end
  end

  def clean_document!
    key = lambda do |prefix|
      TaxDocumentStorage.key_for(prefix, organization_id: @organization.id, tax_return_id: @tax_return.id, filename: "consent.pdf")
    end
    document = TenantScope.with_tax_staff(@organization.id) do
      TaxReturnDocument.create!(organization: @organization, tax_return: @tax_return, tax_client_id: @client.id, category: "other",
        filename: "consent.pdf", content_type: "application/pdf", byte_size: 10, checksum_sha256: "a" * 64, scan_status: "pending",
        quarantine_key: key.call(TaxDocumentStorage::QUARANTINE_PREFIX))
    end
    TenantScope.as_tax_system(reason: "Settle a spec consent document", actor: "spec", organization_id: @organization.id) do
      TaxReturnDocument.where(id: document.id).update_all(scan_status: "clean", scanned_at: Time.current,
        storage_key: key.call(TaxDocumentStorage::VAULT_PREFIX), quarantine_key: nil)
    end
    document
  end

  def insert_consent_sql(kind: "use")
    purpose, recipient = kind == "use" ? [ "payroll_entity_link", "NULL" ] : [ "third_party_disclosure", "'Recipient LLC'" ]
    <<~SQL.squish
      INSERT INTO tax_return_consents (organization_id, tax_client_id, consent_kind, purpose_key, recipient_name,
        disclosure_version, disclosure_text_sha256, signature_method, signer_name, signature_evidence_document_id, granted_at,
        expires_at, copy_delivered_at, copy_delivery_channel, created_at, updated_at)
      VALUES (#{@organization.id}, #{@client.id}, '#{kind}', '#{purpose}', #{recipient}, '2026.1', '#{'d' * 64}',
        'staff_offline', 'Signer Sample', #{@document.id}, now(), now() + interval '1 year', now(), 'email', now(), now())
    SQL
  end

  # Runs the block in its own connection, transaction and Tax staff scope;
  # the thread's value is :ok or the error the block raised.
  def staff_worker
    thread = Thread.new do
      pool.with_connection do |connection|
        connection.execute("SET lock_timeout = '10s'")
        TenantScope.with_tax_staff(@organization.id) { ApplicationRecord.transaction { yield connection } }
        :ok
      rescue ActiveRecord::StatementInvalid => error
        error
      ensure
        connection.execute("RESET lock_timeout")
      end
    end
    @workers << thread
    thread
  end

  def pop(queue)
    Timeout.timeout(10) { queue.pop }
  end

  def wait_for_blocked(pid_queue)
    pid = pop(pid_queue)
    Timeout.timeout(10) do
      loop do
        waiting = pool.with_connection do |connection|
          connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}")
        end
        return if waiting == "Lock"

        sleep 0.02
      end
    end
  end

  def result(thread)
    Timeout.timeout(15) { thread.value }
  end

  def consent_kinds
    TenantScope.with_tax_staff(@organization.id) { TaxReturnConsent.where(tax_client_id: @client.id).pluck(:consent_kind) }
  end

  it "serializes a Use and a Disclosure consent citing one signed document, refusing the second" do
    holding = Queue.new
    release = Queue.new
    second_pid = Queue.new

    first = staff_worker do |connection|
      connection.execute(insert_consent_sql(kind: "use"))
      holding << true
      pop(release)
    end
    pop(holding)
    second = staff_worker do |connection|
      second_pid << connection.select_value("SELECT pg_backend_pid()")
      connection.execute(insert_consent_sql(kind: "disclosure"))
    end
    wait_for_blocked(second_pid)
    release << true

    expect(result(first)).to eq(:ok)
    expect(result(second)).to be_a(ActiveRecord::StatementInvalid)
      .and(have_attributes(message: /tax_consent_evidence_kind_conflict/, cause: be_a(PG::CheckViolation)))
    expect(consent_kinds).to eq([ "use" ])
  end

  it "makes a consent wait on a document delete's FOR UPDATE and refuses it once the delete commits" do
    holding = Queue.new
    release = Queue.new
    consent_pid = Queue.new

    deleting = staff_worker do |connection|
      TaxReturnDocument.where(id: @document.id).lock("FOR UPDATE").load
      holding << true
      pop(release)
      connection.execute("UPDATE tax_return_documents SET deleted_at = now(), client_visible = false WHERE id = #{@document.id}")
    end
    pop(holding)
    consenting = staff_worker do |connection|
      consent_pid << connection.select_value("SELECT pg_backend_pid()")
      connection.execute(insert_consent_sql)
    end
    wait_for_blocked(consent_pid)
    release << true

    expect(result(deleting)).to eq(:ok)
    expect(result(consenting)).to be_a(ActiveRecord::StatementInvalid)
      .and(have_attributes(message: /the signed document must be a clean, undeleted vault file/))
    expect(consent_kinds).to be_empty
  end

  it "makes a document delete wait on a consent's lock and refuses the delete once the consent commits, without deadlock" do
    holding = Queue.new
    release = Queue.new
    delete_pid = Queue.new

    consenting = staff_worker do |connection|
      connection.execute(insert_consent_sql)
      holding << true
      pop(release)
    end
    pop(holding)
    deleting = staff_worker do |connection|
      delete_pid << connection.select_value("SELECT pg_backend_pid()")
      TaxReturnDocument.where(id: @document.id).lock("FOR UPDATE").load
      if TaxReturnConsent.uncached { TaxReturnConsent.where(signature_evidence_document_id: @document.id).exists? }
        raise ActiveRecord::StatementInvalid, "consent evidence found under the lock"
      end
    end
    wait_for_blocked(delete_pid)
    release << true

    expect(result(consenting)).to eq(:ok)
    expect(result(deleting)).to have_attributes(message: "consent evidence found under the lock")
    expect(consent_kinds).to eq([ "use" ])
  end

  it "never waits on a foreign key's FOR KEY SHARE on the signed document" do
    holding = Queue.new
    release = Queue.new

    sharing = staff_worker do
      TaxReturnDocument.where(id: @document.id).lock("FOR KEY SHARE").load
      holding << true
      pop(release)
    end
    pop(holding)
    consenting = staff_worker { |connection| connection.execute(insert_consent_sql) }

    expect(result(consenting)).to eq(:ok)
    release << true
    expect(result(sharing)).to eq(:ok)
    expect(consent_kinds).to eq([ "use" ])
  end
end
