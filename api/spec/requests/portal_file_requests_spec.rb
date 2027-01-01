# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Portal file requests", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  let(:org) { create(:organization) }
  let(:company) { create(:company, organization: org) }
  let(:other_company) { create(:company, organization: org) }
  let(:client) { create(:user, company: company, organization: org, role: "client", created_at: 1.year.ago) }
  let(:staff) { create(:user, company: company, organization: org, role: "accountant", created_at: 1.year.ago, name: "Dafne Staff") }
  let(:employee) { create(:employee, company: company, first_name: "Riley", last_name: "Cook") }
  let!(:schedule) { manual_biweekly_schedule!(company) }
  let!(:pay_period) { create(:pay_period, company: company, start_date: Date.new(2026, 11, 2), end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 20)) }
  let(:period_ref) { "2026-11-02_2026-11-15" }

  before do
    travel_to Time.zone.parse("2026-11-17 02:00:00 UTC")
    allow(ClientPortalThreadChannel).to receive(:broadcast_thread)
    create(:company_assignment, user: staff, company: company)
    create(:company_assignment, user: client, company: company)
    PortalNotificationRecipient.create!(company: company, user: staff)
    as_staff
  end

  after { travel_back }

  def as_staff
    [ Api::V1::Admin::PortalFileRequestsController, Api::V1::Admin::PortalThreadsController, Api::V1::Admin::PayrollSubmissionPeriodsController ].each do |controller|
      stub_portal_user(controller, staff, company)
    end
  end

  def as_client(user = client, target = company)
    [ Api::V1::Client::PortalFileRequestsController, Api::V1::Client::PortalThreadsController, Api::V1::Client::PayrollSubmissionPeriodsController ].each do |controller|
      stub_portal_user(controller, user, target)
    end
  end

  def request_file(**params)
    post "/api/v1/admin/portal_file_requests", params: { title: "Riley's timesheet", category: "payroll_source",
      employee_id: employee.id, payroll_submission_period_ref: period_ref, due_on: "2026-11-18",
      body: "Please send Riley's paper timesheet.", idempotency_key: "request-1" }.merge(params)
  end

  def client_file(**attrs)
    create(:client_document, { company: company, uploaded_by: client, title: "Riley timesheet.pdf", category: "payroll_source" }.merge(attrs))
  end

  def respond_with(request_id, documents, key: SecureRandom.uuid, body: "Here it is")
    post "/api/v1/client/portal_file_requests/#{request_id}/respond", params: { body: body, document_ids: documents.map(&:id), idempotency_key: key }
  end

  def data
    response.parsed_body.fetch("data")
  end

  describe "the list of files still needed" do
    def titles
      get "/api/v1/admin/portal_file_requests"
      expect(response).to have_http_status(:ok), response.body
      data.pluck("title")
    end

    it "shows this client's open requests, newest first, and drops finished ones" do
      request_file(title: "First file", idempotency_key: "list-1")
      travel 1.minute
      request_file(title: "Second file", idempotency_key: "list-2", employee_id: nil)
      travel 1.minute
      request_file(title: "Finished file", idempotency_key: "list-3")
      post "/api/v1/admin/portal_file_requests/#{PortalFileRequest.find_by!(title: "Finished file").id}/withdraw", params: { idempotency_key: "list-4" }
      expect(response).to have_http_status(:created), response.body
      as_client
      respond_with(PortalFileRequest.find_by!(title: "First file").id, [ client_file ])
      expect(response).to have_http_status(:created), response.body
      as_staff

      expect(titles).to eq([ "Second file", "First file" ])
      expect(data.first).to include("status" => "requested", "due_on" => "2026-11-18", "requested_by_name" => "Dafne Staff")
      expect(data.last).to include("status" => "responded", "employee_name" => "Riley Cook")
      expect(response.parsed_body.fetch("meta")).to include("total_count" => 2)
    end

    it "never shows another client's requests" do
      request_file(title: "Ours")
      stub_portal_user(Api::V1::Admin::PortalFileRequestsController, staff, other_company)
      create(:company_assignment, user: staff, company: other_company)
      expect(titles).to eq([])
    end

    it "refuses client managers, client viewers and employees" do
      request_file
      people = [ client, create(:user, company: company, organization: org, role: "client", client_access_level: "viewer"),
        create(:user, company: company, organization: org, role: "employee") ]
      people.each do |person|
        stub_portal_user(Api::V1::Admin::PortalFileRequestsController, person, company)
        get "/api/v1/admin/portal_file_requests"
        expect(response).to have_http_status(:forbidden), "#{person.role}: #{response.status}"
      end
    end
  end

  it "runs request, response, ask again and accept, with both sides seeing each state" do
    request_file
    expect(response).to have_http_status(:created)
    request = PortalFileRequest.find(data.fetch("id"))
    period = PayrollSubmissionPeriod.find_by!(company_id: company.id, start_date: Date.new(2026, 11, 2))
    expect(period.pay_period_id).to eq(pay_period.id)
    expect(request).to have_attributes(status: "requested", employee_id: employee.id, payroll_submission_period_id: period.id,
      due_on: Date.new(2026, 11, 18), client_portal_thread_id: period.client_portal_thread_id)
    expect(response.parsed_body.dig("thread", "messages", 0)).to include("kind" => "file_request", "body" => "Please send Riley's paper timesheet.")
    expect(response.parsed_body.dig("thread", "messages", 0, "file_request")).to include("status" => "requested", "employee_name" => "Riley Cook",
      "payroll_submission_period_label" => period.label)
    expect(PortalNotificationEvent.find_by!(event_type: "file_requested").metadata).to include("file_request_id" => request.id)
    expect(PortalNotificationEvent.where(event_type: "staff_reply")).to be_empty

    # A retried request returns the saved one.
    expect { request_file }.not_to change(PortalFileRequest, :count)
    expect(response).to have_http_status(:ok)

    as_client
    get "/api/v1/client/portal_threads/#{request.client_portal_thread_id}"
    expect(data.fetch("open_file_request_count")).to eq(1)
    expect(data.dig("messages", 0, "file_request", "status_label")).to eq("Waiting for the file")

    first = client_file
    respond_with(request.id, [ first ], key: "answer-1")
    expect(response).to have_http_status(:created)
    first_answer = response.parsed_body.dig("message", "id")
    expect(response.parsed_body.dig("message", "documents", 0, "id")).to eq(first.id)
    expect(request.reload).to have_attributes(status: "responded", last_response_message_id: first_answer, responded_by_id: client.id)
    expect(PortalNotificationEvent.find_by!(event_type: "file_request_responded").metadata).to include("attachment_count" => 1)
    expect(PortalNotificationEvent.where(event_type: "client_message")).to be_empty
    respond_with(request.id, [ first ], key: "answer-1")
    expect(response).to have_http_status(:ok)
    expect(request.messages.where(kind: "file_response").count).to eq(1)

    as_staff
    post "/api/v1/admin/portal_file_requests/#{request.id}/ask_again", params: { body: "This is October's. Please send November.", response_message_id: first_answer }
    expect(response).to have_http_status(:created)
    expect(request.reload.status).to eq("requested")

    as_client
    second = client_file(title: "Riley November.pdf")
    respond_with(request.id, [ second ])
    second_answer = response.parsed_body.dig("message", "id")

    as_staff
    post "/api/v1/admin/portal_file_requests/#{request.id}/accept", params: { response_message_id: first_answer }
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to eq("The client sent a newer file. Review it first.")
    post "/api/v1/admin/portal_file_requests/#{request.id}/accept", params: { response_message_id: second_answer, body: "Got it, thanks." }
    expect(response).to have_http_status(:created)
    expect(request.reload).to have_attributes(status: "accepted", resolved_by_id: staff.id)
    expect(data).to include("status_label" => "Accepted")

    as_client
    respond_with(request.id, [ client_file ])
    expect(response).to have_http_status(:conflict)
    get "/api/v1/client/portal_threads/#{request.client_portal_thread_id}"
    expect(data.fetch("messages").map { |message| message["kind"] }).to eq(%w[file_request file_response file_request_asked_again file_response file_request_accepted])
    expect(data.fetch("open_file_request_count")).to eq(0)
    expect(AuditLog.where(company_id: company.id, action: %w[portal_file_requests#create portal_file_requests#respond portal_file_requests#ask_again portal_file_requests#accept])
      .order(:id).pluck(:action)).to eq(%w[portal_file_requests#create portal_file_requests#respond portal_file_requests#ask_again portal_file_requests#respond portal_file_requests#accept])
  end

  it "lets the client say the sent file was wrong, so the request waits for the right one" do
    request_file
    request = PortalFileRequest.find(data.fetch("id"))
    as_client
    respond_with(request.id, [ client_file ])
    answer = response.parsed_body.dig("message", "id")

    post "/api/v1/client/portal_file_requests/#{request.id}/mark_wrong_file", params: { response_message_id: answer, idempotency_key: "wrong-1" }
    expect(response).to have_http_status(:created)
    expect(data).to include("status" => "requested", "last_response_message_id" => answer, "last_response_set_aside_by" => "client")
    expect(response.parsed_body.fetch("message")).to include("kind" => "file_request_asked_again", "author_audience" => "client")
    expect(request.reload.status).to eq("requested")
    expect(PortalNotificationEvent.where(event_type: "file_request_responded").count).to eq(2)
    expect(AuditLog.where(company_id: company.id, action: "portal_file_requests#mark_wrong_file").count).to eq(1)

    # A retry replays; a second try on a request already waiting is refused.
    post "/api/v1/client/portal_file_requests/#{request.id}/mark_wrong_file", params: { response_message_id: answer, idempotency_key: "wrong-1" }
    expect(response).to have_http_status(:ok)
    post "/api/v1/client/portal_file_requests/#{request.id}/mark_wrong_file", params: { response_message_id: answer, idempotency_key: "wrong-2" }
    expect(response).to have_http_status(:conflict)
    # The same key naming another file is refused, not answered with the first one's success.
    post "/api/v1/client/portal_file_requests/#{request.id}/mark_wrong_file", params: { response_message_id: answer + 1000, idempotency_key: "wrong-1" }
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to eq("This retry key was used for a different message")
    # The ID is read once as a number, so the replay compares the same value the first try checked.
    post "/api/v1/client/portal_file_requests/#{request.id}/mark_wrong_file", params: { response_message_id: "0#{answer}", idempotency_key: "wrong-1" }
    expect(response).to have_http_status(:ok)
    post "/api/v1/client/portal_file_requests/#{request.id}/mark_wrong_file", params: { response_message_id: "not-a-file", idempotency_key: "wrong-1" }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.to_s).to include("Choose the file you reviewed")

    # Staff see the same state.
    as_staff
    get "/api/v1/admin/portal_threads/#{request.client_portal_thread_id}"
    expect(data.dig("messages", 0, "file_request")).to include("status" => "requested", "last_response_set_aside_by" => "client")

    # The right file clears the mark.
    as_client
    respond_with(request.id, [ client_file(title: "Right one.pdf") ])
    expect(data).to include("status" => "responded", "last_response_set_aside_by" => nil)
  end

  it "reads every reopened request's marks in one query, and keeps a file's Wrong file mark after a newer file" do
    requests = %w[one two three].map do |key|
      request_file(idempotency_key: "request-#{key}", title: "Timesheet #{key}")
      PortalFileRequest.find(data.fetch("id"))
    end
    as_client
    answers = requests.map do |request|
      respond_with(request.id, [ client_file(title: "#{request.title}.pdf") ])
      answer = response.parsed_body.dig("message", "id")
      post "/api/v1/client/portal_file_requests/#{request.id}/mark_wrong_file", params: { response_message_id: answer, idempotency_key: "wrong-#{request.id}" }
      expect(response).to have_http_status(:created)
      answer
    end
    thread_ids = requests.map(&:client_portal_thread_id).uniq

    as_staff
    marks_queries = []
    # The marks read: messages filtered by request and kind (values are bound, so match the columns).
    counter = lambda do |*, payload|
      sql = payload[:sql]
      marks_queries << sql if sql.include?('"client_portal_messages"."portal_file_request_id"') && sql.include?('"client_portal_messages"."kind"')
    end
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
      thread_ids.each { |id| get "/api/v1/admin/portal_threads/#{id}" }
    end
    expect(response).to have_http_status(:ok)
    expect(marks_queries.size).to eq(thread_ids.size)
    rows = thread_ids.flat_map do |id|
      get "/api/v1/admin/portal_threads/#{id}"
      data.fetch("messages")
    end
    expect(rows.select { |row| row["marked_wrong"] }.map { |row| row["id"] }).to match_array(answers)
    expect(rows.filter_map { |row| row.dig("file_request", "last_response_set_aside_by") }.uniq).to eq([ "client" ])

    period = PayrollSubmissionPeriod.find(requests.first.payroll_submission_period_id)
    marks_queries.clear
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { get "/api/v1/admin/payroll_submission_periods/#{period.id}" }
    expect(response).to have_http_status(:ok), response.body
    expect(data.fetch("file_requests").size).to eq(3)
    expect(marks_queries.size).to eq(1)

    # A newer file for the first request: the old one keeps its mark, the new one has none.
    as_client
    respond_with(requests.first.id, [ client_file(title: "Right one.pdf") ])
    newer = response.parsed_body.dig("message", "id")
    as_staff
    get "/api/v1/admin/portal_threads/#{requests.first.client_portal_thread_id}"
    by_id = data.fetch("messages").index_by { |row| row["id"] }
    expect(by_id.fetch(answers.first)["marked_wrong"]).to be(true)
    expect(by_id.fetch(newer)["marked_wrong"]).to be(false)
  end

  it "refuses a wrong-file step for an older file, another company, a view-only client or an employee" do
    request_file
    request = PortalFileRequest.find(data.fetch("id"))
    as_client
    respond_with(request.id, [ client_file ])
    first = response.parsed_body.dig("message", "id")
    respond_with(request.id, [ client_file(title: "Second.pdf") ])
    post "/api/v1/client/portal_file_requests/#{request.id}/mark_wrong_file", params: { response_message_id: first }
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to eq("A newer file was sent. Look at that one first.")
    current = request.reload.last_response_message_id

    other_client = create(:user, company: other_company, organization: org, role: "client")
    create(:company_assignment, user: other_client, company: other_company)
    viewer = create(:user, company: company, organization: org, role: "client", client_access_level: "viewer")
    create(:company_assignment, user: viewer, company: company)
    employee_user = create(:user, company: company, organization: org, role: "employee")

    as_client(other_client, other_company)
    post "/api/v1/client/portal_file_requests/#{request.id}/mark_wrong_file", params: { response_message_id: current }
    expect(response).to have_http_status(:not_found)
    [ viewer, employee_user ].each do |user|
      as_client(user, company)
      post "/api/v1/client/portal_file_requests/#{request.id}/mark_wrong_file", params: { response_message_id: current }
      expect(response).to have_http_status(:forbidden), user.role
    end
    expect(request.reload.status).to eq("responded")

    # Someone helping under the client's sign-in can't say it either.
    as_client
    allow(Current).to receive(:impersonated_session?).and_return(true)
    post "/api/v1/client/portal_file_requests/#{request.id}/mark_wrong_file", params: { response_message_id: current }
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "impersonated")
    expect(request.reload.status).to eq("responded")
  end

  it "keeps an unresolved request from marking the pay period complete" do
    company.update!(payroll_intake_source_types: [ "mosa_revel" ])
    period = PayrollSubmissions::Catalog.new(company: company).then { |catalog| catalog.materialize!(catalog.resolve(period_ref)) }
    period.update!(status: "draft_ready")
    request_file(idempotency_key: "blocking")
    request_id = data.fetch("id")

    get "/api/v1/admin/payroll_submission_periods/#{period.id}"
    expect(data.fetch("allowed_actions")).not_to include("mark_paid")
    expect(data.fetch("file_requests").map { |row| row["status"] }).to eq([ "requested" ])

    post "/api/v1/admin/payroll_submission_periods/#{period.id}/mark_paid"
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("Payroll files finish when the pay run is committed.")
    expect(period.reload.status).to eq("draft_ready")

    # A committed financial run does not hide an outstanding file request.
    pay_period.update_columns(status: "committed", committed_at: Time.current)
    get "/api/v1/admin/payroll_submission_periods/#{period.id}"
    expect(data).to include("status" => "in_review", "status_label" => "Requested files outstanding")

    # A response is not acceptance, so the period still cannot be completed.
    as_client
    get "/api/v1/client/payroll_submission_periods/#{period.id}"
    expect(data.fetch("file_requests").first).to include("title" => "Riley's timesheet", "status" => "requested")
    respond_with(request_id, [ client_file ])
    get "/api/v1/client/payroll_submission_periods/#{period.id}"
    expect(data).to include("status" => "in_review", "status_label" => "Requested files outstanding")
    as_staff
    post "/api/v1/admin/payroll_submission_periods/#{period.id}/mark_paid"
    expect(response).to have_http_status(:unprocessable_entity)

    post "/api/v1/admin/portal_file_requests/#{request_id}/withdraw", params: { body: "Found it in the Revel export." }
    expect(response).to have_http_status(:created)
    post "/api/v1/admin/payroll_submission_periods/#{period.id}/mark_paid"
    expect(response).to have_http_status(:unprocessable_entity)
    expect(period.reload.status).to eq("draft_ready")
    get "/api/v1/admin/payroll_submission_periods/#{period.id}"
    expect(data).to include("status" => "paid", "review_pay_period_id" => pay_period.id)
  end

  it "refuses a new request on a paid pay period" do
    period = PayrollSubmissions::Catalog.new(company: company).then { |catalog| catalog.materialize!(catalog.resolve(period_ref)) }
    period.update!(status: "paid")
    expect { request_file(idempotency_key: "paid") }.not_to change(PortalFileRequest, :count)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to eq("This pay period is paid, so it no longer takes file requests")

    # Also when staff start it from the period's own conversation.
    thread = create(:client_portal_thread, company: company, created_by: staff)
    period.update!(client_portal_thread: thread)
    expect { request_file(payroll_submission_period_ref: nil, thread_id: thread.id, idempotency_key: "paid-thread") }.not_to change(PortalFileRequest, :count)
    expect(response).to have_http_status(:conflict)
  end

  it "ties a request made in a period's conversation to that period, so it blocks Mark paid" do
    period = PayrollSubmissions::Catalog.new(company: company).then { |catalog| catalog.materialize!(catalog.resolve(period_ref)) }
    thread = create(:client_portal_thread, company: company, created_by: staff, subject: "Payroll #{period.label}")
    period.update!(client_portal_thread: thread, status: "draft_ready")
    request_file(payroll_submission_period_ref: nil, thread_id: thread.id, idempotency_key: "from-thread")
    expect(response).to have_http_status(:created)
    expect(PortalFileRequest.find(data.fetch("id")).payroll_submission_period_id).to eq(period.id)

    post "/api/v1/admin/payroll_submission_periods/#{period.id}/mark_paid"
    expect(response).to have_http_status(:unprocessable_entity)
    expect(period.reload.status).to eq("draft_ready")
  end

  it "rechecks the sent file under lock before accepting it" do
    request_file
    request_id = data.fetch("id")
    file = client_file
    as_client
    respond_with(request_id, [ file ])
    answer = response.parsed_body.dig("message", "id")

    as_staff
    file.update_columns(scan_status: "pending")
    post "/api/v1/admin/portal_file_requests/#{request_id}/accept", params: { response_message_id: answer }
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to eq("The file that was sent is still being checked for safety. Try accepting again shortly.")
    expect(PortalFileRequest.find(request_id).status).to eq("responded")

    file.update_columns(scan_status: "infected")
    post "/api/v1/admin/portal_file_requests/#{request_id}/accept", params: { response_message_id: answer }
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to eq("The file that was sent did not pass the safety check. Ask the client again instead.")
    expect(PortalFileRequest.find(request_id).status).to eq("responded")

    file.update_columns(scan_status: "clean", archived_at: Time.current, archived_by_id: staff.id)
    post "/api/v1/admin/portal_file_requests/#{request_id}/accept", params: { response_message_id: answer }
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to eq("The file that was sent is no longer available. Ask the client again instead.")
    expect(PortalFileRequest.find(request_id).messages.where(kind: "file_request_accepted")).to be_empty

    file.update_columns(archived_at: nil, archived_by_id: nil)
    post "/api/v1/admin/portal_file_requests/#{request_id}/accept", params: { response_message_id: answer }
    expect(response).to have_http_status(:created)
  end

  it "keeps several files of one response in order" do
    request_file
    request_id = data.fetch("id")
    first = client_file(title: "Week 1.pdf")
    second = client_file(title: "Week 2.pdf")
    as_client
    respond_with(request_id, [ second, first ])
    expect(response).to have_http_status(:created)
    expect(response.parsed_body.dig("message", "documents").map { |row| row["id"] }).to eq([ second.id, first.id ])
    message = ClientPortalMessage.find(response.parsed_body.dig("message", "id"))
    expect(message.attachments.pluck(:client_document_id, :position)).to eq([ [ second.id, 0 ], [ first.id, 1 ] ])
    expect(PortalNotificationEvent.where(event_type: "file_request_responded").sole.metadata).to include("attachment_count" => 2)
  end

  it "posts a request without a period in the chosen conversation, or in a new one, and reopens it if resolved" do
    thread = create(:client_portal_thread, company: company, created_by: client, status: "resolved", resolved_at: 1.day.ago, resolved_by: staff)
    request_file(payroll_submission_period_ref: nil, employee_id: nil, thread_id: thread.id, idempotency_key: "in-thread")
    expect(response).to have_http_status(:created)
    expect(data.fetch("thread_id")).to eq(thread.id)
    expect(thread.reload.status).to eq("open")

    request_file(payroll_submission_period_ref: nil, title: "Signed W-4 for Riley", category: "employee_onboarding", idempotency_key: "new-thread")
    expect(response.parsed_body.dig("thread", "subject")).to eq("File request: Signed W-4 for Riley")
  end

  it "refuses another company's employee, period, conversation or request" do
    foreign_employee = create(:employee, company: other_company)
    foreign_thread = create(:client_portal_thread, company: other_company)
    request_file(employee_id: foreign_employee.id)
    expect(response).to have_http_status(:not_found)
    request_file(thread_id: foreign_thread.id, payroll_submission_period_ref: nil)
    expect(response).to have_http_status(:not_found)
    request_file(payroll_submission_period_ref: "2025-01-01_2025-01-14")
    expect(response).to have_http_status(:not_found)
    expect(PortalFileRequest.count).to eq(0)

    request_file
    request_id = data.fetch("id")
    other_client = create(:user, company: other_company, organization: org, role: "client")
    create(:company_assignment, user: other_client, company: other_company)
    as_client(other_client, other_company)
    respond_with(request_id, [ create(:client_document, company: other_company, uploaded_by: other_client) ])
    expect(response).to have_http_status(:not_found)
    expect(PortalFileRequest.find(request_id).status).to eq("requested")
  end

  it "requires staff to choose the file type, instead of filing a blank one as a payroll file" do
    [ nil, "", "  " ].each do |category|
      request_file(category: category, idempotency_key: "blank-#{category.inspect}")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "category")).to eq([ "Choose a file type" ])
    end
    expect(PortalFileRequest.count).to eq(0)
    expect(PortalNotificationEvent.where(event_type: "file_requested")).to be_empty

    request_file(category: "employee_onboarding")
    expect(response).to have_http_status(:created)
    expect(PortalFileRequest.last.category).to eq("employee_onboarding")
  end

  it "lets only the client's staff ask for a file: not another company's, a client, a view-only client or an employee" do
    other_staff = create(:user, company: other_company, organization: org, role: "accountant")
    create(:company_assignment, user: other_staff, company: other_company)
    viewer = create(:user, company: company, organization: org, role: "client", client_access_level: "viewer")
    create(:company_assignment, user: viewer, company: company)
    employee_user = create(:user, company: company, organization: org, role: "employee")

    { other_staff => company, client => company, viewer => company, employee_user => company }.each do |user, target|
      stub_portal_user(Api::V1::Admin::PortalFileRequestsController, user, target)
      request_file(idempotency_key: "refused-#{user.id}")
      expect(response).to have_http_status(:forbidden), "#{user.role} #{user.client_access_level}"
      expect(response.parsed_body).not_to have_key("data")
    end
    expect(PortalFileRequest.count).to eq(0)
  end

  it "requires a file the client can see in the response" do
    request_file
    request_id = data.fetch("id")
    as_client
    respond_with(request_id, [])
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to eq("Attach the requested file")
    hidden = create(:client_document, company: company, uploaded_by: staff, visible_to_client: false, shared_by_staff: true)
    respond_with(request_id, [ hidden ])
    expect(response).to have_http_status(:unprocessable_entity)
    expect(PortalFileRequest.find(request_id).status).to eq("requested")
  end

  it "lists requests and responses in the Client Inbox without a duplicate conversation row" do
    stub_inbox = ->(user) { allow_any_instance_of(Api::V1::Admin::ClientInboxController).to receive(:current_user) { User.find(user.id) } }
    request_file(payroll_submission_period_ref: nil)
    request = PortalFileRequest.find(data.fetch("id"))
    stub_inbox.call(staff)

    get "/api/v1/admin/client_inbox", params: { status: "all", kind: "file_request" }
    row = response.parsed_body.fetch("data").sole
    expect(row).to include("kind" => "file_request", "title" => "File request: Riley's timesheet", "waiting" => false,
      "unread" => false, "state" => "requested", "thread_id" => request.client_portal_thread_id)
    # Asked and not answered: it waits on the client, and an empty staff list can say so.
    get "/api/v1/admin/client_inbox/counts"
    expect(response.parsed_body).not_to have_key("waiting_on_client")
    get "/api/v1/admin/client_inbox/counts", params: { include_waiting_on_client: "true" }
    expect(response.parsed_body.fetch("waiting_on_client")).to contain_exactly(include("id" => "file_request:#{request.id}", "kind" => "file_request",
      "title" => "File request: Riley's timesheet", "thread_id" => request.client_portal_thread_id, "company_id" => company.id))

    as_client
    # Uploaded in the request's composer, so the request row represents it.
    respond_with(request.id, [ client_file(uploaded_for_message: true) ])
    get "/api/v1/admin/client_inbox", params: { status: "waiting" }
    rows = response.parsed_body.fetch("data")
    expect(rows.map { |item| item["kind"] }).to eq([ "file_request" ])
    expect(rows.first).to include("waiting" => true, "unread" => true, "sender_name" => client.name, "state_label" => "File sent, waiting for Cornerstone")
    get "/api/v1/admin/client_inbox/counts"
    expect(response.parsed_body.fetch("data")).to include("waiting_file_requests" => 1, "unread_documents" => 0)

    # Showing the conversation clears the unread mark; acceptance clears the work.
    as_staff
    get "/api/v1/admin/portal_threads/#{request.client_portal_thread_id}"
    thread_data = data
    post "/api/v1/admin/portal_threads/#{request.client_portal_thread_id}/mark_read",
      params: { foreground: true, display_token: thread_data.fetch("display_token"), displayed_message_ids: thread_data.fetch("messages").map { |m| m["id"] } }, as: :json
    get "/api/v1/admin/client_inbox", params: { status: "all", kind: "file_request" }
    expect(response.parsed_body.dig("data", 0, "unread")).to be(false)
    post "/api/v1/admin/portal_file_requests/#{request.id}/accept", params: { response_message_id: request.reload.last_response_message_id }
    get "/api/v1/admin/client_inbox", params: { status: "waiting" }
    expect(response.parsed_body.fetch("data")).to be_empty
  end
  it "requires explicit acknowledgement to commit with requested or unaccepted client files and audits the decision" do
    ensure_verified_test_tax_years(2026)
    stub_portal_user(Api::V1::Admin::PayPeriodsController, staff, company)
    pay_period.update!(status: "calculated", calculated_at: Time.current)
    create(:payroll_item, company: company, employee: employee, pay_period: pay_period,
      hours_worked: 80, gross_pay: 1_200, net_pay: 1_100)
    request_file(idempotency_key: "commit-warning")
    request_id = data.fetch("id")
    post "/api/v1/admin/pay_periods/#{pay_period.id}/approve"
    expect(response).to have_http_status(:ok), response.body
    get "/api/v1/admin/pay_periods/#{pay_period.id}"
    expect(response.parsed_body.dig("pay_period", "outstanding_file_requests")).to include(
      include("id" => request_id, "title" => "Riley's timesheet", "status" => "requested"))
    [ nil, false, "false" ].each do |acknowledgement|
      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit", params: { acknowledge_outstanding_file_requests: acknowledgement }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("Acknowledge the outstanding client file requests")
      expect(pay_period.reload).to be_approved
    end
    # Sent files still need staff acceptance, so this requires the same acknowledgement.
    PortalFileRequest.find(request_id).update!(status: "responded")
    post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"
    expect(response).to have_http_status(:unprocessable_entity)
    post "/api/v1/admin/pay_periods/#{pay_period.id}/commit", params: { acknowledged_outstanding_file_request_ids: [ request_id ], expected_next_check_number: company.reload.next_check_number }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(pay_period.reload).to be_committed
    log = AuditLog.where(action: "pay_periods#commit", record_id: pay_period.id).last!
    expect(log.metadata).to include("acknowledge_outstanding_file_requests" => true,
      "acknowledged_outstanding_file_request_ids" => [ request_id ],
      "outstanding_file_requests" => [ { "id" => request_id, "title" => "Riley's timesheet", "status" => "responded" } ])
    expect(PortalFileRequest.find(request_id).status).to eq("responded")
  end
  def ready_for_commit
    ensure_verified_test_tax_years(2026)
    stub_portal_user(Api::V1::Admin::PayPeriodsController, staff, company)
    pay_period.update!(status: "calculated", calculated_at: Time.current)
    create(:payroll_item, company: company, employee: employee, pay_period: pay_period,
      hours_worked: 80, gross_pay: 1_200, net_pay: 1_100)
    post "/api/v1/admin/pay_periods/#{pay_period.id}/approve"
    expect(response).to have_http_status(:ok), response.body
  end

  it "refuses a new request arriving after an empty list was reviewed, then accepts the refreshed IDs" do
    ready_for_commit
    request_file
    request_id = data.fetch("id")
    post "/api/v1/admin/pay_periods/#{pay_period.id}/commit", params: {
      acknowledged_outstanding_file_request_ids: [], expected_next_check_number: company.next_check_number }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("outstanding_file_requests_changed")
    expect(pay_period.reload).to be_approved
    expect(AuditLog.where(action: "pay_periods#commit", record_id: pay_period.id)).to be_empty
    expect(pay_period.payroll_items.pluck(:check_number)).to eq([ nil ])
    post "/api/v1/admin/pay_periods/#{pay_period.id}/commit", params: {
      acknowledged_outstanding_file_request_ids: [ request_id ], expected_next_check_number: company.next_check_number }, as: :json
    expect(response).to have_http_status(:ok), response.body
  end

  it "refuses resolved or foreign request IDs rather than accepting a stale acknowledgement" do
    ready_for_commit
    request_file
    request = PortalFileRequest.find(data.fetch("id"))
    post "/api/v1/admin/portal_file_requests/#{request.id}/withdraw", params: { body: "No longer needed" }, as: :json
    expect(response).to have_http_status(:created)
    [ [ request.id ], [ request.id + 1000 ] ].each do |ids|
      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit", params: { acknowledged_outstanding_file_request_ids: ids }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("outstanding_file_requests_changed")
      expect(pay_period.reload).to be_approved
    end
    post "/api/v1/admin/pay_periods/#{pay_period.id}/commit", params: { acknowledged_outstanding_file_request_ids: [] }, as: :json
    expect(response).to have_http_status(:ok), response.body
  end

  # What the finalize window shows: each outstanding request's state and version.
  def shown_states
    get "/api/v1/admin/pay_periods/#{pay_period.id}"
    expect(response).to have_http_status(:ok)
    response.parsed_body.dig("pay_period", "outstanding_file_requests").map do |shown|
      { id: shown.fetch("id"), status: shown.fetch("status"), version: shown.fetch("lock_version") }
    end
  end

  def commit_with(states, ids: states.map { |state| state[:id] })
    post "/api/v1/admin/pay_periods/#{pay_period.id}/commit", as: :json, params: {
      acknowledged_outstanding_file_request_ids: ids, acknowledged_outstanding_file_request_states: states,
      expected_next_check_number: company.reload.next_check_number }
  end

  def expect_changed_list_refusal
    expect(response).to have_http_status(:conflict), response.body
    expect(response.parsed_body["code"]).to eq("outstanding_file_requests_changed")
    expect(response.parsed_body["error"]).to include("Review the updated list")
    expect(pay_period.reload).to be_approved
  end

  # A sent file, and the finalize window staff opened while it read "File sent".
  def sent_and_shown
    ready_for_commit
    request_file
    request = PortalFileRequest.find(data.fetch("id"))
    as_client
    respond_with(request.id, [ client_file ])
    expect(response).to have_http_status(:created)
    [ request, response.parsed_body.dig("message", "id"), shown_states ]
  end

  it "refuses a commit when a file shown as sent was since marked wrong, then commits from the state shown again" do
    request, answer, shown = sent_and_shown
    post "/api/v1/client/portal_file_requests/#{request.id}/mark_wrong_file", params: { response_message_id: answer, idempotency_key: "wrong-commit" }
    expect(response).to have_http_status(:created)
    commit_with(shown)
    expect_changed_list_refusal

    commit_with(shown_states)
    expect(response).to have_http_status(:ok), response.body
  end

  it "refuses a commit when the sent file was replaced and the request still reads File sent" do
    request, _answer, shown = sent_and_shown
    respond_with(request.id, [ client_file(title: "Riley timesheet corrected.pdf") ])
    expect(response).to have_http_status(:created)
    expect(request.reload.status).to eq("responded")
    expect(shown.first[:status]).to eq("responded")
    commit_with(shown)
    expect_changed_list_refusal

    commit_with(shown_states)
    expect(response).to have_http_status(:ok), response.body
  end

  it "refuses a commit when the file was marked wrong and a new one sent, back to File sent" do
    request, answer, shown = sent_and_shown
    post "/api/v1/client/portal_file_requests/#{request.id}/mark_wrong_file", params: { response_message_id: answer, idempotency_key: "wrong-resend" }
    respond_with(request.id, [ client_file(title: "Riley timesheet right one.pdf") ])
    expect(request.reload.status).to eq("responded")
    commit_with(shown)
    expect_changed_list_refusal

    commit_with(shown_states)
    expect(response).to have_http_status(:ok), response.body
  end

  it "refuses malformed states with the same plain refusal, never a 500" do
    request, _answer, shown = sent_and_shown
    state = shown.first
    [
      "responded",
      { id: request.id, status: "responded", version: state[:version] },
      [ "responded" ],
      [ { id: request.id, status: "responded" } ],
      [ state.merge(version: "one") ],
      [ state.merge(id: "x") ],
      [ state.merge(status: "") ],
      [ state, state ],
      [ state, state.merge(id: request.id + 1000) ],
      [],
      [ nil ],
      nil
    ].each do |states|
      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit", as: :json, params: {
        acknowledged_outstanding_file_request_ids: [ request.id ], acknowledged_outstanding_file_request_states: states,
        expected_next_check_number: company.reload.next_check_number }
      expect_changed_list_refusal
    end

    commit_with(shown)
    expect(response).to have_http_status(:ok), response.body
  end

  it "checks an older open tab that sends no states by ID only, as before" do
    request, _answer, _shown = sent_and_shown
    respond_with(request.id, [ client_file(title: "Riley timesheet corrected.pdf") ])
    post "/api/v1/admin/pay_periods/#{pay_period.id}/commit", as: :json, params: {
      acknowledged_outstanding_file_request_ids: [ request.id ], expected_next_check_number: company.reload.next_check_number }
    expect(response).to have_http_status(:ok), response.body
  end

  it "rejects a changed check counter without side effects, then commits from the number reviewed again" do
    ready_for_commit
    get "/api/v1/admin/pay_periods/#{pay_period.id}"
    seen_number = response.parsed_body.dig("pay_period", "check_number_summary", "next_check_number")
    company.update!(next_check_number: seen_number + 20)
    post "/api/v1/admin/pay_periods/#{pay_period.id}/commit", params: {
      acknowledged_outstanding_file_request_ids: [], expected_next_check_number: seen_number }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("check_number_changed")
    expect(pay_period.reload).to be_approved
    expect(pay_period.payroll_items.pluck(:check_number)).to eq([ nil ])
    expect(PayrollLiabilityPosting.where(pay_period: pay_period)).to be_empty
    expect(AuditLog.where(action: "pay_periods#commit", record_id: pay_period.id)).to be_empty
    get "/api/v1/admin/pay_periods/#{pay_period.id}"
    expect(response.parsed_body.dig("pay_period", "check_number_summary", "next_check_number")).to eq(seen_number + 20)
    post "/api/v1/admin/pay_periods/#{pay_period.id}/commit", params: {
      acknowledged_outstanding_file_request_ids: [], expected_next_check_number: seen_number + 20 }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(pay_period.payroll_items.pluck(:check_number)).to eq([ (seen_number + 20).to_s ])
  end

  it "surfaces ambiguous unlinked files to staff and blocks commit instead of choosing a run" do
    ready_for_commit
    request_file
    period = PortalFileRequest.find(data.fetch("id")).payroll_submission_period
    other = create(:pay_period, company: company, start_date: pay_period.start_date, end_date: pay_period.end_date, pay_date: pay_period.pay_date)
    period.update_column(:pay_period_id, nil) # Simulate ambiguous pre-rollout rows.
    get "/api/v1/admin/payroll_submission_periods/#{period.id}"
    expect(response).to have_http_status(:ok), response.body
    expect(data["pay_period_id"]).to be_nil
    expect(data["pay_period_link_error"]).to include(pay_period.id.to_s, other.id.to_s, "multiple pay runs")
    get "/api/v1/admin/pay_periods/#{pay_period.id}"
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("pay_period", "client_file_link_error")).to include("multiple pay runs")
    post "/api/v1/admin/pay_periods/#{pay_period.id}/commit", params: { acknowledged_outstanding_file_request_ids: [] }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("multiple pay runs")
    expect(pay_period.reload).to be_approved
    period.update!(pay_period: pay_period) # Explicit staff selection resolves ambiguity.
    get "/api/v1/admin/pay_periods/#{pay_period.id}"
    expect(response.parsed_body.dig("pay_period", "client_file_link_error")).to be_nil
    expect(response.parsed_body.dig("pay_period", "outstanding_file_requests").map { |r| r["id"] }).to eq(period.file_requests.pluck(:id))
  end
end
