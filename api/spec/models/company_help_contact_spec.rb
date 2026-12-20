# frozen_string_literal: true

require "rails_helper"

RSpec.describe CompanyHelpContact, type: :model do
  it "keeps the name out of errors when the contact has no phone or email", :aggregate_failures do
    name = "Synthetic Contact Name"
    contact = described_class.new(company: create(:company), position: 1, name: name)

    expect { contact.save! }.to raise_error(ActiveRecord::RecordInvalid) do |error|
      expect(error.message).not_to include(name)
    end
    expect(contact.errors.full_messages.join).not_to include(name)
    expect(contact.errors[:base].first).to include("phone number or an email")
  end
end
