# frozen_string_literal: true

require "rails_helper"

# p2.49: a view-only client login can start a conversation with the firm,
# answer one and mark it read. Nothing else about conversations opens up, and
# client_viewer_access_spec.rb sweeps every other client write.
RSpec.describe "Client viewer messages", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, name: "Example Bakery") }
  let(:sibling) { create(:company, organization: organization, name: "Sibling Bakery") }
  let(:other_firm_company) { create(:company, organization: create(:organization), name: "Other Firm Client") }
  let(:viewer) { client_login("viewer") }
  let(:manager) { client_login("manager") }
  let!(:thread) { create(:client_portal_thread, company: company, created_by: manager, subject: "December hours") }

  before { allow(ClientPortalThreadChannel).to receive(:broadcast_thread) }

  def client_login(level)
    create(:user, company: company, organization: organization, role: :client, clerk_id: "user_messages_#{level}",
      name: "#{level.capitalize} Example", client_access_level: level).tap { |user| CompanyAssignment.create!(user: user, company: company) }
  end

  def headers(user, target: company, **claims)
    bearer(user.clerk_id, **claims).merge("X-Company-Id" => target.id.to_s)
  end

  def start_conversation(user = viewer, target: company, claims: {}, **params)
    post "/api/v1/client/portal_threads", as: :json, headers: headers(user, target: target, **claims),
      params: { subject: "A question", body: "When is payday?" }.merge(params)
  end

  def reply(user = viewer, to: thread, target: company, claims: {}, **params)
    post "/api/v1/client/portal_threads/#{to.id}/messages", as: :json, headers: headers(user, target: target, **claims),
      params: { body: "Thank you." }.merge(params)
  end

  def message_about(ref, user = viewer, target: company, claims: {}, **params)
    post "/api/v1/client/payroll_submission_periods/#{ref}/messages", as: :json, headers: headers(user, target: target, **claims),
      params: { body: "A question about this payday." }.merge(params)
  end

  def period_for(target)
    PayrollSubmissionPeriod.create!(company_id: target.id, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 14), source: "schedule")
  end

  # Runs the block (the access ending) just before the message's locks are
  # taken, after the request passed its first checks.
  def while_waiting_for_the_lock
    allow(ModuleSwitch).to receive(:with_open_locks).and_wrap_original do |original, *args, **options, &block|
      yield
      original.call(*args, **options, &block)
    end
  end

  def expect_view_only(error = ClientPortalAccess::VIEW_ONLY)
    expect(response).to have_http_status(:forbidden), response.body
    expect(response.parsed_body).to eq("error" => error, "code" => "client_view_only")
  end

  it "lets a viewer start a conversation, and the firm sees and hears who wrote it" do
    expect { start_conversation }.to change(PortalNotificationEvent.where(event_type: "client_message", actor: viewer), :count).by(1)
    expect(response).to have_http_status(:created), response.body
    created = ClientPortalThread.find(response.parsed_body.dig("data", "id"))
    expect(created).to have_attributes(company_id: company.id, created_by_id: viewer.id, subject: "A question", created_by_audience: "client")
    expect(created.messages.sole).to have_attributes(author_id: viewer.id, author_name_snapshot: "Viewer Example", body: "When is payday?", kind: "message")
    expect(AuditLog.where(action: "client_portal_messages#create", user_id: viewer.id).count).to eq(1)
  end

  it "lets a viewer answer a conversation, and a reply to a resolved one reopens it as anyone's does" do
    reply
    expect(response).to have_http_status(:created), response.body
    expect(thread.messages.sole).to have_attributes(author_id: viewer.id, body: "Thank you.")

    thread.update!(status: "resolved", resolved_at: Time.current, resolved_by: manager)
    reply(body: "One more question.")
    expect(response).to have_http_status(:created)
    expect(thread.reload.status).to eq("open")
  end

  describe "a message about a payday" do
    let(:pay_period) { create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 14), pay_date: Date.new(2026, 12, 18)) }
    let(:unsaved_ref) { "2026-12-01_2026-12-14" }

    before { travel_to(Time.zone.parse("2026-12-16 10:00")) }
    after { travel_back }

    it "from a viewer about an unsaved payday is an ordinary conversation named after the dates, and saves nothing else" do
      pay_period
      expect { message_about(unsaved_ref, idempotency_key: "first") }
        .not_to change { [ PayrollSubmissionPeriod.count, pay_period.reload.attributes ] }
      expect(response).to have_http_status(:created), response.body
      created = ClientPortalThread.find(response.parsed_body.fetch("thread_id"))
      expect(created).to have_attributes(company_id: company.id, created_by_id: viewer.id, subject: "Payroll Dec 1–14, 2026", status: "open")
      expect(created.messages.sole).to have_attributes(author_id: viewer.id, body: "A question about this payday.")
      expect(PortalNotificationEvent.where(event_type: "client_message", actor: viewer).count).to eq(1)
      expect(AuditLog.where(user_id: viewer.id).pluck(:action)).to include("client_portal_threads#create", "client_portal_messages#create")

      # The same request again answers with the same conversation; other words under its key are refused.
      expect { message_about(unsaved_ref, idempotency_key: "first") }.not_to change { [ ClientPortalThread.count, ClientPortalMessage.count ] }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("thread_id")).to eq(created.id)
      message_about(unsaved_ref, idempotency_key: "first", body: "Something else")
      expect(response).to have_http_status(:conflict)

      # A manager's message still saves the pay period and matches its pay run.
      expect { message_about(unsaved_ref, manager) }.to change(PayrollSubmissionPeriod, :count).by(1)
      expect(PayrollSubmissionPeriod.last).to have_attributes(pay_period_id: pay_period.id)
      expect(PayrollSubmissionPeriod.last.client_portal_thread.messages.sole.author_id).to eq(manager.id)
    end

    it "from a viewer about a saved payday joins its conversation, and leaves the payday alone when it has none" do
      period = period_for(company)
      expect { message_about(period.id) }.not_to(change { period.reload.attributes })
      expect(response).to have_http_status(:created), response.body
      expect(ClientPortalThread.find(response.parsed_body.fetch("thread_id")).subject).to eq("Payroll Dec 1–14, 2026")

      message_about(period.id, manager)
      shared = period.reload.client_portal_thread
      2.times { message_about(period.id, idempotency_key: "again") }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("thread_id")).to eq(shared.id)
      expect(shared.messages.order(:id).pluck(:author_id)).to eq([ manager.id, viewer.id ])
    end
  end

  it "keeps a viewer's messages in the company they are looking at, moving between two" do
    CompanyAssignment.create!(user: viewer, company: sibling)
    2.times do |turn|
      [ company, sibling ].each do |target|
        start_conversation(target: target, subject: "#{target.name} #{turn}")
        expect(response).to have_http_status(:created), response.body
        own = ClientPortalThread.find(response.parsed_body.dig("data", "id"))
        expect(own.company_id).to eq(target.id)
        reply(to: own, target: target)
        expect(response).to have_http_status(:created), response.body
        other = target == company ? sibling : company
        expect { reply(to: own, target: other) }.not_to change(ClientPortalMessage, :count)
        expect(response).to have_http_status(:not_found)
        get "/api/v1/client/portal_threads", headers: headers(viewer, target: target)
        expect(response.parsed_body.fetch("data").map { |row| row["subject"] }).to all(satisfy { |subject| !subject.start_with?(other.name) })
      end
    end
    expect(ClientPortalMessage.group(:company_id).count).to eq(company.id => 4, sibling.id => 4)
  end

  describe "when access ends while the message waits for the lock" do
    changes = {
      "the login is turned off" => ->(user) { User.where(id: user.id).update_all(active: false) },
      "the company is taken away" => ->(user) {
        CompanyAssignment.where(user_id: user.id).delete_all
        User.where(id: user.id).update_all(explicit_company_assignments: true)
      }
    }
    changes.each do |label, change|
      %i[viewer manager].each do |who|
        it "refuses the #{who}'s conversation, reply and payday message once #{label}" do
          user = public_send(who)
          period = period_for(company)
          [ -> { start_conversation(user) }, -> { reply(user) }, -> { message_about(period.id, user) } ].each do |send_message|
            # Each starts with full access and loses it on the way in.
            User.where(id: user.id).update_all(active: true, explicit_company_assignments: false)
            CompanyAssignment.find_or_create_by!(user_id: user.id, company_id: company.id)
            while_waiting_for_the_lock { change.call(user) }
            expect { send_message.call }.not_to change { [ ClientPortalThread.count, ClientPortalMessage.count, PortalNotificationEvent.count ] }
            expect(response).to have_http_status(:forbidden), response.body
            expect(response.parsed_body["error"]).to eq("This workspace is read-only or your access has changed.")
          end
        end
      end
    end

    it "refuses a manager who became view-only on the way in, whose file was already checked" do
      document = create(:client_document, company: company, uploaded_by: manager)
      while_waiting_for_the_lock { User.where(id: manager.id).update_all(client_access_level: "viewer") }
      expect { reply(manager, document_ids: [ document.id ]) }.not_to change(ClientPortalMessage, :count)
      expect(response).to have_http_status(:forbidden), response.body
    end
  end

  it "keeps closing, reopening and renaming from a viewer, even in a conversation they started" do
    start_conversation
    own = ClientPortalThread.find(response.parsed_body.dig("data", "id"))
    [ own, thread ].each do |target|
      [ { status: "resolved" }, { status: "open" }, { subject: "New name" } ].each do |change|
        patch "/api/v1/client/portal_threads/#{target.id}", headers: headers(viewer), params: change, as: :json
        expect_view_only
      end
    end
    expect(own.reload).to have_attributes(status: "open", subject: "A question")
  end

  it "refuses a viewer's files: attached, uploaded or answering a request" do
    document = create(:client_document, company: company, uploaded_by: manager)
    period = period_for(company)
    expect do
      start_conversation(document_ids: [ document.id ])
      expect_view_only(ClientPortalAccess::VIEW_ONLY_NO_FILES)
      start_conversation(document_id: document.id)
      expect_view_only(ClientPortalAccess::VIEW_ONLY_NO_FILES)
      reply(document_ids: [ document.id ])
      expect_view_only(ClientPortalAccess::VIEW_ONLY_NO_FILES)
      reply(document_id: document.id)
      expect_view_only(ClientPortalAccess::VIEW_ONLY_NO_FILES)
      message_about(period.id, document_ids: [ document.id ])
      expect_view_only(ClientPortalAccess::VIEW_ONLY_NO_FILES)
      post "/api/v1/client/documents", headers: headers(viewer), params: { for_message: "true" }, as: :json
      expect_view_only
      post "/api/v1/client/portal_file_requests/1/respond", headers: headers(viewer), params: {}, as: :json
      expect_view_only
    end.not_to change { [ ClientPortalThread.count, ClientPortalMessage.count, ClientDocument.count ] }

    # A manager still sends one.
    reply(manager, document_ids: [ document.id ])
    expect(response).to have_http_status(:created), response.body
  end

  it "ignores anything a viewer's new conversation tries to tag" do
    employee = create(:employee, company: company)
    pay_period = create(:pay_period, company: company)
    period = period_for(company)
    start_conversation(employee_id: employee.id, pay_period_id: pay_period.id, payroll_submission_period_id: period.id,
      company_id: sibling.id, created_by_id: manager.id, author_id: manager.id, status: "resolved", kind: "file_request")
    expect(response).to have_http_status(:created), response.body
    created = ClientPortalThread.find(response.parsed_body.dig("data", "id"))
    expect(created).to have_attributes(company_id: company.id, created_by_id: viewer.id, status: "open")
    expect(created.messages.sole).to have_attributes(author_id: viewer.id, kind: "message", portal_file_request_id: nil)
    expect(period.reload.client_portal_thread_id).to be_nil
  end

  it "keeps a viewer out of another company and another firm" do
    [ sibling, other_firm_company ].each do |foreign|
      foreign_thread = create(:client_portal_thread, company: foreign, created_by: create(:user, company: foreign, role: :client))
      foreign_period = period_for(foreign)
      expect do
        start_conversation(target: foreign)
        expect(response).to have_http_status(:forbidden)
        reply(to: foreign_thread, target: foreign)
        expect(response).to have_http_status(:forbidden)
        message_about(foreign_period.id, target: foreign)
        expect(response).to have_http_status(:forbidden)
        # Naming the other company's records from their own company finds nothing.
        reply(to: foreign_thread)
        expect(response).to have_http_status(:not_found)
        message_about(foreign_period.id)
        expect(response).to have_http_status(:not_found)
      end.not_to change { [ ClientPortalThread.count, ClientPortalMessage.count ] }
    end
  end

  it "stops when the viewer's access to the company ends" do
    CompanyAssignment.where(user: viewer).delete_all
    viewer.update!(explicit_company_assignments: true)
    start_conversation
    expect(response).to have_http_status(:forbidden)
    expect(ClientPortalMessage.count).to eq(0)
  end

  it "keeps staff signed in as a viewer read-only" do
    period = period_for(company)
    claims = { act: { sub: "user_support" } }
    expect do
      start_conversation(claims: claims)
      expect_view_only
      reply(claims: claims)
      expect_view_only
      message_about(period.id, claims: claims)
      expect_view_only
    end.not_to change { [ ClientPortalThread.count, ClientPortalMessage.count ] }
  end

  it "keeps employees and staff out of the client's messages" do
    worker = create(:user, company: company, organization: organization, role: :portal_employee, clerk_id: "user_messages_worker")
    accountant = create(:user, company: company, organization: organization, role: :accountant, clerk_id: "user_messages_staff")
    [ worker, accountant ].each do |user|
      expect { start_conversation(user) }.not_to change(ClientPortalThread, :count)
      expect(response).to have_http_status(:forbidden)
      expect { reply(user) }.not_to change(ClientPortalMessage, :count)
      expect(response).to have_http_status(:forbidden)
    end
  end

  it "still lets a manager start and answer" do
    start_conversation(manager)
    expect(response).to have_http_status(:created)
    reply(manager)
    expect(response).to have_http_status(:created)
  end
end
