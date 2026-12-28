# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      # What the employee app needs to open a link: who it is for, whether the
      # job is current or former, the company's switches, and the next payday
      # when it is known for certain.
      class ContextController < BaseController
        include RecentVerification

        FEATURES = %i[stubs tax_forms profile_requests delivery_consent].freeze

        # The app reads the terms status here to ask for acceptance.
        skip_before_action :require_current_terms_acceptance!

        def show
          response.headers["Cache-Control"] = "no-store"
          features = CompanyFeatures.for(employee_access_context.company)
          open_features = FEATURES.index_with { |feature| feature_open?(features, feature) }
          contractor = employee_access_context.employee.contractor?
          # Closed for a 1099 contractor, who has no W-4 (history_open?).
          if W4EmployeeSigning.history_open?(employee_access_context)
            open_features[:withholding] = true
            open_features[:w4_drafts] = true if !impersonated_session? && W4EmployeeSigning.signing_open?(@employee_link)
          end
          if Timekeeping::PhoneClock.can_view?(link: @employee_link, user: current_user, impersonated: impersonated_session?) &&
              clocks_in?(employee_access_context.employee)
            open_features[:phone_clock] = true
          end
          open_features[:statement_email] = true if statement_email_open?
          # Time off is for employees; a 1099 contractor has no leave to request.
          open_features[:leave_requests] = true if open_features[:phone_clock] && !contractor && leave_requests_open?
          open_features[:clock_rules] = true if open_features[:phone_clock] && clock_rules_open?
          task = W4HrTasks.current(@employee_link.employee) if open_features[:w4_drafts] && Current.view_as_grant.nil?
          request = open_w4_request if open_features[:w4_drafts] && Current.view_as_grant.nil?
          w9 = open_w9_request if contractor
          render json: {
            first_name: employee_access_context.employee.first_name.to_s.squish.presence,
            payroll_firm_name: employee_access_context.company.organization&.name.to_s.squish.presence,
            status: employee_access_context.status,
            # "1099" for a contractor: the app says so and that no tax is withheld.
            worker_type: contractor ? "1099" : "w2",
            former_access_until: former_access_date&.iso8601,
            next_payday: next_payday&.pay_date&.iso8601,
            # True while the date comes from the pay schedule and no pay period exists yet.
            next_payday_expected: next_payday&.expected == true,
            # How paper W-2s reach employees: "mailed", "handed_out", or nil when not set (M4-5).
            w2_delivery: employee_access_context.company.w2_delivery,
            # The W-2GU or 1099-NEC this worker is due next: its tax year and date, or nil.
            tax_forms_due: EmployeeProfiles::TaxFormsDue.for(employee_access_context.employee),
            demo: employee_access_context.company.demo?,
            features: open_features,
            **(task ? { w4_task: W4HrTasks.portal_status(task) } : {}),
            **(request ? { w4_request: request } : {}),
            **(w9 ? { w9_request: w9 } : {}),
            **terms_status,
            **supervisor_workspace
          }
        end

        private

        # A W-4 request staff emailed from the forms tracker that is still open,
        # so Home can lead to the form (the email isn't the only way in).
        def open_w4_request
          employee = @employee_link.employee
          request = OnboardingForms::Tracker.new(employee.company, employee_ids: [ employee.id ]).open_w4_request(employee)
          return unless request

          { state: request.submitted ? "submitted" : "open", wording: request.wording, requested_on: request.requested_on.iso8601 }
        end

        # The W-9 the company waits for from this contractor, or the one they
        # signed while it waits for review (piece 3b), so Home and Tax forms
        # say so. Only the signed-in contractor's own, in this company; never
        # in a support view. Reads only: the form itself (W9Controller#show,
        # which can add a draft signing version) opens only when the app is
        # told signing online is available here and the contractor opens it.
        def open_w9_request
          return if impersonated_session? || Current.view_as_grant.present? || @employee_link.nil?

          employee = @employee_link.employee
          return unless employee.contractor? && employee.company_id == employee_access_context.company.id

          request = OnboardingForms::Tracker.new(employee.company, employee_ids: [ employee.id ]).open_w9_request(employee)
          return unless request

          if request.signed_on
            { state: "signed", signed_on: request.signed_on.iso8601, can_sign_online: false }
          else
            { state: "open", requested_on: request.requested_on.iso8601, can_sign_online: w9_signing_online?(employee) }
          end
        end

        # The same gates the signing endpoints check (W9Controller,
        # W9SigningService), read without writing: the app shows the button
        # only when signing can work, and the paper form otherwise.
        def w9_signing_online?(employee)
          company = employee_access_context.company
          @employee_link.active? && !@employee_link.activation_locked? &&
            employee.status != "terminated" && !employee.w9_intake_closed? &&
            CompanyFeatures.for(company).employee_portal_feature?(:tax_forms) &&
            ModuleSwitch.on?(company, W9Digital::KEY) && W9CeremonyVersion.usable_now_for?(company)
        end

        # The Terms and Privacy Notice in effect, and whether this link agreed
        # to them. The app asks again when a new version takes effect. Not in a
        # support view, which can't agree for the employee.
        def terms_status
          # A former employee isn't asked (EmployeePortal::BaseController).
          return {} if impersonated_session? || @employee_link.nil? || @employee_link.former?

          status = EmployeeTermsAcceptance.status(@employee_link)
          status ? { terms: status } : {}
        end

        # A time supervisor who also works here switches back to team review
        # with the same sign-in (#874). Never offered in a support view.
        def supervisor_workspace
          return {} if impersonated_session? || !current_user&.time_supervisor?
          return {} unless current_user.supervisor_company_ids.include?(employee_access_context.company_id)

          url = supervisor_workspace_url
          url ? { supervisor_workspace_url: url } : {}
        end

        def supervisor_workspace_url
          uri = URI.parse(ENV["FRONTEND_URL"].to_s.strip)
          "#{uri.scheme}://#{uri.authority}/supervisor" if uri.is_a?(URI::HTTP) && uri.host.present?
        rescue URI::InvalidURIError
          nil
        end

        # Whether this worker uses the time clock, so Home leads with it or
        # leaves it out. Employees and hourly contractors clock in. A
        # flat-fee contractor is left out only when it is clear they don't:
        # their company puts its clock workers on assignments, they have
        # none, and they have no shift on record (which keeps an open shift
        # and its history in reach). The phone clock takes a clock-in with no
        # assignment, so in a company that gives nobody one, a missing one
        # says nothing and the clock stays (when unsure, show it).
        def clocks_in?(employee)
          return true unless employee.contractor_flat_fee?

          company_id = employee.company_id
          return true unless TimekeepingWorkerAssignment.active.exists?(company_id: company_id)

          subject = TimekeepingClockSubject.find_by(company_id: company_id, employee_id: employee.id)
          return false unless subject

          TimekeepingWorkerAssignment.active.exists?(company_id: company_id, clock_subject_id: subject.id) ||
            TimekeepingShift.exists?(company_id: company_id, clock_subject_id: subject.id)
        end

        # Time off (#878) is demo-only, even where the phone clock is open for a
        # real company. Never offered in a support view, which can't request leave.
        def leave_requests_open?
          return false if impersonated_session? || Current.view_as_grant.present? || @employee_link.nil?

          Timekeeping::LeaveRequests.available?(@employee_link.company)
        end

        # Clock rules, hours alerts and category switches (p3.02, #875) are
        # open for demo companies and real companies with
        # timekeeping.clock_rules on. Never offered in a support view.
        def clock_rules_open?
          return false if impersonated_session? || Current.view_as_grant.present? || @employee_link.nil?

          Timekeeping::ClockRules.available?(@employee_link.company)
        end

        # Email-to-self (#880): the worker's own link, never a support view.
        def statement_email_open?
          return false if impersonated_session? || Current.view_as_grant.present? || @employee_link.nil?

          WorkerStatements.available?(@employee_link.company) && @employee_link.active? &&
            WorkerStatements.current_worker?(@employee_link.employee)
        end

        # Profile cards close at a former link's original cutoff, even while a
        # posted W-2GU copy keeps tax forms and stubs open (M4-5).
        def feature_open?(features, feature)
          return false unless features.employee_portal_feature?(feature)

          feature != :profile_requests || employee_access_context.profile_access_open?
        end

        # The last Guam day of read-only access (former_access_until is the end of that day).
        def former_access_date
          return unless employee_access_context.former? && employee_access_context.former_access_until

          employee_access_context.former_access_until.in_time_zone(PayrollBusinessClock::TIME_ZONE).to_date
        end

        # The settled next regular payday, or the one the confirmed pay
        # schedule expects (EmployeeProfiles::NextPayday, §8a).
        def next_payday
          return @next_payday if defined?(@next_payday)

          @next_payday = EmployeeProfiles::NextPayday.for(employee_access_context)
        end
      end
    end
  end
end
