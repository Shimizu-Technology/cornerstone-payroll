# frozen_string_literal: true

require "rails_helper"

RSpec.describe MultipartUploadBodyLimit do
  let(:type) { "multipart/form-data; boundary=sample" }
  let(:app) { ->(_env) { [ 200, {}, [ "passed" ] ] } }
  let(:middleware) { described_class.new(app) }

  def request_env(path, length:, input: StringIO.new, content_type: type)
    env = Rack::MockRequest.env_for("/", method: "POST")
    env.merge!("PATH_INFO" => path, "CONTENT_TYPE" => content_type, "rack.input" => input)
    env["CONTENT_LENGTH"] = length.to_s unless length.nil?
    env
  end

  route_limits = {
    "/api/v1/admin/employee_app_settings/logo" => 1_572_864,
    "/api/v1/client/employee_app_settings/logo" => 1_572_864,
    "//api/v1/client/employee_app_settings/logo.json/" => 1_572_864,
    "/api/v1/admin/employees/123/signed_form_uploads" => 11.megabytes,
    "/api/v1/client/employees/123/signed_form_uploads" => 11.megabytes,
    "/api/v1/admin/employees/123/w9/paper_upload" => 11.megabytes,
    "/api/v1/client/employees/123/w9/paper_upload" => 11.megabytes,
    "/api/v1/admin/client_documents" => 51.megabytes,
    "/api/v1/client/documents" => 51.megabytes,
    "/api/v1/client/payroll_submission_periods/example/submissions" => 51.megabytes,
    "/api/v1/admin/payroll_submission_periods/example/drafts" => 51.megabytes,
    "/api/v1/admin/timecards" => 51.megabytes,
    "/api/v1/admin/pay_periods/123/preview_timecard_import" => 11.megabytes,
    "/api/v1/admin/employee_bulk_imports/preview" => 11.megabytes,
    "/api/v1/admin/pay_periods/123/preview_import" => 2 * PayrollIntake::PreviewService::MAX_FILE_BYTES + 1.megabyte,
    "/api/v1/admin/pay_periods/123/payroll_intake_imports/preview" => 10 * PayrollIntake::PreviewService::MAX_FILE_BYTES + 1.megabyte,
    "/api/v1/admin/historical_imports/preview" => 151.megabytes,
    "/api/v1/admin/prior_provider_histories" => 117.megabytes,
    "/api/v1/admin/prior_provider_histories/import_register" => 6.megabytes,
    "/api/v1/admin/quickbooks_stub_upload/preview" => 11.megabytes,
    "/api/v1/admin/quickbooks_stub_upload/view_page" => 11.megabytes,
    "/api/v1/admin/quickbooks_stub_upload/confirm" => 11.megabytes,
    "/api/v1/admin/payroll_filing_records/events" => 26.megabytes,
    "/api/v1/admin/agency_notices/123/documents" => 26.megabytes,
    "/api/v1/admin/form_941x_corrections/123/external_original_evidence" => 26.megabytes,
    "/api/v1/admin/form_941x_corrections/123/statute_extension_evidence" => 26.megabytes,
    "/api/v1/admin/w2c_correction_batches/123/external_original_evidence" => 26.megabytes,
    "/api/v1/admin/invoice_billing_profiles/123/logo" => 2.megabytes,
    "/api/v1/admin/invoice_billing_profiles/123/sample_pdf" => 2.megabytes,
    "/api/v1/admin/invoices/import" => 16.megabytes,
    "/api/v1/admin/expenses/123/upload_artifact" => 16.megabytes,
    "/api/v1/tax_practice/returns/123/documents" => 51.megabytes,
    "/api/v1/tax_portal/returns/123/documents" => 51.megabytes,
    "/api/v1/admin/invoice_chat_sessions/123/message" => 4 * InvoiceAiAttachmentContentService::MAX_ATTACHMENT_BYTES + 1.megabyte,
    "/api/v1/other" => 26.megabytes
  }

  route_limits.each do |path, limit|
    it "caps the body at #{limit} bytes for #{path}" do
      input = StringIO.new
      expect(input).not_to receive(:read)
      expect(app).to receive(:call).twice.and_call_original

      expect(middleware.call(request_env(path, length: limit - 1, input: input)).first).to eq(200)
      expect(middleware.call(request_env(path, length: limit, input: input)).first).to eq(200)
      expect(middleware.call(request_env(path, length: limit + 1, input: input)).first).to eq(413)
    end
  end

  it "rejects an oversized body before Rack parses it and preserves CORS in the Rails stack" do
    path = "/api/v1/admin/employees/123/signed_form_uploads"
    origin = "http://localhost:5173"
    input = StringIO.new
    expect(input).not_to receive(:read)
    env = request_env(path, length: 12.megabytes, input: input).merge("HTTP_ORIGIN" => origin)
    status, headers, body = Rails.application.call(env)

    expect(status).to eq(413)
    expect(headers["content-type"]).to eq("application/json")
    expect(headers["cache-control"]).to eq("no-store")
    expect(headers["access-control-allow-origin"]).to eq(origin)
    expect(JSON.parse(body.each.to_a.join).fetch("error")).to include("upload is too large")
  ensure
    body.close if body.respond_to?(:close)
  end

  it "rejects an oversized stream without Content-Length after reading just one byte over the limit" do
    path = "/api/v1/client/employee_app_settings/logo"
    input = StringIO.new("a" * 1_600_000)
    expect(app).not_to receive(:call)

    status, _headers, body = middleware.call(request_env(path, length: nil, input: input))

    expect(status).to eq(413)
    expect(input.pos).to eq(1_572_865)
    expect(JSON.parse(body.join).fetch("error")).to include("logo must be 1 MB or smaller")
  end

  it "lets Rack parse an in-limit chunked upload and closes the buffered input with the response" do
    path = "/api/v1/client/documents"
    multipart = "--sample\r\nContent-Disposition: form-data; name=\"file\"; filename=\"sample.txt\"\r\n" \
      "Content-Type: text/plain\r\n\r\nsample bytes\r\n--sample--\r\n"
    buffered_input = nil
    parser = lambda do |env|
      buffered_input = env.fetch("rack.input")
      expect(env.fetch("CONTENT_LENGTH")).to eq(multipart.bytesize.to_s)
      expect(env).not_to have_key("HTTP_TRANSFER_ENCODING")
      file = Rack::Request.new(env).POST.fetch("file").fetch(:tempfile)
      [ 200, {}, [ file.read ] ]
    ensure
      file&.close!
    end
    env = request_env(path, length: nil, input: StringIO.new(multipart))
    env["HTTP_TRANSFER_ENCODING"] = "chunked"

    status, _headers, body = described_class.new(parser).call(env)
    expect(status).to eq(200)
    expect(body.each.to_a).to eq([ "sample bytes" ])
    body.close
    expect(buffered_input).to be_closed
  ensure
    body.close if body.respond_to?(:close)
  end

  it "rejects malformed multipart lengths and leaves non-multipart requests alone" do
    path = "/api/v1/client/employee_app_settings/logo"
    expect(middleware.call(request_env(path, length: "12abc")).first).to eq(413)
    expect(middleware.call(request_env(path, length: 100.megabytes, content_type: "application/json")).first).to eq(200)
  end
end
