# frozen_string_literal: true

require "rails_helper"

# Every example, setup included, runs at noon Guam on the tracker's today, so
# the employee app's profile (effective the day it is made), elections dated
# Date.current and relative travel all share that one date.
RSpec.describe OnboardingForms::Tracker, frozen_at: Time.find_zone("Pacific/Guam").local(2026, 12, 21, 12) do
  include EmployeeLinkHelpers
  include W9SpecHelpers
  include W4ReviewSpecHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, name: "Example Bakery") }
  let(:staff) { create(:user, company: company, role: :admin) }
  let(:today) { Date.new(2026, 12, 21) }

  def elect!(employee, source:, signed_on: nil, effective_on: Date.new(2026, 1, 1), **attributes)
    EmployeeW4Election.create!(
      EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES.except(:w4_effective_on).merge(
        company: company, employee: employee, effective_on: effective_on, w4_signed_on: signed_on, source: source,
        reason: "Synthetic tracker fixture", **attributes
      )
    )
  end

  def scan!(employee, election: nil, request: nil, at: Time.current)
    bytes = "%PDF-1.4 synthetic scan #{SecureRandom.hex(4)}"
    EmployeeSignedFormUpload.create!(
      company: company, employee: employee, uploaded_by: staff, form_kind: "w4", employee_w4_election: election,
      employee_change_request: request, received_on: at.to_date, form_year: 2026,
      linked_to_legacy_source: election ? election.source.in?(EmployeeSignedFormUpload::LEGACY_PAPER_W4_SOURCES) : false,
      legibility_confirmed_at: at, original_filename: "w4.pdf", content_type: "application/pdf", byte_size: bytes.bytesize,
      sha256: Digest::SHA256.hexdigest(bytes),
      storage_key: "signed_forms/company_#{company.id}/w4/2026/12/#{SecureRandom.uuid}.pdf", scan_status: "not_scanned",
      created_at: at
    )
  end

  def row(employee, form: "w4", staff: false)
    described_class.new(company, today: today, staff: staff).row_for(employee.id, form: form)
  end

  let(:employee) { create(:employee, company: company, email: "worker@example.test") }

  before { enable_employee_app!(company) }

  describe "W-4 statuses" do
    it "reads an imported QuickBooks election as On file elsewhere, not Missing (acceptance 1)" do
      elect!(employee, source: "quickbooks_history")
      expect(row(employee)).to have_attributes(status: "on_file_elsewhere",
        status_label: "On file elsewhere — find or upload the paper", never_received: false, wording: "optional_update")
    end

    it "reads default withholding and no election as Missing, and flags No W-4 ever received" do
      expect(row(employee)).to have_attributes(status: "missing", never_received: true, wording: "please_complete",
        default_selected: true)

      elect!(employee, source: "default_withholding")
      expect(row(employee)).to have_attributes(status: "missing", never_received: true)
    end

    it "reads a bulk-import election with no signed date or scan as On file elsewhere (acceptance 2)" do
      elect!(employee, source: "employee_creation")
      expect(row(employee).status).to eq("on_file_elsewhere")
    end

    it "reads a keyed staff entry with a signed date and no scan as Keyed in, scan missing (acceptance 2)" do
      elect!(employee, source: "staff", signed_on: Date.new(2026, 1, 1))
      expect(row(employee)).to have_attributes(status: "keyed_scan_missing", never_received: false)
    end

    it "moves On file elsewhere to Missing — no paper found and leaves the election alone (acceptance 3)" do
      election = elect!(employee, source: "legacy_profile")
      search = OnboardingForms::PaperSearch.record!(employee: employee, actor: staff, form_kind: "w4",
        reason: "Checked the office binder and the prior processor's box")

      result = row(employee)
      expect(result).to have_attributes(status: "missing_no_paper_found", wording: "please_complete", never_received: true)
      expect(result.search).to eq(search)
      expect(employee.reload.w4_election_on(today)).to eq(election)
      expect(EmployeeW4Election.where(employee: employee).count).to eq(1)
      expect(AuditLog.where(company: company, action: "onboarding_form#paper_not_found").count).to eq(1)
    end

    it "refuses a search mark for a form that isn't on file elsewhere" do
      expect do
        OnboardingForms::PaperSearch.record!(employee: employee, actor: staff, form_kind: "w4", reason: "Looked")
      end.to raise_error(OnboardingForms::PaperSearch::Refused)
    end

    it "keeps search marks append-only" do
      elect!(employee, source: "legacy_profile")
      search = OnboardingForms::PaperSearch.record!(employee: employee, actor: staff, form_kind: "w4", reason: "Looked")
      expect { search.update!(reason: "changed") }.to raise_error(ActiveRecord::ReadOnlyRecord)
      expect do
        EmployeeFormSearch.where(id: search.id).update_all(reason: "changed")
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
    end

    it "keeps taxpayer IDs out of a search reason" do
      elect!(employee, source: "legacy_profile")
      expect do
        OnboardingForms::PaperSearch.record!(employee: employee, actor: staff, form_kind: "w4", reason: "SSN 123-45-6789 not found")
      end.to raise_error(OnboardingForms::PaperSearch::Refused, /taxpayer ID/)
      [ "EIN 12-3456789 on the folder", "Passport number X1234567 in the file", "123 45 6789" ].each do |reason|
        expect(EmployeeFormSearch.new(company: company, employee: employee, recorded_by: staff, form_kind: "w4",
          outcome: "not_found", reason: reason, recorded_at: Time.current)).not_to be_valid
      end
      expect(EmployeeFormSearch.new(company: company, employee: employee, recorded_by: staff, form_kind: "w4",
        outcome: "not_found", reason: "Checked cabinet 3 and the 2019 binder", recorded_at: Time.current)).to be_valid
    end

    it "refuses to truncate the search records" do
      expect { ActiveRecord::Base.connection.execute("TRUNCATE employee_form_searches") }
        .to raise_error(ActiveRecord::StatementInvalid, /append-only/)
    end

    it "shows a tax agency lock-in as Set by tax agency and blocks sending" do
      election = elect!(employee, source: "quickbooks_history")
      allow_any_instance_of(Employee).to receive(:w4_election_on).and_return(election)
      allow(election).to receive(:source).and_return("agency_lock_in")
      expect(row(employee)).to have_attributes(status: "set_by_agency", send_block: "Set by a tax agency letter")
    end

    it "asks an exempt employee to renew by the deadline, in words that say the exemption ends" do
      elect!(employee, source: "paper", signed_on: Date.new(2026, 1, 5), received_on: Date.new(2026, 1, 5),
        effective_on: Date.new(2026, 1, 5), withholding_exempt: true, exempt_tax_year: 2026)
      result = row(employee)
      expect(result).to have_attributes(status: "exempt_renew", due_on: Date.new(2027, 2, 16), wording: "exempt_renewal",
        default_selected: true)

      request = OnboardingForms::W4Request.new(wording: "exempt_renewal", form_year: 2027, online_open: false,
        exempt_deadline: result.due_on)
      text = request.paragraphs("Example Bakery").join(" ")
      expect(request.subject).to eq("Renew your exempt Form W-4 by February 16, 2027")
      expect(text).to include("ends after February 16, 2027")
      expect(text).to include("as if you were single (or married filing separately) with no other adjustments")
      expect(text).not_to include("stays the same")
    end

    it "reads an exempt claim for a year with no recorded edition as expired once its deadline passed" do
      elect!(employee, source: "paper", signed_on: Date.new(2024, 1, 5), received_on: Date.new(2024, 1, 5),
        effective_on: Date.new(2024, 1, 5), withholding_exempt: true, exempt_tax_year: 2024)
      expect(W4FormEdition.for(2024)).to be_nil
      expect(row(employee)).to have_attributes(status: "missing_exempt_expired", wording: "please_complete", due_on: nil)
    end

    it "computes the exempt deadline the way each recorded edition states it" do
      W4FormEdition::EDITIONS.each_value do |edition|
        expect(W4FormEdition.computed_exempt_renewal_deadline(edition.year)).to eq(edition.exempt_renewal_deadline)
      end
      # Feb 15, 2026 is a Sunday and Feb 16 is Washington's Birthday.
      expect(W4FormEdition.exempt_renewal_deadline_for(2025)).to eq(Date.new(2026, 2, 17))
      expect(W4FormEdition.exempt_renewal_deadline_for(2023)).to eq(Date.new(2024, 2, 15))
    end

    it "reads an exempt claim past its deadline as Missing — exempt expired before the lapse job runs" do
      elect!(employee, source: "paper", signed_on: Date.new(2026, 1, 5), received_on: Date.new(2026, 1, 5),
        effective_on: Date.new(2026, 1, 5), withholding_exempt: true, exempt_tax_year: 2026)
      result = described_class.new(company, today: Date.new(2027, 2, 17)).row_for(employee.id)
      expect(result).to have_attributes(status: "missing_exempt_expired", wording: "please_complete", never_received: false)
    end

    it "reads an expired exempt claim as Missing — exempt expired, not never received" do
      elect!(employee, source: "system_exempt_lapse")
      expect(row(employee)).to have_attributes(status: "missing_exempt_expired", never_received: false)
    end
  end

  describe "ask everyone for a new form" do
    it "preselects workers with an election in effect and uses the redo wording" do
      elect!(employee, source: "quickbooks_history")
      expect(row(employee)).to have_attributes(default_selected: false, redo_needed: false, wording: "optional_update")

      OnboardingForms::Settings.update!(company: company, actor: staff, redo_all: true)
      expect(row(employee)).to have_attributes(default_selected: true, redo_needed: true, wording: "redo_requested")
      expect(AuditLog.where(company: company, action: "onboarding_form#redo_all_on").count).to eq(1)
    end

    it "keeps the please-complete wording for someone with no W-4" do
      OnboardingForms::Settings.update!(company: company, actor: staff, redo_all: true)
      expect(row(employee)).to have_attributes(wording: "please_complete", redo_needed: true)
    end
  end

  describe "the no-email pile and send blocks" do
    it "puts a worker with no email and no app login in the pile and excludes them from sending" do
      employee.update_columns(email: nil)
      expect(row(employee)).to have_attributes(no_email_pile: true, send_block: "Add email first", default_selected: false)
    end

    it "says why nobody can be sent an invite while the employee app is off" do
      CompanyFeatures.reset_cache! if CompanyFeatures.respond_to?(:reset_cache!)
      allow_any_instance_of(EmployeeAccountLink).to receive(:portal_enabled?).and_return(false)
      expect(row(employee).send_block).to eq("The employee app isn't turned on for this company")
    end

    it "blocks an address shared with another worker" do
      create(:employee, company: company, email: "WORKER@example.test ")
      expect(row(employee).send_block).to eq("Address shared with another worker")
    end

    it "blocks an address that belongs to a manager's login, saying whose only to staff" do
      manager = create(:user, company: company, role: :client, email: "boss@example.test")
      CompanyAssignment.create!(user: manager, company: company)
      employee.update_columns(email: "boss@example.test")
      expect(row(employee).send_block).to eq(EmployeeContactValidator::CLIENT_GENERIC_LOGIN_EMAIL_ERROR)
      expect(row(employee).send_block).not_to match(/staff|manager/i)
      expect(row(employee, staff: true).send_block).to eq("Address belongs to a staff member or manager")
    end

    it "checks a client's view only against logins tied to this company" do
      sibling = create(:company, name: "Sibling Synthetic Co", organization: company.organization)
      create(:user, company: sibling, organization: company.organization, role: :client, email: "sibling@example.test")
      employee.update_columns(email: "sibling@example.test")
      expect(row(employee).send_block).to be_nil
      expect(row(employee, staff: true).send_block).to eq("Address belongs to a staff member or manager")

      expired = create(:user, company: sibling, organization: company.organization, role: :client, email: "lapsed@example.test")
      CompanyAssignment.create!(user: expired, company: company, expires_at: 1.day.ago)
      employee.update_columns(email: "lapsed@example.test")
      expect(row(employee).send_block).to be_nil
    end

    it "never reveals a super admin's or another organization's login to a client" do
      other = create(:company, name: "Other Synthetic Org Co")
      create(:user, company: other, organization: other.organization, role: :client, email: "elsewhere@example.test")
      employee.update_columns(email: "elsewhere@example.test")
      expect(row(employee).send_block).to be_nil
      expect(row(employee, staff: true).send_block).to be_nil

      create(:user, company: other, organization: other.organization, role: :super_admin, email: "platform@example.test")
      employee.update_columns(email: "platform@example.test")
      expect(row(employee).send_block).to be_nil
      expect(row(employee, staff: true).send_block).to eq("Address belongs to a staff member or manager")
    end
  end

  describe "reading a whole company" do
    def queries_on(table)
      statements = []
      callback = lambda do |*, payload|
        next if payload[:name] == "SCHEMA" || !payload[:sql].include?(%("#{table}"))

        binds = payload[:type_casted_binds]
        statements << [ payload[:sql], *(binds.respond_to?(:call) ? binds.call : binds) ].join(" | ")
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        described_class.new(company, today: today).rows.each { |item| item.send_block && item.search }
      end
      statements
    end

    def worker_with_search!(index)
      worker = create(:employee, company: company, email: "reader.#{index}@example.test")
      elect!(worker, source: "legacy_profile")
      OnboardingForms::PaperSearch.record!(employee: worker, actor: staff, form_kind: "w4", reason: "Looked in the cabinet")
    end

    it "checks bounces and loads who searched in one query each, however many rows" do
      worker_with_search!(0)
      bounce_checks = -> { queries_on("employee_w9_invites").count { |sql| sql.include?("delivery_status") } }
      small = [ bounce_checks.call, queries_on("users").size ]
      4.times { |index| worker_with_search!(index + 1) }
      expect([ bounce_checks.call, queries_on("users").size ]).to eq(small)
      expect(small.first).to eq(1)
    end

    it "never loads a quarantined (wrong-person) W-9 review" do
      create(:employee, :contractor, company: company)
      review_sql = queries_on("employee_w9_review_requests")
      expect(review_sql.size).to eq(1)
      expect(review_sql.first).to include('"status" IN', "pending", "applied_for_pending_tin")
      expect(review_sql.first).not_to include("NOT", "quarantined")
    end
  end

  describe "status accuracy" do
    it "counts a staff-keyed form scanned after Ask everyone was turned on as the new form" do
      election = elect!(employee, source: "staff", signed_on: Date.new(2026, 1, 1))
      OnboardingForms::Settings.update!(company: company, actor: staff, redo_all: true)
      expect(row(employee)).to have_attributes(redo_needed: true, wording: "redo_requested")

      scan!(employee, election: election, at: 1.minute.from_now)
      expect(row(employee)).to have_attributes(status: "paper_on_file", redo_needed: false, wording: "optional_update",
        default_selected: false)
    end

    it "uses the redo wording only for people who still need a new form" do
      OnboardingForms::Settings.update!(company: company, actor: staff, redo_all: true)
      travel_to(1.minute.from_now) do
        elect!(employee, source: "paper", signed_on: Date.new(2026, 12, 20), received_on: Date.new(2026, 12, 20),
          effective_on: Date.new(2026, 12, 20))
      end
      expect(row(employee)).to have_attributes(status: "paper_on_file", redo_needed: false, wording: "optional_update")
    end

    it "closes the request line and the open request once the worker signs in the app after the request" do
      send = OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w4", channel: "invite",
        wording: "please_complete", status: "sent", sent_at: 2.days.ago, sent_by: staff)
      expect(row(employee).request_line).to start_with("Sent")
      expect(row(employee).open_request).to be_present
      # An app-signed election needs a full signing ceremony; the row only asks whether one exists since the send.
      allow_any_instance_of(described_class).to receive(:signed_in_app_since?).with(employee, send.sent_at).and_return(true)
      expect(row(employee).request_line).to be_nil
      # Answered, so a bulk send doesn't skip them as already asked and the row is selectable again.
      expect(row(employee).open_request).to be_nil
      expect(send.reload.status).to eq("sent")
    end

    it "keeps a worker whose signed W-4 awaits review out of selection and bulk sends" do
      OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w4", channel: "invite",
        wording: "please_complete", status: "sent", sent_at: 2.days.ago, sent_by: staff)
      expect(row(employee)).to have_attributes(status: "missing", default_selected: false, never_received: true)
      expect(row(employee).open_request).to be_present
      # The open request's next step is the Send again button, not a first invite.
      expect(row(employee).next_action).to eq(described_class::W4_OPEN_ACTION)

      # Signed in the app, waiting for staff review: still answered, never re-emailed.
      allow_any_instance_of(described_class).to receive(:pending_w4_reviews).and_return({ employee.id => 4321 })
      expect(row(employee)).to have_attributes(send_block: "Signed, ready to review", default_selected: false,
        request_line: "Signed, ready to review", review_id: 4321, next_action: "Review the signed W-4")
      # They signed one: not "No W-4 ever received", though it isn't done until staff approve it.
      expect(row(employee).never_received).to be(false)
      # Waiting on staff review, not on the worker.
      expect(row(employee).awaiting_worker).to be(false)
      travel_to(8.days.from_now) do
        expect(row(employee)).to have_attributes(open_request: nil, default_selected: false)
        plan = OnboardingForms::Batch.preview(company: company, actor: staff, employee_ids: [ employee.id ])
        expect(plan[:recipients]).to be_empty
        expect(plan[:excluded].map(&:reason)).to eq([ "Signed, ready to review" ])
      end
    end

    it "closes the request when staff key in a paper W-4 without a scan" do
      OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w4", channel: "invite",
        wording: "please_complete", status: "sent", sent_at: 2.days.ago, sent_by: staff)
      expect(row(employee).open_request).to be_present

      elect!(employee, source: "paper", signed_on: Date.new(2026, 12, 20), received_on: Date.new(2026, 12, 20),
        effective_on: Date.new(2026, 12, 20))
      expect(row(employee)).to have_attributes(request_line: "Paper received", open_request: nil, awaiting_worker: false,
        status: "paper_on_file")
    end

    it "counts a request as waiting on the worker only while it is unanswered and the row isn't done" do
      send = OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w4", channel: "invite",
        wording: "please_complete", status: "sent", sent_at: 2.days.ago, sent_by: staff)
      expect(row(employee)).to have_attributes(awaiting_worker: true, review_id: nil)

      # Cancelled, revoked or refused sends leave a request line but nothing waits on the worker.
      sent_at = send.sent_at
      send.update_columns(status: "cancelled", sent_at: nil)
      expect(row(employee).request_line).to eq("Request cancelled")
      expect(row(employee).awaiting_worker).to be(false)

      # An earlier app-signed W-4 doesn't close a newer unanswered request.
      send.update_columns(status: "sent", sent_at: sent_at)
      allow_any_instance_of(described_class).to receive(:w4_status).and_return([ "signed_in_app", nil ])
      expect(row(employee)).to have_attributes(status: "signed_in_app", awaiting_worker: true)
    end

    it "says a returned W-4 plainly and lets a bulk send ask again" do
      OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w4", channel: "invite",
        wording: "please_complete", status: "sent", sent_at: 2.days.ago, sent_by: staff)
      expect(row(employee).open_request).to be_present

      create(:employee_change_request, company: company, employee: employee, requested_by: staff)
        .update_columns(request_kind: "w4", status: EmployeeChangeRequest.statuses.fetch("rejected"), reviewed_at: 1.day.ago,
          reviewed_by_id: staff.id)
      expect(row(employee)).to have_attributes(request_line: "W-4 returned, send again", open_request: nil,
        send_block: nil, default_selected: true)
      plan = OnboardingForms::Batch.preview(company: company, actor: staff, employee_ids: [ employee.id ])
      expect(plan[:recipients].map(&:employee_id)).to eq([ employee.id ])
    end

    describe "#open_w4_request (the employee app's prompt)" do
      def open_request(employee)
        described_class.new(company, today: today, employee_ids: [ employee.id ]).open_w4_request(employee.reload)
      end

      it "names the open request the worker was emailed, reading only that worker" do
        coworker = create(:employee, company: company, email: "coworker@example.test")
        OnboardingFormSend.create!(company_id: company.id, employee: coworker, form_kind: "w4", channel: "invite",
          wording: "please_complete", status: "sent", sent_at: 1.day.ago, sent_by: staff)
        expect(open_request(employee)).to be_nil

        OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w4", channel: "invite",
          wording: "redo_requested", status: "sent", sent_at: 2.days.ago, sent_by: staff)
        expect(open_request(employee)).to have_attributes(wording: "redo_requested", submitted: false,
          requested_on: 2.days.ago.in_time_zone("Pacific/Guam").to_date)

        # Only this worker's rows are read.
        send_queries = []
        callback = ->(*, payload) { send_queries << payload[:sql] if payload[:sql].to_s.include?("onboarding_form_sends") }
        ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { open_request(employee) }
        expect(send_queries).not_to be_empty
        expect(send_queries).to all(match(/"onboarding_form_sends"\."employee_id" (=|IN)/))
      end

      it "says submitted while the signed W-4 waits for review, and closes once paper arrives" do
        OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w4", channel: "invite",
          wording: "please_complete", status: "sent", sent_at: 2.days.ago, sent_by: staff)
        # Their signed W-4, waiting for staff review.
        create(:employee_change_request, company: company, employee: employee, requested_by: staff)
          .update_columns(request_kind: "w4", status: EmployeeChangeRequest.statuses.fetch("pending"))
        expect(open_request(employee)).to have_attributes(submitted: true)

        elect!(employee, source: "paper", signed_on: Date.new(2026, 12, 20), received_on: Date.new(2026, 12, 20),
          effective_on: Date.new(2026, 12, 20))
        expect(open_request(employee)).to be_nil
      end

      # Agreed with the staff tracker (#1503): an unanswered optional_update or
      # redo_requested request is open even when an earlier W-4 is on file,
      # because only a W-4 received after the request answers it.
      %w[optional_update redo_requested].each do |wording|
        it "keeps an unanswered #{wording} request open when an earlier W-4 is on file" do
          travel_to(5.days.ago) do
            elect!(employee, source: "paper", signed_on: Date.new(2026, 12, 1), received_on: Date.new(2026, 12, 1),
              effective_on: Date.new(2026, 12, 1))
          end
          OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w4", channel: "invite",
            wording: wording, status: "sent", sent_at: 2.days.ago, sent_by: staff)

          expect(open_request(employee)).to have_attributes(wording: wording, submitted: false)
        end
      end

      it "shows nothing for a send not yet emailed or past the sign-up link's life" do
        send = OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w4", channel: "invite",
          wording: "please_complete", status: "queued", sent_by: staff)
        expect(open_request(employee)).to be_nil

        send.update!(status: "sent", sent_at: 15.days.ago)
        expect(open_request(employee)).to be_nil
      end

      # Home and the tracker share one rule (w4_request_open?): for the same
      # worker, Home shows the request exactly when the tracker counts it open.
      [ 2, 10, 15 ].each do |days|
        it "agrees with the tracker's Open request for a request sent #{days} days ago" do
          OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w4", channel: "invite",
            wording: "please_complete", status: "sent", sent_at: days.days.ago, sent_by: staff)
          tracker_open = row(employee).awaiting_worker
          expect(tracker_open).to be(days < 14)
          expect(open_request(employee).present?).to eq(tracker_open)
        end
      end

      it "agrees with the tracker once a paper W-4 answers a 10-day-old request" do
        OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w4", channel: "invite",
          wording: "optional_update", status: "sent", sent_at: 10.days.ago, sent_by: staff)
        expect(open_request(employee)).to have_attributes(wording: "optional_update", submitted: false)
        expect(row(employee).awaiting_worker).to be(true)

        elect!(employee, source: "paper", signed_on: Date.current, received_on: Date.current, effective_on: Date.current)
        expect(open_request(employee)).to be_nil
        expect(row(employee).awaiting_worker).to be(false)
      end
    end

    it "refuses to say a paper can’t be found where it wouldn't change the status" do
      elect!(employee, source: "staff", signed_on: Date.new(2026, 1, 1))
      expect(row(employee).status).to eq("keyed_scan_missing")
      expect do
        OnboardingForms::PaperSearch.record!(employee: employee, actor: staff, form_kind: "w4", reason: "Looked in the binder")
      end.to raise_error(OnboardingForms::PaperSearch::Refused)

      contractor = create(:employee, :contractor, company: company, email: "ticked@example.test", w9_on_file: true)
      expect(row(contractor, form: "w9").status).to eq("marked_on_file")
      expect do
        OnboardingForms::PaperSearch.record!(employee: contractor, actor: staff, form_kind: "w9", reason: "Looked in the binder")
      end.to raise_error(OnboardingForms::PaperSearch::Refused)
    end

    it "reads a business contractor's W-9 as out of date when the payee name or TIN type changed" do
      contractor = create(:employee, :contractor, company: company, email: "biz@example.test")
      allow(contractor).to receive_messages(business_contractor?: true, business_name: "Harbor Synthetic LLC",
        form_1099_tin: { type: "EIN", digits: "123456789" })
      tracker = described_class.new(company, today: today)
      submission = ->(tin_type:, line1:, line2: nil) do
        Struct.new(:tin_last4, :tin_type, :payload).new("6789", tin_type, { "line1_name" => line1, "line2_business_name" => line2 })
      end

      expect(tracker.send(:w9_out_of_date?, contractor, submission.call(tin_type: "ein", line1: "Harbor Synthetic LLC"))).to be(false)
      expect(tracker.send(:w9_out_of_date?, contractor,
        submission.call(tin_type: "ein", line1: "Owner Synthetic", line2: "Harbor Synthetic LLC"))).to be(false)
      expect(tracker.send(:w9_out_of_date?, contractor, submission.call(tin_type: "ein", line1: "Old Synthetic Co"))).to be(true)
      expect(tracker.send(:w9_out_of_date?, contractor, submission.call(tin_type: "ssn", line1: "Harbor Synthetic LLC"))).to be(true)
    end
  end

  # Built on real invites, reviews, sends and change requests rather than
  # stubs: "Open request" means a request still waiting on the worker.
  describe "waiting on the worker" do
    let(:contractor) do
      create(:employee, :contractor, company: company, email: "open.w9@example.test", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN)
    end

    def invite!(delivery_status: "sent", status: "pending", expires_at: 7.days.from_now)
      EmployeeW9Invite.create!(company: company, employee: contractor, invited_by: staff, recipient_email: contractor.email,
        email_binding_confirmed_at: Time.current, email_binding_confirmed_by: staff, token_digest: SecureRandom.hex(32),
        status: "pending", expires_at: 7.days.from_now)
        .tap do |invite|
          invite.update_columns(delivery_status: delivery_status, status: status, expires_at: expires_at,
            revoke_reason: ("cancelled" if status == "revoked"))
        end
    end

    def paper_w9_review!(scan: "first")
      stub_w9_fingerprint_key!
      enable_w9_digital!(company, staff)
      enable_signed_form_uploads!(company, staff)
      file = synthetic_pdf_upload(content: "%PDF-1.4\n% synthetic #{scan} scan\ntrailer\n<<>>\n%%EOF\n")
      W9PaperUploadService.new(company: company, employee: contractor, actor: staff, file: file,
        received_on: Date.current, legibility_confirmed: true).call!.review_request
    end

    def w4_send!(status: "sent", sent_at: 2.days.ago, wording: "please_complete")
      OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w4", channel: "invite",
        wording: wording, status: status, sent_at: sent_at, sent_by: staff)
    end

    %w[sent captured delivered delayed].each do |delivery|
      it "waits on the contractor while an open W-9 link was #{delivery}" do
        invite!(delivery_status: delivery)
        expect(row(contractor, form: "w9")).to have_attributes(awaiting_worker: true, review_id: nil,
          request_line: start_with("W-9 link sent"))
        # With W-9 invites available, the next step is sending a new link, not a first invite.
        enable_w9_digital!(company, staff)
        create_approved_w9_ceremony!
        expect(row(contractor, form: "w9")).to have_attributes(send_block: nil, next_action: described_class::W9_OPEN_ACTION)
      end
    end

    {
      "unknown" => "W-9 link created, email not confirmed", "skipped" => "W-9 link not emailed",
      "failed" => "W-9 link email failed", "bounced" => "Bounced", "complained" => "Bounced"
    }.each do |delivery, line|
      it "doesn't wait on the contractor when the W-9 email was #{delivery}" do
        invite!(delivery_status: delivery)
        expect(row(contractor, form: "w9")).to have_attributes(awaiting_worker: false, request_line: line)
        expect(row(contractor, form: "w9").next_action).not_to eq(described_class::W9_OPEN_ACTION)
      end
    end

    %w[completed revoked expired].each do |status|
      it "doesn't wait on the contractor once the W-9 link is #{status}" do
        invite!(status: status)
        expect(row(contractor, form: "w9")).to have_attributes(awaiting_worker: false, request_line: nil)
      end
    end

    it "doesn't wait on the contractor once a pending link's expiry passes" do
      invite!(expires_at: 1.minute.ago)
      expect(row(contractor, form: "w9").awaiting_worker).to be(false)
    end

    it "points a signed W-9 at its review, and stops once it's applied, rejected or quarantined" do
      invite!
      review = paper_w9_review!
      expect(row(contractor, form: "w9")).to have_attributes(status: "ready_to_review", review_id: review.id,
        awaiting_worker: false, request_line: "Signed, ready to review")

      review.update_columns(status: "applied")
      expect(row(contractor, form: "w9")).to have_attributes(status: "paper_w9_on_file", review_id: nil, awaiting_worker: false)

      review.update_columns(status: "rejected")
      expect(row(contractor, form: "w9")).to have_attributes(review_id: nil, status: "missing_tin_on_file")

      review.update_columns(status: "quarantined", quarantined_at: Time.current, quarantined_by_id: staff.id,
        review_reason_code: "misdirected_recipient")
      expect(row(contractor, form: "w9")).to have_attributes(review_id: nil, status: "missing_tin_on_file")
    end

    it "waits on the employee for a sent or queued W-4 request" do
      w4_send!
      expect(row(employee)).to have_attributes(awaiting_worker: true, review_id: nil)

      OnboardingFormSend.delete_all
      w4_send!(status: "queued", sent_at: nil)
      expect(row(employee).awaiting_worker).to be(true)
    end

    %w[failed skipped cancelled].each do |status|
      it "doesn't wait on the employee for a #{status} W-4 send" do
        w4_send!(status: status, sent_at: (2.days.ago if status == "failed"))
        expect(row(employee).awaiting_worker).to be(false)
      end
    end

    # The worker's sign-up link lives EmployeeAccountLink::INVITE_LIFETIME
    # (14 days); the 7-day OPEN_REQUEST_FOR window is only the bulk skip.
    it "waits on the employee while the W-4 invite's link is alive, past the bulk-skip week" do
      w4_send!(sent_at: 10.days.ago)
      expect(row(employee)).to have_attributes(awaiting_worker: true, open_request: nil)
    end

    it "doesn't wait on the employee once the W-4 invite's link has expired" do
      w4_send!(sent_at: 15.days.ago)
      expect(row(employee).awaiting_worker).to be(false)
    end

    it "closes a 10-day-old W-4 request once the employee signs in the app" do
      w4_send!(sent_at: 10.days.ago)
      elect!(employee, source: "employee_esigned", signed_on: Date.current, effective_on: Date.current,
        received_on: Date.current, receipt_method: "employee_esign",
        employee_w4_signature: e_signed_w4_evidence!(employee, signed_on: Date.current))
      expect(row(employee).awaiting_worker).to be(false)
    end

    it "closes a 10-day-old W-4 request once a paper W-4 is received" do
      w4_send!(sent_at: 10.days.ago)
      elect!(employee, source: "paper", signed_on: Date.current, received_on: Date.current, effective_on: Date.current)
      expect(row(employee)).to have_attributes(awaiting_worker: false, request_line: "Paper received")
    end

    it "lets a bulk send skip only invites from the last 7 days" do
      w4_send!(sent_at: 6.days.ago)
      expect(row(employee).open_request).to be_present
      plan = OnboardingForms::Batch.preview(company: company, actor: staff, employee_ids: [ employee.id ])
      expect(plan[:recipients]).to be_empty

      OnboardingFormSend.delete_all
      w4_send!(sent_at: 10.days.ago)
      expect(row(employee)).to have_attributes(open_request: nil, awaiting_worker: true)
      plan = OnboardingForms::Batch.preview(company: company, actor: staff, employee_ids: [ employee.id ])
      expect(plan[:recipients].map(&:employee_id)).to eq([ employee.id ])
    end

    it "points a signed W-4 at its pending review, and closes on a returned one" do
      w4_send!
      request = create(:employee_change_request, company: company, employee: employee, requested_by: staff)
      request.update_columns(request_kind: "w4")
      expect(row(employee)).to have_attributes(review_id: request.id, awaiting_worker: false, request_line: "Signed, ready to review",
        next_action: "Review the signed W-4")

      request.update_columns(status: EmployeeChangeRequest.statuses.fetch("rejected"), reviewed_at: Time.current,
        reviewed_by_id: staff.id)
      expect(row(employee)).to have_attributes(review_id: nil, awaiting_worker: false, request_line: "W-4 returned, send again")
      # A returned W-4 was never accepted: the row counts as never received again.
      expect(row(employee).never_received).to be(true)
    end

    # The same decision for the W-9 (Dec 21, AIRE redoes every W-9): a fresh,
    # delivered link to a contractor with a W-9 on file is open, not done.
    def applied_paper_w9!
      paper_w9_review!.tap { |review| review.update_columns(status: "applied") }
    end

    it "counts a fresh W-9 link as open though a W-9 is on file" do
      travel_to(2.days.ago) { applied_paper_w9! }
      expect(row(contractor, form: "w9")).to have_attributes(status: "paper_w9_on_file", awaiting_worker: false)

      invite = invite!(delivery_status: "delivered")
      expect(row(contractor, form: "w9")).to have_attributes(status: "paper_w9_on_file", awaiting_worker: true,
        request_line: start_with("W-9 link sent"), review_id: nil)

      # Its email failed: staff's to fix, not open.
      invite.update_columns(delivery_status: "failed")
      expect(row(contractor, form: "w9").awaiting_worker).to be(false)
    end

    it "closes a fresh W-9 link once a new W-9 answers it" do
      travel_to(2.days.ago) { applied_paper_w9! }
      invite = travel_to(1.day.ago) { invite!(delivery_status: "delivered") }
      expect(row(contractor, form: "w9").awaiting_worker).to be(true)

      # A new paper W-9 revokes the link and waits for review.
      review = paper_w9_review!(scan: "second")
      expect(invite.reload).to have_attributes(status: "revoked", revoke_reason: "paper_received")
      expect(row(contractor, form: "w9")).to have_attributes(status: "ready_to_review", review_id: review.id, awaiting_worker: false)

      # Applied: on file and done.
      review.update_columns(status: "applied")
      expect(row(contractor, form: "w9")).to have_attributes(status: "paper_w9_on_file", review_id: nil, awaiting_worker: false)

      # Even if the older link were still pending, a W-9 applied after it went out answers it,
      # and so does one applied as Applied For (TIN pending), as redo_needed reads it.
      invite.update_columns(status: "pending", revoke_reason: nil)
      expect(row(contractor, form: "w9")).to have_attributes(request_line: start_with("W-9 link sent"), awaiting_worker: false)

      review.update_columns(status: "applied_for_pending_tin", tin_follow_up_due_on: Date.current + 30)
      expect(row(contractor, form: "w9")).to have_attributes(status: "applied_for", awaiting_worker: false)

      # A link sent after that Applied For W-9 is open again.
      travel_to(1.minute.from_now) { invite.update_columns(created_at: Time.current) }
      expect(row(contractor, form: "w9")).to have_attributes(status: "applied_for", awaiting_worker: true)
    end

    def earlier_paper_w4!
      travel_to(2.days.ago) do
        elect!(employee, source: "paper", signed_on: Date.new(2026, 1, 2), received_on: Date.new(2026, 1, 2),
          effective_on: Date.new(2026, 1, 2))
      end
    end

    # Decision (Dec 21, with #1502's employee Home prompt): an active,
    # unanswered optional or redo request is open even when an earlier W-4 is
    # on file. The tracker then doesn't count the row as done.
    it "counts an unanswered redo request as open though an earlier paper W-4 is on file" do
      earlier_paper_w4!
      OnboardingForms::Settings.update!(company: company, actor: staff, redo_all: true)
      w4_send!(sent_at: 1.hour.ago, wording: "redo_requested")
      expect(row(employee)).to have_attributes(status: "paper_on_file", redo_needed: true, awaiting_worker: true,
        request_line: start_with("Sent"))
    end

    it "counts an unanswered optional update as open though an earlier paper W-4 is on file, until it's answered" do
      earlier_paper_w4!
      w4_send!(sent_at: 1.hour.ago, wording: "optional_update")
      expect(row(employee)).to have_attributes(status: "paper_on_file", redo_needed: false, awaiting_worker: true)

      # A new paper W-4 answers it.
      elect!(employee, source: "paper", signed_on: Date.current, received_on: Date.current, effective_on: Date.current)
      expect(row(employee)).to have_attributes(status: "paper_on_file", awaiting_worker: false, request_line: "Paper received")
    end
  end

  # The row's "whose turn" state (Row#w4_turn): every send state, app and
  # link, with a signed W-4 waiting for review and an agency letter winning.
  # awaiting_worker keeps its own rule (the Open request count reads it).
  describe "whose turn a W-4 request leaves it (w4_turn)" do
    before { allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:sent) }

    def send!(status: "sent", channel: "invite", sent_at: 2.days.ago, invite: nil, link: nil)
      OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w4", channel: channel,
        wording: "please_complete", status: status, sent_at: (sent_at if status == "sent"), sent_by: staff,
        employee_w4_invite: invite, employee_account_link: link)
    end

    def w4_link!(delivery)
      TenantScope.with_company(company.id) do
        EmployeeW4Invite.create!(company: company, employee: employee, invited_by: staff, recipient_email: employee.email,
          token_digest: EmployeeW4Invite.digest_token(SecureRandom.urlsafe_base64(32)), status: "pending",
          expires_at: 14.days.from_now).tap { |invite| invite.update_columns(delivery_status: delivery) }
      end
    end

    it "says a queued request is still sending, not the worker's turn yet" do
      send!(status: "queued", channel: nil)
      expect(row(employee)).to have_attributes(w4_turn: "sending", awaiting_worker: true)
    end

    it "gives a failed or skipped send back to the sender" do
      send!(status: "failed")
      expect(row(employee)).to have_attributes(w4_turn: "not_delivered", awaiting_worker: false)

      OnboardingFormSend.delete_all
      send!(status: "skipped")
      expect(row(employee)).to have_attributes(w4_turn: "not_emailed", awaiting_worker: false)
    end

    it "can't tell whether a send that stopped partway reached them" do
      send!(status: "failed").update_columns(reason_code: "unconfirmed")
      expect(row(employee)).to have_attributes(w4_turn: "not_confirmed", awaiting_worker: false)
    end

    it "clears a failed send's turn once a W-4 arrives after it" do
      send!(status: "failed")
      elect!(employee, source: "paper", signed_on: Date.current, received_on: Date.current, effective_on: Date.current)
      expect(row(employee)).to have_attributes(status: "paper_on_file", w4_turn: nil)
    end

    {
      "sent" => "link", "captured" => "link", "delivered" => "link", "delayed" => "link",
      "bounced" => "not_delivered", "complained" => "not_delivered", "failed" => "not_delivered",
      "skipped" => "not_emailed", "unknown" => "not_confirmed"
    }.each do |delivery, turn|
      it "reads a W-4 link whose email was #{delivery} as #{turn}, and keeps the Open request count as it was" do
        send!(channel: "w4_link", invite: w4_link!(delivery))
        # awaiting_worker is unchanged by design: it still counts as an open request.
        expect(row(employee)).to have_attributes(w4_turn: turn, awaiting_worker: true)
      end
    end

    it "says the request waits in the employee app, and whether they have signed up" do
      link = invite!(employee, actor: staff).link
      send!(link: link)
      expect(row(employee)).to have_attributes(w4_turn: "app_not_signed_up", awaiting_worker: true)

      link.update_columns(status: "active", activated_at: 1.day.ago,
        user_id: create(:user, role: :portal_employee, company: company).id)
      OnboardingFormSend.delete_all
      send!(channel: "app_request", link: link)
      expect(row(employee)).to have_attributes(w4_turn: "app", awaiting_worker: true)
    end

    it "isn't the worker's turn while their sign-up is locked, revoked or expired" do
      link = invite!(employee, actor: staff).link
      send!(link: link)
      open_invite = { status: link.status, invite_expires_at: link.invite_expires_at, activation_locked_until: nil, revoked_at: link.revoked_at }
      [ { activation_locked_until: 1.hour.from_now }, { invite_expires_at: 1.minute.ago }, { status: "revoked", revoked_at: Time.current } ].each do |change|
        link.update_columns(open_invite.merge(change))
        expect(row(employee)).to have_attributes(w4_turn: nil, awaiting_worker: true), "for #{change.keys.first}"
      end
    end

    it "has no turn once the request is past its life, cancelled, or answered" do
      send!(sent_at: 15.days.ago)
      expect(row(employee).w4_turn).to be_nil

      OnboardingFormSend.delete_all
      send!(status: "cancelled")
      expect(row(employee).w4_turn).to be_nil
    end

    it "lets a signed W-4 waiting for review, or an agency letter, win over any request state" do
      send!(channel: "w4_link", invite: w4_link!("bounced"))
      allow_any_instance_of(described_class).to receive(:pending_w4_reviews).and_return({ employee.id => 4321 })
      expect(row(employee)).to have_attributes(review_id: 4321, w4_turn: nil)

      allow_any_instance_of(described_class).to receive(:pending_w4_reviews).and_return({})
      allow_any_instance_of(described_class).to receive(:w4_status).and_return([ "set_by_agency", nil ])
      expect(row(employee)).to have_attributes(status: "set_by_agency", w4_turn: nil)
    end
  end

  describe "W-9 statuses" do
    it "reads a W-9 as out of date when the TIN changed but kept its last four" do
      allow(Rails.application.credentials).to receive(:[]).and_call_original
      allow(Rails.application.credentials).to receive(:[]).with(:W9_TIN_FINGERPRINT_KEY_V1).and_return("synthetic-test-key")
      contractor = create(:employee, :contractor, company: company, email: "tin.change@example.test")
      allow(contractor).to receive(:form_1099_tin).and_return({ type: "SSN", digits: "123456789" })
      submission = Struct.new(:tin_last4, :tin_type, :payload, :tin_fingerprint, :tin_fingerprint_key_version)
      tracker = described_class.new(company, today: today)
      same = submission.new("6789", "ssn", {}, W9TinFingerprint.compute("123456789"), 1)
      changed = submission.new("6789", "ssn", {}, W9TinFingerprint.compute("987656789"), 1)
      legacy = submission.new("6789", "ssn", {}, nil, nil)

      expect(tracker.send(:w9_out_of_date?, contractor, same)).to be(false)
      expect(tracker.send(:w9_out_of_date?, contractor, changed)).to be(true)
      expect(tracker.send(:w9_out_of_date?, contractor, legacy)).to be(false)
      allow(Rails.application.credentials).to receive(:[]).with(:W9_TIN_FINGERPRINT_KEY_V1).and_return(nil)
      expect(tracker.send(:w9_out_of_date?, contractor, changed)).to be(false)
    end

    it "reads an approved paper W-9 as on file, though a paper upload stores no TIN fields" do
      contractor = create(:employee, :contractor, company: company, email: "paper.w9@example.test")
      allow(contractor).to receive(:form_1099_tin).and_return({ type: "SSN", digits: "123456789" })
      paper = Struct.new(:tin_last4, :tin_type, :payload, :paper_upload?).new(nil, nil, { "upload" => true }, true)
      review = Struct.new(:status, :submission).new("applied", paper)
      status, = described_class.new(company, today: today).send(:w9_status, contractor, nil, review)
      expect(status).to eq("paper_w9_on_file")
    end

    let(:contractor) { create(:employee, :contractor, company: company, email: "contractor@example.test") }

    it "reads a contractor with a TIN and no W-9 as Missing — TIN on file" do
      expect(row(contractor, form: "w9")).to have_attributes(status: "missing_tin_on_file", never_received: false)
    end

    it "reads a contractor with no TIN as Missing — no TIN" do
      contractor.update_columns(ssn_encrypted: nil)
      expect(row(contractor, form: "w9").status).to eq("missing_no_tin")
    end

    it "reads the legacy W-9 on file tick as Marked on file, scan missing" do
      contractor.update_columns(w9_on_file: true)
      expect(row(contractor, form: "w9").status).to eq("marked_on_file")
    end

    it "lists only active W-2 employees for the W-4 and contractors for the W-9" do
      contractor
      employee
      rows = described_class.new(company, today: today).rows
      expect(rows.map { |item| [ item.employee.id, item.form ] }).to contain_exactly([ employee.id, "w4" ], [ contractor.id, "w9" ])
    end
  end
end
