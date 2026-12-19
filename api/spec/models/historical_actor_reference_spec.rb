# frozen_string_literal: true

require "rails_helper"

RSpec.describe "historical actor references" do
  describe ClientDocument do
    it "requires an uploader when a new document is created" do
      document = build(:client_document, uploaded_by: nil)

      expect(document).not_to be_valid
      expect(document.errors[:uploaded_by]).to include("can't be blank")
    end

    it "allows existing documents to keep history after the uploader is nullified" do
      document = create(:client_document)

      document.uploaded_by = nil

      expect(document).to be_valid
    end
  end

  describe EmployeeChangeRequest do
    it "requires a requester when a new change request is created" do
      request = build(:employee_change_request, requested_by: nil)

      expect(request).not_to be_valid
      expect(request.errors[:requested_by]).to include("can't be blank")
    end

    it "allows existing change requests to keep history after the requester is nullified" do
      request = create(:employee_change_request)

      request.requested_by = nil

      expect(request).to be_valid
    end
  end
end
