# frozen_string_literal: true

require "rails_helper"

RSpec.describe "General Transmittals Admin API", type: :request do
  let!(:company) { create(:company, name: "Transmittal Client") }
  let!(:admin_user) { create(:user, company: company, role: "admin", email: "general-transmittals@example.com") }

  before do
    allow_any_instance_of(Api::V1::Admin::GeneralTransmittalsController).to receive(:current_user).and_return(admin_user)
    allow_any_instance_of(Api::V1::Admin::GeneralTransmittalsController).to receive(:current_company_id).and_return(company.id)
  end

  describe "POST /api/v1/admin/general_transmittals" do
    it "creates a draft with a manual item" do
      post "/api/v1/admin/general_transmittals",
        params: {
          general_transmittal: {
            title: "Quarterly packet",
            transmittal_date: "2026-05-02",
            notes: [ "Client pickup" ],
            items: [
              {
                item_type: "manual",
                title: "Quarterly return check",
                payable_to: "Guam DRT",
                check_number: "9001",
                amount: 100.25,
                details: [ "Q2 2026" ],
                position: 0
              }
            ]
          }
        }

      expect(response).to have_http_status(:created)
      body = response.parsed_body.fetch("general_transmittal")
      expect(body["title"]).to eq("Quarterly packet")
      expect(body["items"].first["title"]).to eq("Quarterly return check")
      expect(body["total_amount"]).to eq(100.25)
    end

    it "snapshots a standalone check" do
      check = create(:non_employee_check, :standalone, :with_check_number,
        company: company,
        payable_to: "Guam DRT",
        amount: 222.33,
        memo: "GRT payment")

      post "/api/v1/admin/general_transmittals",
        params: {
          general_transmittal: {
            title: "GRT packet",
            transmittal_date: "2026-05-02",
            items: [
              {
                source_type: "NonEmployeeCheck",
                source_id: check.id,
                position: 0
              }
            ]
          }
        }

      expect(response).to have_http_status(:created)
      item = response.parsed_body.dig("general_transmittal", "items").first
      expect(item["source_id"]).to eq(check.id)
      expect(item["payable_to"]).to eq("Guam DRT")
      expect(item["amount"]).to eq(222.33)
      expect(item["details"]).to include("For: GRT payment")
    end

    it "refuses an unnumbered paper draft but takes an electronic payment without a number" do
      draft = create(:non_employee_check, :standalone, company: company, payment_method: "check", check_number: nil)
      electronic = create(:non_employee_check, :standalone, company: company, payment_method: "eftps", check_number: nil)

      post "/api/v1/admin/general_transmittals",
        params: { general_transmittal: { title: "Draft packet", transmittal_date: "2026-05-02",
          items: [ { source_type: "NonEmployeeCheck", source_id: draft.id, position: 0 } ] } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("no number yet")
      expect(GeneralTransmittal.count).to eq(0)

      post "/api/v1/admin/general_transmittals",
        params: { general_transmittal: { title: "EFTPS packet", transmittal_date: "2026-05-02",
          items: [ { source_type: "NonEmployeeCheck", source_id: electronic.id, position: 0 } ] } }

      expect(response).to have_http_status(:created)
    end

    it "takes a paid paper check with no number as history and previews it with a blank number" do
      paid = create(:non_employee_check, :standalone, company: company, payable_to: "Paid Vendor", payment_method: "check",
        check_number: nil)
      # Paid before this release, when a number could still be cleared.
      paid.update_columns(printed_at: 2.days.ago, paid_at: 1.day.ago,
      paid_by_id: create(:user, company:, organization: company.organization, role: "admin").id)

      post "/api/v1/admin/general_transmittals",
        params: { general_transmittal: { title: "Paid packet", transmittal_date: "2026-05-02",
          items: [ { source_type: "NonEmployeeCheck", source_id: paid.id, position: 0 } ] } }

      expect(response).to have_http_status(:created)
      transmittal = GeneralTransmittal.find(response.parsed_body.dig("general_transmittal", "id"))
      expect(transmittal.items.sole).to have_attributes(source_id: paid.id, check_number: nil)

      post "/api/v1/admin/general_transmittals/#{transmittal.id}/preview_pdf"
      expect(response).to have_http_status(:ok)
      expect(response.body).to start_with("%PDF")
    end

    it "rejects duplicate linked checks in the same transmittal" do
      check = create(:non_employee_check, :standalone, :with_check_number, company: company)

      post "/api/v1/admin/general_transmittals",
        params: {
          general_transmittal: {
            title: "Duplicate check packet",
            transmittal_date: "2026-05-02",
            items: [
              {
                source_type: "NonEmployeeCheck",
                source_id: check.id,
                position: 0
              },
              {
                source_type: "NonEmployeeCheck",
                source_id: check.id,
                position: 1
              }
            ]
          }
        }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["errors"].join(" ")).to include("already been added to this transmittal")
    end
  end

  describe "POST /api/v1/admin/general_transmittals/from_pay_period" do
    it "creates one company-scoped unified draft and returns it again on repeat" do
      pay_period = create(:pay_period, :calculated, company: company)

      2.times do
        post "/api/v1/admin/general_transmittals/from_pay_period", params: { pay_period_id: pay_period.id }
        expect(response).to have_http_status(:ok)
      end

      body = response.parsed_body.fetch("general_transmittal")
      expect(body).to include("source_kind" => "pay_period", "pay_period_id" => pay_period.id)
      expect(GeneralTransmittal.where(pay_period_id: pay_period.id).count).to eq(1)
    end

    it "does not expose another company's pay period" do
      other_period = create(:pay_period, company: create(:company))

      post "/api/v1/admin/general_transmittals/from_pay_period", params: { pay_period_id: other_period.id }

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "POST /api/v1/admin/general_transmittals/:id/refresh_from_pay_period" do
    it "returns a clean validation error when the source pay period is unavailable" do
      pay_period = create(:pay_period, company: company)
      transmittal = create(:general_transmittal,
        company: company,
        pay_period: pay_period,
        source_kind: "pay_period")
      allow_any_instance_of(GeneralTransmittal).to receive(:pay_period).and_return(nil)

      post "/api/v1/admin/general_transmittals/#{transmittal.id}/refresh_from_pay_period"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("The source pay period is no longer available")
    end
  end

  describe "PATCH /api/v1/admin/general_transmittals/:id" do
    it "rejects item changes on generated transmittals without marking draft" do
      transmittal = create(:general_transmittal, :with_item,
        company: company,
        status: "generated",
        generated_at: Time.current)
      item = transmittal.items.first

      patch "/api/v1/admin/general_transmittals/#{transmittal.id}",
        params: {
          general_transmittal: {
            title: transmittal.title,
            transmittal_date: transmittal.transmittal_date.iso8601,
            items: [
              {
                id: item.id,
                item_type: "manual",
                title: "Changed after generation",
                amount: 999.99,
                position: 0
              }
            ]
          }
        }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(
        "Cannot modify a generated transmittal without marking it as draft"
      )
      expect(transmittal.reload.status).to eq("generated")
      expect(item.reload.title).not_to eq("Changed after generation")
    end

    it "rejects metadata changes on generated transmittals without marking draft" do
      transmittal = create(:general_transmittal, :with_item,
        company: company,
        status: "generated",
        generated_at: Time.current)

      patch "/api/v1/admin/general_transmittals/#{transmittal.id}",
        params: {
          general_transmittal: {
            title: "Changed generated title",
            transmittal_date: transmittal.transmittal_date.iso8601
          }
        }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(
        "Cannot modify a generated transmittal without marking it as draft"
      )
      expect(transmittal.reload.title).not_to eq("Changed generated title")
    end

    it "allows item changes on generated transmittals when marking draft" do
      transmittal = create(:general_transmittal, :with_item,
        company: company,
        status: "generated",
        generated_at: Time.current)
      item = transmittal.items.first

      patch "/api/v1/admin/general_transmittals/#{transmittal.id}",
        params: {
          mark_draft: "true",
          general_transmittal: {
            title: transmittal.title,
            transmittal_date: transmittal.transmittal_date.iso8601,
            items: [
              {
                id: item.id,
                item_type: "manual",
                title: "Changed as draft",
                amount: 999.99,
                position: 0
              }
            ]
          }
        }

      expect(response).to have_http_status(:ok)
      expect(transmittal.reload.status).to eq("draft")
      expect(transmittal.generated_at).to be_nil
      expect(item.reload.title).to eq("Changed as draft")
    end

    it "keeps item ownership when replacing a line with a standalone check snapshot" do
      transmittal = create(:general_transmittal, :with_item, company: company)
      item = transmittal.items.sole
      check = create(:non_employee_check, :standalone, :with_check_number, company: company)

      patch "/api/v1/admin/general_transmittals/#{transmittal.id}", params: {
        general_transmittal: {
          items: [ { id: item.id, source_type: "NonEmployeeCheck", source_id: check.id, position: 0 } ]
        }
      }

      expect(response).to have_http_status(:ok), response.body
      expect(item.reload).to have_attributes(company_id: company.id, source_id: check.id, amount: check.amount)
    end

    it "rejects changing an existing item to a check from another company" do
      transmittal = create(:general_transmittal, :with_item, company: company)
      item = transmittal.items.first
      other_company = create(:company, name: "Other Client")
      other_check = create(:non_employee_check, :standalone, company: other_company)

      patch "/api/v1/admin/general_transmittals/#{transmittal.id}",
        params: {
          general_transmittal: {
            title: transmittal.title,
            transmittal_date: transmittal.transmittal_date.iso8601,
            items: [
              {
                id: item.id,
                source_type: "NonEmployeeCheck",
                source_id: other_check.id,
                position: 0
              }
            ]
          }
        }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Standalone check not found")
      expect(item.reload.source_type).to be_nil
      expect(item.source_id).to be_nil
    end
  end

  describe "DELETE /api/v1/admin/general_transmittals/:id" do
    it "deletes draft transmittals" do
      transmittal = create(:general_transmittal, company: company)

      delete "/api/v1/admin/general_transmittals/#{transmittal.id}"

      expect(response).to have_http_status(:ok)
      expect(GeneralTransmittal.exists?(transmittal.id)).to be(false)
    end

    it "does not delete generated transmittals" do
      transmittal = create(:general_transmittal, :with_item,
        company: company,
        status: "generated",
        generated_at: Time.current)

      delete "/api/v1/admin/general_transmittals/#{transmittal.id}"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Generated transmittals cannot be deleted")
      expect(GeneralTransmittal.exists?(transmittal.id)).to be(true)
    end
  end

  describe "POST /api/v1/admin/general_transmittals/:id/preview_pdf" do
    it "refuses to preview a packet whose linked check lost or changed its number" do
      check = create(:non_employee_check, :standalone, company: company, payable_to: "Guam DRT", check_number: "7000")
      transmittal = create(:general_transmittal, company: company)
      transmittal.items << GeneralTransmittalItem.from_non_employee_check(check, position: 0)

      post "/api/v1/admin/general_transmittals/#{transmittal.id}/preview_pdf"
      expect(response).to have_http_status(:ok)
      expect(response.body).to start_with("%PDF")

      check.update_columns(check_number: "7001")
      post "/api/v1/admin/general_transmittals/#{transmittal.id}/preview_pdf"
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Check for Guam DRT").and include("#7000").and include("#7001")

      check.update_columns(check_number: nil)
      post "/api/v1/admin/general_transmittals/#{transmittal.id}/preview_pdf"
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("no number yet")

      check.update_columns(check_number: "7000", voided: true, voided_at: Time.current, void_reason: "Misprint")
      post "/api/v1/admin/general_transmittals/#{transmittal.id}/preview_pdf"
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("voided")
      expect(transmittal.reload.artifacts.count).to eq(0)
    end

    it "returns an error when PDF preview generation fails" do
      transmittal = create(:general_transmittal, :with_item, company: company)
      allow_any_instance_of(GeneralTransmittalPdfGenerator)
        .to receive(:generate)
        .and_raise(Prawn::Errors::CannotFit, "PDF failure")

      post "/api/v1/admin/general_transmittals/#{transmittal.id}/preview_pdf"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Unable to generate transmittal PDF")
    end
  end

  describe "POST /api/v1/admin/general_transmittals/:id/generate_pdf" do
    it "marks the transmittal generated and returns a PDF" do
      transmittal = create(:general_transmittal, :with_item, company: company)

      post "/api/v1/admin/general_transmittals/#{transmittal.id}/generate_pdf"

      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("application/pdf")
      expect(response.body).to start_with("%PDF")
      expect(transmittal.reload.status).to eq("generated")
      expect(transmittal.generated_at).to be_present
      expect(transmittal.artifacts.count).to eq(1)
    end

    it "returns validation errors before rendering a PDF when there are no items" do
      transmittal = create(:general_transmittal, company: company)

      expect(GeneralTransmittalPdfGenerator).not_to receive(:new)

      post "/api/v1/admin/general_transmittals/#{transmittal.id}/generate_pdf"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["errors"]).to include("Items must include at least one item")
      expect(transmittal.reload.status).to eq("draft")
      expect(transmittal.generated_at).to be_nil
    end

    it "leaves the transmittal as a draft and returns an error when PDF generation fails" do
      transmittal = create(:general_transmittal, :with_item, company: company)
      allow_any_instance_of(GeneralTransmittalPdfGenerator)
        .to receive(:generate)
        .and_raise(Prawn::Errors::CannotFit, "PDF failure")

      post "/api/v1/admin/general_transmittals/#{transmittal.id}/generate_pdf"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Unable to generate transmittal PDF")
      expect(transmittal.reload.status).to eq("draft")
      expect(transmittal.generated_at).to be_nil
    end

    it "returns validation errors when the transmittal can no longer be marked generated" do
      transmittal = create(:general_transmittal, :with_item, company: company)
      transmittal.errors.add(:items, "must include at least one item")
      allow_any_instance_of(GeneralTransmittal)
        .to receive(:mark_generated!)
        .and_raise(ActiveRecord::RecordInvalid.new(transmittal))

      post "/api/v1/admin/general_transmittals/#{transmittal.id}/generate_pdf"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["errors"]).to include("Items must include at least one item")
      expect(transmittal.reload.status).to eq("draft")
    end

    it "rechecks linked checks and generates nothing when one became a draft or was voided" do
      check = create(:non_employee_check, :standalone, :with_check_number, company: company, payable_to: "Guam DRT")
      voided = create(:non_employee_check, :standalone, :with_check_number, company: company, payable_to: "Island Supply")
      transmittal = create(:general_transmittal, company: company)
      transmittal.items << GeneralTransmittalItem.from_non_employee_check(check, position: 0)
      transmittal.items << GeneralTransmittalItem.from_non_employee_check(voided, position: 1)
      check.update_columns(check_number: nil)

      post "/api/v1/admin/general_transmittals/#{transmittal.id}/generate_pdf"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Check for Guam DRT").and include("no number yet")
      expect(transmittal.reload.status).to eq("draft")
      expect(transmittal.artifacts.count).to eq(0)

      check.update_columns(check_number: transmittal.items.find_by!(source_id: check.id).check_number)
      voided.update!(voided: true, voided_at: Time.current, void_reason: "Misprint")

      post "/api/v1/admin/general_transmittals/#{transmittal.id}/generate_pdf"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Check for Island Supply").and include("voided")
      expect(transmittal.artifacts.count).to eq(0)

      transmittal.items.find_by!(source_id: voided.id).update!(included: false)

      post "/api/v1/admin/general_transmittals/#{transmittal.id}/generate_pdf"

      expect(response).to have_http_status(:ok)
      expect(transmittal.reload.artifacts.count).to eq(1)
    end

    it "refuses a packet whose linked check was later recorded as a past paper check" do
      check = create(:non_employee_check, :standalone, :with_check_number, company: company, payable_to: "Guam DRT")
      transmittal = create(:general_transmittal, company: company)
      transmittal.items << GeneralTransmittalItem.from_non_employee_check(check, position: 0)
      check.update_columns(paid_at: Time.current, paid_by_id: admin_user.id, payment_date: Date.current, issued_outside_app: true)

      expect(GeneralTransmittalPdfGenerator).not_to receive(:new)
      post "/api/v1/admin/general_transmittals/#{transmittal.id}/generate_pdf"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Check for Guam DRT").and include("past paper check")
      expect(transmittal.reload.artifacts.count).to eq(0)
    end

    it "refuses a packet whose check was cleared and renumbered since it was added, naming the item" do
      check = create(:non_employee_check, :standalone, company: company, payable_to: "Guam DRT", check_number: "7000")
      transmittal = create(:general_transmittal, company: company)
      transmittal.items << GeneralTransmittalItem.from_non_employee_check(check, position: 0)
      check.update_columns(check_number: nil)
      check.update_columns(check_number: "7001")

      expect(GeneralTransmittalPdfGenerator).not_to receive(:new)
      post "/api/v1/admin/general_transmittals/#{transmittal.id}/generate_pdf"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Check for Guam DRT").and include("#7000").and include("#7001")
      expect(transmittal.reload.status).to eq("draft")
      expect(transmittal.artifacts.count).to eq(0)
    end

    it "treats a padded copy of the saved number as the same number" do
      check = create(:non_employee_check, :standalone, company: company, payable_to: "Guam DRT", check_number: "7000")
      transmittal = create(:general_transmittal, company: company)
      transmittal.items << GeneralTransmittalItem.from_non_employee_check(check, position: 0)
      check.update_columns(check_number: "007000")

      post "/api/v1/admin/general_transmittals/#{transmittal.id}/generate_pdf"

      expect(response).to have_http_status(:ok)
    end

    it "takes the check write lock before the transmittal and locks the linked checks" do
      check = create(:non_employee_check, :standalone, company: company, payable_to: "Guam DRT", check_number: "7000")
      transmittal = create(:general_transmittal, company: company)
      transmittal.items << GeneralTransmittalItem.from_non_employee_check(check, position: 0)
      order = []
      allow(CheckWriteLock).to receive(:lock!).and_wrap_original do |original, **kwargs|
        order << :check_write_lock
        original.call(**kwargs)
      end
      allow(GeneralTransmittal).to receive(:lock).and_wrap_original do |original, *args|
        order << :transmittal
        original.call(*args)
      end

      post "/api/v1/admin/general_transmittals/#{transmittal.id}/generate_pdf"

      expect(response).to have_http_status(:ok)
      expect(order.first(2)).to eq([ :check_write_lock, :transmittal ])
    end

    it "returns a conflict when a concurrent version allocation collides" do
      transmittal = create(:general_transmittal, :with_item, company: company)
      allow_any_instance_of(GeneralTransmittalArtifactService)
        .to receive(:generate!)
        .and_raise(ActiveRecord::RecordNotUnique)

      post "/api/v1/admin/general_transmittals/#{transmittal.id}/generate_pdf"

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to include("generated at the same time")
    end
  end
end
