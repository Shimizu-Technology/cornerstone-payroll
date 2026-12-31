# frozen_string_literal: true

require "rails_helper"

# A new model fails here until someone decides what the activity log says
# about it: which fields keep old and new values, or why nothing is kept.
RSpec.describe AuditTrackedModels do
  let(:models) do
    Rails.application.eager_load!
    ApplicationRecord.descendants.reject(&:abstract_class?).select { |model| Object.const_source_location(model.name)&.first.to_s.start_with?(Rails.root.join("app").to_s) }
  end
  let(:not_tracked) { described_class::NOT_TRACKED.values.flatten }
  let(:listed) { described_class::FIELDS.keys + described_class::TAX_FIELDS.keys + described_class::CALCULATED + not_tracked }

  # Never kept, whatever the model: the names these columns go by here.
  PRIVATE_COLUMN = /
    ssn|social_security_number|(?:\A|_)(?:ein|tin)(?:\z|_)|account_number|routing_number|birth|dob\z|password|(?:\A|_)pin(?:\z|_)|
    token|secret|api_key|digest|fingerprint|ciphertext|encrypted|file_key|body\z|message\z|notes?\z|comment|medical|disability|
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
