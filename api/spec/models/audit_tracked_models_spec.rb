# frozen_string_literal: true

require "rails_helper"

# A new model fails here until someone decides what the activity log says
# about it: which fields keep old and new values, or why nothing is kept.
RSpec.describe AuditTrackedModels do
  # Every model but the ones a spec file defines. Where Ruby says a constant
  # was set can't tell which are the app's: once a spec has used stub_const or
  # hide_const on a model, that is rspec-mocks' own file.
  let(:models) do
    Rails.application.eager_load!
    ApplicationRecord.descendants.reject(&:abstract_class?).select do |model|
      model.name && model.name.safe_constantize.equal?(model) && !Object.const_source_location(model.name).first.start_with?(Rails.root.join("spec").to_s)
    end
  end
  let(:not_tracked) { described_class::NOT_TRACKED.values.flatten }
  let(:listed) { described_class::FIELDS.keys + described_class::TAX_FIELDS.keys + described_class::CALCULATED + not_tracked }

  # Never kept, whatever the model: the names these columns go by here.
  PRIVATE_COLUMN = /
    ssn|social_security_number|(?:\A|_)(?:ein|tin)(?:\z|_)|account_number|routing_number|birth|dob\z|password|(?:\A|_)pin(?:\z|_)|
    token|secret|api_key|digest|fingerprint|ciphertext|encrypted|file_key|body\z|message\z|(?:\A|_)(?:notes?|reasons?|memo|explanation)\z|comment|medical|disability|
    latitude|longitude|signature_data|typed_name|payload\z|user_agent|ip_address
  /x
  # Names that match but say nothing private: how long a PIN is, whether an SSN matched.
  SAFE_DESPITE_NAME = {
    "ClientDocument" => %w[uploaded_for_message], "EmployeeTinMatchResult" => %w[tin_type], "EmployeeW9ReviewRequest" => %w[tin_follow_up_due_on],
    "EmployeeW4Signature" => %w[ssn_matched_record], "TimekeepingKioskSetting" => %w[pin_length],
    "TimekeepingKioskWorkerCredential" => %w[pin_self_set_pending legacy_pin_carried_over pin_digits]
  }.freeze

  it "lists every model once: tracked, counted, or not tracked with a reason" do
    names = models.map(&:name)
    expect(names - listed).to eq([]), "Add these to AuditTrackedModels, with the fields the activity log may show or the reason it shows none: #{(names - listed).join(', ')}"
    expect(listed.tally.select { |_, count| count > 1 }).to be_empty
    expect(listed - names).to eq([])
    expect(described_class::NOT_TRACKED.keys).to all(match(/\A.{15,}\.\z/))
  end

  it "still sees a model another spec replaced or hid" do
    stub_const("TimekeepingPeriodOwnershipFence", Class.new(ApplicationRecord))
    hide_const("PayPeriod")
    RSpec::Mocks.space.reset_all
    expect(models).to include(TimekeepingPeriodOwnershipFence, PayPeriod)
    expect(models.map(&:name)).to match_array(listed)
  end

  it "keeps only fields that exist, and never a private or encrypted one" do
    aggregate_failures do
      described_class::FIELDS.merge(described_class::TAX_FIELDS).each do |name, fields|
        model = name.constantize
        expect(fields - model.column_names).to eq([]), "#{name} has no #{fields - model.column_names}"
        expect(fields & model.encrypted_attributes.to_a.map(&:to_s)).to eq([]), "#{name} lists an encrypted field"
        private_fields = fields.grep(PRIVATE_COLUMN) - SAFE_DESPITE_NAME.fetch(name, [])
        expect(private_fields).to eq([]), "#{name} lists #{private_fields.join(', ')}"
      end
    end
  end

  # The Tax log's entries can never be taken back. Money and facts about a
  # taxpayer or their return are named there when they change, never kept.
  describe "the Tax log's lists" do
    money = /(?:\A|_)(?:cents|amounts?|fees?|balance|price|total|cost|rate|paid|payments?|bills?|invoices?|discount|refund|owed)(?:\z|_)/
    facts = /
      (?:\A|_)(?:filing_status|client_type|return_type|form_type|jurisdiction|crypto|eic|actc|deposit|bank|prior_year|new_client|student|dependents?|
      claimed|outcome|notice|spouse|relationship|role|authorization_basis|income|occupation)(?:\z|_) | \Ahas_ | \Atax_year\z
    /x
    facts_here = { "TaxReturnDocument" => %w[category], "TaxDocumentRequest" => %w[category], "TaxReturnConsent" => %w[consent_kind purpose_key signature_method], "TaxIntakeSubmission" => %w[source] }

    described_class::TAX_FIELDS.each do |name, fields|
      it "keep no money, taxpayer fact, name or typed text of a #{name}" do
        columns = name.constantize.columns.index_by(&:name)
        by_type = fields.select { |field| columns.fetch(field).type.in?(%i[decimal float money]) || (columns[field].sql_type == "bigint" && !field.end_with?("_id")) }
        kept = fields.grep(money) | fields.grep(facts) | by_type | (fields & facts_here.fetch(name, [])) | (fields & described_class::NAME_FIELDS)
        expect(kept - (name == "TaxPracticeSetting" ? %w[default_tax_year] : [])).to eq([])
      end
    end

    it "keep nothing at all of a payment, a dependent, a contact or a source of income, and only when a client was archived" do
      expect(described_class::TAX_FIELDS.slice("TaxReturnPayment", "TaxDependent", "TaxClientContact", "TaxReturnIncomeSource", "TaxClientServiceType", "TaxClient"))
        .to eq("TaxReturnPayment" => [], "TaxDependent" => [], "TaxClientContact" => [], "TaxReturnIncomeSource" => [], "TaxClientServiceType" => [], "TaxClient" => %w[archived_at])
    end

    it "would catch each kind" do
      expect(%w[amount_paid_cents base_fee_cents bill_shared payment_status linked_invoice_id paid_at]).to all(match(money))
      expect(%w[filing_status client_type has_crypto_transactions denied_eic_actc is_student can_be_claimed_by_other wants_direct_deposit tax_outcome_status notice_received_on tax_year]).to all(match(facts))
    end

    it "name the money and the facts, without a value, when they change" do
      expect(described_class.hideable(TaxReturn)).to include("amount_paid_cents", "base_fee_cents", "payment_status", "filing_status", "tax_outcome_amount_cents", "bill_shared")
      expect(described_class.hideable(TaxReturnPayment)).to include("amount_cents", "payment_method", "received_on", "reference", "note")
      expect(described_class.hideable(TaxClient)).to include("filing_status", "has_crypto_transactions", "denied_eic_actc", "wants_direct_deposit")
    end
  end

  it "knows whose record every tracked one is" do
    unowned = (described_class::FIELDS.keys + described_class::TAX_FIELDS.keys).reject do |name|
      name == "Organization" || described_class::OWNED_THROUGH.key?(name) || (name.constantize.column_names & %w[company_id organization_id]).any?
    end
    expect(unowned).to eq([]), "Add these to OWNED_THROUGH, with the record whose client or firm they belong to: #{unowned.join(', ')}"
  end

  it "names every encrypted field of a tracked model when it changes" do
    described_class::FIELDS.keys.each do |name|
      model = name.constantize
      # A one-time sign-in code, and a copy of the row an import read, aren't
      # something a person changed.
      encrypted = (model.encrypted_attributes.to_a.map(&:to_s) & model.column_names) - %w[profile_email_challenge private_snapshot]
      expect(encrypted - described_class.hidden(model, model.column_names)).to eq([]), "#{name}: #{encrypted}"
    end
  end
end
