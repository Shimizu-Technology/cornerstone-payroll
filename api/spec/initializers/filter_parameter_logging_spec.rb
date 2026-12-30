require "rails_helper"

RSpec.describe "Cable request log filtering" do
  it "redacts the native ticket without changing the request used for authentication" do
    environment = Rails.application.env_config.merge(
      Rack::MockRequest.env_for("/cable?ticket=synthetic-cable-ticket&client_hint=2")
    )
    request = ActionDispatch::Request.new(environment)

    expect(request.filtered_path).to include("ticket=[FILTERED]", "client_hint=2")
    expect(request.filtered_path).not_to include("synthetic-cable-ticket")
    expect(request.query_parameters["ticket"]).to eq("synthetic-cable-ticket")
  end
end

RSpec.describe "HR checklist request log filtering" do
  it "redacts note text in request parameters and URLs without changing the request" do
    environment = Rails.application.env_config.merge(
      Rack::MockRequest.env_for("/api/v1/admin/employees/1/hr_tasks/2?note=synthetic-checklist-note&lock_version=0")
    )
    request = ActionDispatch::Request.new(environment)

    expect(request.filtered_path).to include("note=[FILTERED]", "lock_version=0")
    expect(request.filtered_parameters).to include("note" => "[FILTERED]", "lock_version" => "0")
    expect(request.query_parameters.fetch("note")).to eq("synthetic-checklist-note")
  end
end

RSpec.describe "Withholding letter request log filtering" do
  it "masks nested letter references and adjustments but keeps unrelated references" do
    raw_query = "letter%5Breference%5D=TEST-ONLY&letter%5Badjustments%5D%5Bcustom%5D=19.50&reference=keep"
    request = ActionDispatch::Request.new(Rails.application.env_config.merge(Rack::MockRequest.env_for("/api/v1/test?#{raw_query}")))
    expect(request.filtered_path).not_to include("TEST-ONLY", "19.50")
    expect(request.filtered_path).to include("reference=keep")
    expect(request.filtered_parameters).to include("letter" => {
      "reference" => "[FILTERED]", "adjustments" => "[FILTERED]"
    }, "reference" => "keep")
  end
end

RSpec.describe "W-2c request log filtering" do
  let(:filter) { ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters) }

  it "masks W-2c reference fields by name and SSN-shaped values under any key" do
    filtered = filter.filter(
      "ssa_external_original_reference" => { "confirmation_number" => "EXT-1" },
      "drt_sibling_tracking" => { "reference" => "GT-1" },
      "confirmation_number" => "EXT-2", "provider_label" => "Prior provider", "attestation_note" => "x", "void_reason" => "y",
      "reference" => "123-45-6789", "comment" => "SSN was 123456789", "spaced" => "123 45 6789", "nested" => { "deep" => [ "123456789" ] }
    )

    expect(filtered).to include(
      "ssa_external_original_reference" => "[FILTERED]", "drt_sibling_tracking" => "[FILTERED]", "confirmation_number" => "[FILTERED]",
      "provider_label" => "[FILTERED]", "attestation_note" => "[FILTERED]", "void_reason" => "[FILTERED]",
      "reference" => "[FILTERED]", "comment" => "[FILTERED]", "spaced" => "[FILTERED]", "nested" => { "deep" => [ "[FILTERED]" ] }
    )
  end

  it "keeps ordinary references, digests, and longer numbers readable" do
    digest = "1234567890abcdef#{'0' * 48}"
    filtered = filter.filter("reference" => "keep", "digest" => digest, "batch" => "GT-1234567890", "zip_plus" => "96910-1234")

    expect(filtered).to include("reference" => "keep", "digest" => digest, "batch" => "GT-1234567890", "zip_plus" => "96910-1234")
  end

  it "masks an SSN-shaped value in the query string" do
    environment = Rails.application.env_config.merge(Rack::MockRequest.env_for("/api/v1/admin/w2c_correction_batches/1?reference=123-45-6789&page=2"))
    request = ActionDispatch::Request.new(environment)

    expect(request.filtered_path).to include("reference=[FILTERED]", "page=2")
    expect(request.filtered_path).not_to include("6789")
  end

  it "masks a nine-digit JSON number but keeps IDs, counts, versions, years, and cents" do
    filtered = filter.filter(
      "reference" => 123_456_789, "drt" => { "notes" => [ 123_456_789 ] }, "float_reference" => 123_456_789.0,
      "id" => 123_456_789, "employee_id" => 123_456_789, "employee_ids" => [ 123_456_789 ], "lock_version" => 123_456_789,
      "tax_year" => 2025, "sequence_number" => 123_456_789, "item_count" => 123_456_789, "amount_cents" => 123_456_789,
      "short" => 12_345_678, "long" => 1_234_567_890
    )

    expect(filtered).to include(
      "reference" => "[FILTERED]", "drt" => { "notes" => [ "[FILTERED]" ] }, "float_reference" => "[FILTERED]",
      "id" => 123_456_789, "employee_id" => 123_456_789, "employee_ids" => [ 123_456_789 ], "lock_version" => 123_456_789,
      "tax_year" => 2025, "sequence_number" => 123_456_789, "item_count" => 123_456_789, "amount_cents" => 123_456_789,
      "short" => 12_345_678, "long" => 1_234_567_890
    )
  end

  it "masks a nine-digit JSON number in request parameters" do
    environment = Rails.application.env_config.merge(Rack::MockRequest.env_for(
      "/api/v1/admin/w2c_correction_batches/1", method: "PATCH", "CONTENT_TYPE" => "application/json",
      input: { reference: 123_456_789, lock_version: 3 }.to_json
    ))
    request = ActionDispatch::Request.new(environment)

    expect(request.filtered_parameters).to include("reference" => "[FILTERED]", "lock_version" => 3)
  end

  it "masks a percent-encoded SSN in the query string and parsed parameters" do
    environment = Rails.application.env_config.merge(
      Rack::MockRequest.env_for("/api/v1/admin/w2c_correction_batches/1?reference=123%2D45%2D6789&lower=123%2d45%2d6789&spaced=123%2045%206789&keep=keep")
    )
    request = ActionDispatch::Request.new(environment)

    expect(request.filtered_path).to include("reference=[FILTERED]", "lower=[FILTERED]", "spaced=[FILTERED]", "keep=keep")
    expect(request.filtered_path).not_to include("6789")
    expect(request.filtered_parameters).to include("reference" => "[FILTERED]", "lower" => "[FILTERED]", "keep" => "keep")
    expect(request.query_parameters.fetch("reference")).to eq("123-45-6789")
  end

  it "masks a separated SSN right after letters while keeping digests and UUIDs readable" do
    environment = Rails.application.env_config.merge(
      Rack::MockRequest.env_for("/api/v1/admin/w2c_correction_batches/1?reference=ref123%2D45%2D6789&spaced=ref123%2045%206789&keep=keep")
    )
    request = ActionDispatch::Request.new(environment)

    expect(request.filtered_path).to include("reference=[FILTERED]", "spaced=[FILTERED]", "keep=keep")
    expect(request.filtered_path).not_to include("6789")
    expect(request.filtered_parameters).to include("reference" => "[FILTERED]", "spaced" => "[FILTERED]", "keep" => "keep")

    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    uuid = "a1b2c3d4-e5f6-4789-8abc-123456789def"
    digest = "ab123456789cd#{'f' * 51}"
    filtered = filter.filter("reference" => "ref123-45-6789", "uuid" => uuid, "digest" => digest, "tail" => "x123456789y")
    expect(filtered).to include("reference" => "[FILTERED]", "uuid" => uuid, "digest" => digest, "tail" => "x123456789y")
  end

  it "masks Form 941-X Schedule B, Part 2 certifications, CAWR certification, Part 4 explanation, and MeF rejection parameters" do
    filtered = filter.filter(
      "amended_schedule_b" => { "depositor_schedule" => "semiweekly", "target_total_liability" => "10124.00" },
      "part2_certifications" => { "near_expiration_protective_claim" => true, "line_43_protective_claim_explanation" => "Pending consent" },
      "cawr_w2_certification" => { "line_3_certified" => true, "explanation" => "Current year W-2s not filed" },
      "part4_explanation" => "Omitted bonus wages",
      "mef_submission_id" => "MEF-SUB-9901",
      "reject_codes" => [ "F941X-001" ],
      "mef_rejection" => { "mef_submission_id" => "MEF-SUB-9901", "reject_codes" => [ "F941X-001" ] },
      "schedule_b_mode" => "reconciled_amended_schedule_b"
    )

    expect(filtered).to include(
      "amended_schedule_b" => "[FILTERED]",
      "part2_certifications" => "[FILTERED]",
      "cawr_w2_certification" => "[FILTERED]",
      "part4_explanation" => "[FILTERED]",
      "mef_submission_id" => "[FILTERED]",
      "reject_codes" => "[FILTERED]",
      "mef_rejection" => "[FILTERED]",
      "schedule_b_mode" => "reconciled_amended_schedule_b"
    )
  end

  it "masks reference and approved_on on /w2c_correction_batches/:id/form_8508_waiver while leaving bare reference readable elsewhere" do
    captured_env = nil
    middleware = W2cForm8508WaiverLogPrivacy.new(->(env) { captured_env = env; [ 200, {}, [ "ok" ] ] })

    waiver_env = Rails.application.env_config.merge(
      Rack::MockRequest.env_for(
        "/api/v1/admin/w2c_correction_batches/42/form_8508_waiver?reference=WAIVER-QS-1&%72eference=WAIVER-QS-2&approved_on=2026-02-10",
        method: "POST",
        "CONTENT_TYPE" => "application/json",
        input: { reference: "IRS-8508-BODY-9", approved_on: "2026-02-11", lock_version: 2 }.to_json
      )
    )
    middleware.call(waiver_env)
    waiver_request = ActionDispatch::Request.new(captured_env)

    expect(waiver_request.filtered_path).to include("reference=[FILTERED]", "approved_on=[FILTERED]")
    expect(waiver_request.filtered_path).not_to include("WAIVER-QS-1", "WAIVER-QS-2", "2026-02-10")
    expect(waiver_request.filtered_parameters).to include(
      "reference" => "[FILTERED]",
      "approved_on" => "[FILTERED]",
      "lock_version" => 2
    )

    other_env = Rails.application.env_config.merge(
      Rack::MockRequest.env_for(
        "/api/v1/admin/w2c_correction_batches?reference=keep-me",
        method: "GET"
      )
    )
    middleware.call(other_env)
    other_request = ActionDispatch::Request.new(captured_env)

    expect(other_request.filtered_path).to include("reference=keep-me")
    expect(other_request.filtered_parameters).to include("reference" => "keep-me")
  end
end

RSpec.describe "Internal Tax staff verification request log filtering" do
  it "redacts token in JSON body while keeping origin readable" do
    environment = Rails.application.env_config.merge(
      Rack::MockRequest.env_for(
        "/api/v1/internal/tax_staff_access/verify",
        method: "POST",
        "CONTENT_TYPE" => "application/json",
        input: { token: "eyJhbGciOiJSUzI1NiJ9.synthetic-jwt-payload.signature", origin: "https://tax.example.test" }.to_json
      )
    )
    request = ActionDispatch::Request.new(environment)

    expect(request.filtered_parameters).to include(
      "token" => "[FILTERED]",
      "origin" => "https://tax.example.test"
    )
  end
end

RSpec.describe "Phone clock location request log filtering" do
  it "masks location coordinates in filtered parameters and query strings while leaving request parameters intact" do
    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    filtered = filter.filter(
      "site_id" => "31",
      "work_category_id" => "7",
      "location_label" => "Harbor Yard",
      "location" => { "status" => "captured", "latitude" => 13.4746, "longitude" => 144.7506, "accuracy_meters" => 12 }
    )

    expect(filtered).to eq(
      "site_id" => "31",
      "work_category_id" => "7",
      "location_label" => "Harbor Yard",
      "location" => "[FILTERED]"
    )

    direct = filter.filter("latitude" => 13.4746, "longitude" => 144.7506, "accuracy_meters" => 12, "radius_meters" => 150)
    expect(direct).to eq("latitude" => "[FILTERED]", "longitude" => "[FILTERED]", "accuracy_meters" => "[FILTERED]", "radius_meters" => 150)

    environment = Rails.application.env_config.merge(
      Rack::MockRequest.env_for(
        "/api/v1/employee/clock/in?location%5Blatitude%5D=13.4746&location%5Blongitude%5D=144.7506&site_id=31",
        method: "POST",
        "CONTENT_TYPE" => "application/json",
        input: {
          site_id: "31",
          work_category_id: "7",
          location: { status: "captured", latitude: 13.4746, longitude: 144.7506, accuracy_meters: 12 }
        }.to_json
      )
    )
    request = ActionDispatch::Request.new(environment)

    expect(request.filtered_path).not_to include("13.4746", "144.7506")
    expect(request.filtered_path).to include("site_id=31")
    expect(request.filtered_parameters).to include("site_id" => "31", "work_category_id" => "7", "location" => "[FILTERED]")
    expect(request.request_parameters["location"]).to eq(
      "status" => "captured", "latitude" => 13.4746, "longitude" => 144.7506, "accuracy_meters" => 12
    )
  end
end

RSpec.describe "Phone number lookup request log filtering" do
  it "masks phone_number in JSON request bodies and query strings without altering the parsed value" do
    environment = Rails.application.env_config.merge(
      Rack::MockRequest.env_for(
        "/api/v1/admin/users/lookup_phone_number?phone_number=%2B16715550108",
        method: "POST",
        "CONTENT_TYPE" => "application/json",
        input: { phone_number: "+16715550108" }.to_json
      )
    )
    request = ActionDispatch::Request.new(environment)

    expect(request.filtered_path).not_to include("6715550108")
    expect(request.filtered_path).to include("phone_number=[FILTERED]")
    expect(request.filtered_parameters).to include("phone_number" => "[FILTERED]")
    expect(request.request_parameters["phone_number"]).to eq("+16715550108")
  end
end

RSpec.describe "SSA filing address request log filtering" do
  it "redacts the Address for SSA filing lines in bodies and query strings" do
    raw_query = "employee%5Bssa_address_line1%5D=777+PSV+Rd+%23305&ssa_address_line2=Unit+9&lock_version=1"
    request = ActionDispatch::Request.new(Rails.application.env_config.merge(Rack::MockRequest.env_for("/api/v1/test?#{raw_query}")))
    expect(request.filtered_path).not_to include("PSV", "Unit+9")
    expect(request.filtered_parameters).to include("employee" => { "ssa_address_line1" => "[FILTERED]" },
                                                    "ssa_address_line2" => "[FILTERED]", "lock_version" => "1")
  end
end

RSpec.describe "Payroll changes and payload request log filtering" do
  let(:changes) { [ { type: "new_hire", name: "Synthetic Newhire", starting_wage: "19.75", hours: "41" } ].to_json }

  def request_for(url, params = nil)
    options = params ? { method: "POST", params: params } : {}
    ActionDispatch::Request.new(Rails.application.env_config.merge(Rack::MockRequest.env_for(url, options)))
  end

  def multipart(params)
    file = Rack::Multipart::UploadedFile.new(io: StringIO.new("synthetic"), filename: "hours.txt")
    request_for("/api/v1/test", params.merge("attachments" => [ file ]))
  end

  it "masks each field sent as one string in a multipart form without altering the parsed value" do
    %w[changes payload].each do |field|
      request = multipart(field => changes, "step" => "2")

      expect(request.media_type).to eq("multipart/form-data")
      expect(request.filtered_parameters).to include(field => "[FILTERED]", "step" => "2")
      expect(JSON.parse(request.request_parameters[field]).first["name"]).to eq("Synthetic Newhire")
    end
  end

  it "masks strings the server later refuses, whatever their shape or encoding" do
    [ "/* import */{\"provider_name\":\"Synthetic\"}", '[1,{"name":"Synthetic"}]', "[1250.50,678901234567]", "Synthetic" ].each do |value|
      expect(multipart("changes" => value).filtered_parameters).to include("changes" => "[FILTERED]")
    end
    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    expect(filter.filter("payload" => "{\"name\":\"\xFFSynthetic\"}")).to eq("payload" => "[FILTERED]")
  end

  it "masks a parsed history draft" do
    request = request_for("/api/v1/test", { "payload" => { "employees" => [ { "source_employee_name" => "Synthetic Newhire" } ] }, "step" => "2" })

    expect(request.filtered_parameters).to include("payload" => "[FILTERED]", "step" => "2")
  end

  it "masks the request-start line, plain, nested or encoded twice" do
    once = ERB::Util.url_encode(changes)
    path = request_for("/api/v1/test?changes=#{once}&form%5Bchanges%5D=#{ERB::Util.url_encode(once)}&payload[0][label]=Synthetic&page=3").filtered_path

    expect(path).not_to include("Synthetic", "19.75")
    expect(path).to include("changes=[FILTERED]", "page=3")
  end

  it "keeps similar names readable" do
    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    values = { "no_changes" => "false", "changes_count" => "2", "title" => "[Payroll] Import finished" }

    expect(filter.filter(values)).to eq(values)
  end
end
