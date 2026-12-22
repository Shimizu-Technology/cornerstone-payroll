# frozen_string_literal: true

module EmployeeDocuments
  # Posts a company's 1099-NEC recipient copies (Copy B, with the
  # Instructions for Recipient behind it) to the employee app for one tax
  # year, the same way PostW2GuCopies posts W-2GU copies. Each contractor
  # who gets a 1099 gets their own frozen PDF in employee_documents
  # (tax_form "form_1099_nec"), with a SHA-256 fingerprint.
  #
  # Nothing posts unless the staff download would print the same copies as
  # final (Form1099NecFilingState): Cornerstone files the year's 1099s, the
  # "1099s ready" sign-off is current on these exact inputs, the workspace
  # isn't a practice copy, and every value fits the form. The company's
  # employee_portal.features.tax_forms switch must be on.
  #
  # Paper still goes out. Contractors can't choose electronic-only delivery
  # (there is no 1099 delivery consent), so the app copy is a convenience
  # next to the paper Copy B and no consent is asked for.
  #
  # Idempotent: a contractor who already has a 1099-NEC copy for the year
  # (posted or withdrawn) is skipped, so a rerun posts only what is missing
  # and a withdrawn copy stays withdrawn while its corrected form is
  # prepared, as with a withdrawn W-2GU.
  #
  # The PDFs are drawn and uploaded before any lock is held. Then the company
  # lock (mark ready and the staff downloads take it too) is taken, the
  # filing state is read again uncached, and the rows commit under it. If
  # anything changed, nothing posts and the uploads are removed.
  class PostForm1099NecCopies
    TAX_FORM = EmployeeDocument::FORM_1099_NEC

    Result = Struct.new(:status, :documents, :problems, keyword_init: true) do
      def posted_count
        documents.size
      end
    end

    STATUSES = %i[posted feature_off unsupported_year not_filed not_final no_payees does_not_fit changed].freeze

    def initialize(company:, year:, user: nil, actor: nil)
      @company = company
      @year = year.to_i
      @user = user
      @actor = actor || (AuditActor.for_user(user) if user) || Current.actor
    end

    # Why posting can't run now, or nil. Cheap enough for the staff screen.
    def blocker
      return :feature_off unless CompanyFeatures.for(@company).employee_portal_feature?(:tax_forms)
      return :unsupported_year unless Form1099NecOfficialCopies.supported_tax_year?(@year)

      nil
    end

    def call
      if (reason = blocker)
        return result(reason)
      end

      state = @company.with_lock { Form1099NecFilingState.call(company: @company, year: @year) }
      return result(:not_filed) unless state.cornerstone_files
      return result(:not_final) unless state.final && state.report
      return result(:no_payees) if state.payee_rows.empty?

      problems = copies(state.report).problems
      return result(:does_not_fit, [], problems) if problems.any?

      pdfs = pending_employee_ids(state).index_with { |employee_id| copies(state.report, employee_id).generate }
      documents = with_staged_uploads(pdfs) { |staged| post!(state, staged) }
      return result(:changed) if documents == :changed

      result(:posted, documents)
    rescue Form1099NecOfficialCopies::DoesNotFit => e
      result(:does_not_fit, [], e.problems)
    end

    private

    def result(status, documents = [], problems = [])
      Result.new(status: status, documents: documents, problems: problems)
    end

    def copies(report, employee_id = nil)
      Form1099NecOfficialCopies.new(company: @company, report: report, kind: "recipient", draft: false,
        practice: @company.practice_copy?, employee_id: employee_id)
    end

    def documented_employee_ids
      EmployeeDocument.form_1099_nec_forms.where(company_id: @company.id, tax_year: @year)
        .order(:employee_id).distinct.pluck(:employee_id).to_set
    end

    def pending_employee_ids(state)
      done = documented_employee_ids
      state.payee_rows.map { |row| row[:employee_id] }.reject { |id| done.include?(id) }.sort
    end

    # Uploads each copy before the lock, then removes every upload that
    # didn't end up in a committed row (a change, a rerun that raced this
    # one, or an error). An upload counts as kept once its row commits, so
    # an error raised after the commit can't strand a committed row
    # without its file.
    def with_staged_uploads(pdfs)
      employees = Employee.where(company_id: @company.id, id: pdfs.keys).index_by(&:id)
      staged = {}
      kept = []
      @committed_keys = Set.new
      begin
        pdfs.each do |employee_id, bytes|
          employee = employees[employee_id]
          next unless employee

          staged[employee_id] = FreezePdf.stage(bytes: bytes, source: employee, revision: 1, tax_year: @year, tax_form: TAX_FORM)
        end
        outcome = yield staged
        kept = outcome.map(&:storage_key) if outcome.is_a?(Array)
        outcome
      ensure
        staged.each_value do |upload|
          next if kept.include?(upload.key) || @committed_keys.include?(upload.key)

          FreezePdf.remove_uncommitted_object(upload.key)
        end
      end
    end

    def post!(state, staged)
      @company.with_lock do
        # The switch, the year or the inputs could have changed while the
        # PDFs were drawn. Read all of them fresh: the request's query cache
        # and the per-request feature cache would replay the earlier reads.
        recheck, blocked = ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache { [ Form1099NecFilingState.call(company: @company, year: @year), blocker ] }
        end
        next :changed if blocked
        next :changed if recheck.signature != state.signature

        done = documented_employee_ids
        employees = Employee.where(company_id: @company.id, id: staged.keys).order(:id).index_by(&:id)
        posted_at = Time.current
        documents = staged.sort.filter_map do |employee_id, upload|
          employee = employees[employee_id]
          next if employee.nil? || done.include?(employee_id)

          # The 1099 inputs the copy was drawn from, so staff can see when
          # the figures change after posting (a copy is never reposted).
          facts = { payroll_facts_sha256: state.fingerprint, payroll_facts_checked_at: posted_at }
          document = FreezePdf.record_staged!(upload, source: employee, tax_year: @year, tax_form: TAX_FORM, posted_at: posted_at,
            revision: 1, payroll_facts: facts)
          TaxFormRetention.extend_former_access!(employee: employee, tax_year: @year, actor: @actor, user: @user)
          document
        end
        # An outer transaction that rolls back takes the rows with it.
        keys = documents.map(&:storage_key)
        EmployeeDocument.current_transaction.after_rollback { keys.each { |key| FreezePdf.remove_uncommitted_object(key) } }
        EmployeeDocument.current_transaction.after_commit { @committed_keys.merge(keys) }
        audit!(documents, state) if documents.any?
        unsent = TaxFormNotice.ensure_pending!(company: @company, tax_year: @year, tax_form: TAX_FORM)
        EmployeeDocument.current_transaction.after_commit { enqueue_notices! } if unsent.positive?
        documents
      end
    end

    # The rows are committed by now. A failed enqueue is reported, not
    # raised: the notices stay pending and the recurring sweep
    # (DispatchEmployeeTaxFormNoticesJob, config/recurring.yml) sends them.
    def enqueue_notices!
      DispatchEmployeeTaxFormNoticesJob.perform_later(@company.id)
    rescue StandardError => e
      Rails.logger.error("[#{self.class.name}] Notice dispatch enqueue failed for company #{@company.id}: #{e.class}")
      Rails.error.report(e, handled: true, context: { company_id: @company.id, tax_year: @year, tax_form: TAX_FORM })
    end

    def audit!(documents, state)
      AuditLog.record!(
        user: @user, actor: @actor, organization_id: @company.organization_id, company_id: @company.id,
        action: "employee_tax_forms#posted", record_type: "Company", record_id: @company.id,
        subject_name: "#{@year} 1099-NEC contractor copies", event_category: "employee_portal",
        metadata: {
          tax_year: @year, tax_form: TAX_FORM, document_kind: "form_1099_nec_recipient_copy_b", posted_count: documents.size,
          employee_document_ids: documents.map(&:id), inputs_fingerprint: state.fingerprint,
          ready_fingerprint: state.readiness&.ready_fingerprint
        }
      )
    end
  end
end
