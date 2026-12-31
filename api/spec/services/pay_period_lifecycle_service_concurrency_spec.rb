# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe PayPeriodLifecycleService, :postgres_concurrency, type: :service do
  self.use_transactional_tests = false
  let!(:verification_tables) { ensure_verified_test_tax_years(2024, 2025, 2026) }
  after { verification_tables.each(&:destroy!) }

  let!(:organization) { Organization.create!(name: "Lifecycle Concurrency #{SecureRandom.hex(4)}") }
  let!(:company) { create(:company, organization: organization, auto_create_fit_check: false) }
  let!(:department) { Department.create!(company: company, name: "Concurrency") }
  let!(:actor) { create(:user, company: company, organization: organization, role: "admin") }
  let!(:employee) { create(:employee, company: company, department: department) }
  let!(:pay_period) do
    create(
      :pay_period,
      company: company,
      status: "approved",
      approved_at: Time.current,
      approved_by_id: actor.id,
      start_date: Date.new(2026, 6, 1),
      end_date: Date.new(2026, 6, 14),
      pay_date: Date.new(2026, 6, 19)
    )
  end
  let!(:payroll_item) do
    create(
      :payroll_item,
      company: company,
      pay_period: pay_period,
      employee: employee,
      gross_pay: 1_200,
      net_pay: 1_008.20,
      withholding_tax: 100,
      social_security_tax: 74.40,
      medicare_tax: 17.40,
      employer_social_security_tax: 74.40,
      employer_medicare_tax: 17.40
    )
  end

  after do
    cleanup_concurrency_records
  end

  it "applies commit side effects exactly once when two commits compete" do
    first_at_posting, release_first = pause_first_commit_at_liability_posting
    results = Queue.new

    first = lifecycle_thread(results, :commit!)
    first_at_posting.pop
    second = lifecycle_thread(results, :commit!)
    release_first << true
    [ first, second ].each { |thread| Timeout.timeout(10) { thread.join } }

    outcomes = 2.times.map { results.pop }
    expect(outcomes.count { |status, _| status == :ok }).to eq(1)
    expect(outcomes.filter_map { |status, value| value if status == :error })
      .to contain_exactly(an_instance_of(PayPeriodLifecycleService::InvalidTransitionError))
    expect_exactly_once_commit_effects
  end

  it "lets only one of two staff take the same released number, including its padded spelling" do
    alternate_actor = create(:user, company:, organization:, role: "admin")
    company.update!(next_check_number: 3000)
    pay_period.update!(status: "committed", committed_at: Time.current)
    payroll_item.update!(check_number: "2001")
    other_period = create(:pay_period, :committed, company:, start_date: Date.new(2026, 6, 15),
      end_date: Date.new(2026, 6, 28), pay_date: Date.new(2026, 7, 2))
    other_item = create(:payroll_item, :with_check, company:, employee:, pay_period: other_period, check_number: "2002")
    source_period = create(:pay_period, :voided, company:, start_date: Date.new(2026, 5, 18),
      end_date: Date.new(2026, 5, 31), pay_date: Date.new(2026, 6, 5))
    source = create(:payroll_item, company:, employee:, pay_period: source_period, check_number: "01001", voided: true)
    create(:check_event, payroll_item: source, user: actor, event_type: "voided", check_number: source.check_number)
    review = CheckNumberRelease.new(source).preview
    CheckNumberRelease.release_existing!(source, {
      "token" => review.fetch(:token), "confirmation" => CheckNumberReleaseHistory::CONFIRMATION
    }) { actor }

    ready = Queue.new
    start = Queue.new
    threads = [
      [ payroll_item.id, actor.id, "01001" ],
      [ other_item.id, alternate_actor.id, "1001" ]
    ].map do |item_id, user_id, number|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          start.pop
          CheckNumberCorrectionService.new(payroll_item: PayrollItem.find(item_id), new_check_number: number,
            actor: User.find(user_id), reason: "Use reviewed blank check stock").call
          :assigned
        rescue CheckNumberConflict::Error, CheckNumberCorrectionService::Error
          :taken
        end
      end
    end
    2.times { Timeout.timeout(10) { ready.pop } }
    2.times { start << true }
    expect(threads.map { |thread| Timeout.timeout(10) { thread.value } }).to contain_exactly(:assigned, :taken)
    expect(CheckNumberIdentity.matching(company.payroll_items, :check_number, [ "1001" ]).count).to eq(1)
  ensure
    threads&.each { |thread| thread.kill if thread.alive? }
  end

  it "does not let a delayed unapprove overwrite a completed commit" do
    first_at_posting, release_first = pause_first_commit_at_liability_posting
    results = Queue.new

    commit_thread = lifecycle_thread(results, :commit!)
    first_at_posting.pop
    unapprove_thread = lifecycle_thread(results, :unapprove!, reason: "Review draft payroll before approval")
    release_first << true
    [ commit_thread, unapprove_thread ].each { |thread| Timeout.timeout(10) { thread.join } }

    outcomes = 2.times.map { results.pop }
    expect(outcomes.count { |status, _| status == :ok }).to eq(1)
    expect(outcomes.filter_map { |status, value| value if status == :error })
      .to contain_exactly(an_instance_of(PayPeriodLifecycleService::InvalidTransitionError))
    expect_exactly_once_commit_effects
    expect(pay_period.reload).to have_attributes(
      status: "committed",
      approved_by_id: actor.id,
      unapproved_at: nil,
      unapproved_by_id: nil
    )
  end

  it "does not deadlock commit against the check-number worksheet" do
    # Renumbers below the next check number, so no counter confirmation is asked.
    company.update_columns(next_check_number: 3000)
    commit_at_check_assignment, release_commit = pause_commit_at_check_assignment
    worksheet_at_company_lock = observe_worksheet_company_lock
    results = Queue.new

    commit_thread = lifecycle_thread(results, :commit!)
    commit_at_check_assignment.pop
    worksheet_thread = check_number_worksheet_thread(results)
    Timeout.timeout(10) { worksheet_at_company_lock.pop }
    release_commit << true
    [ commit_thread, worksheet_thread ].each { |thread| Timeout.timeout(10) { thread.join } }

    expect(2.times.map { results.pop }).to contain_exactly([ :ok, :commit! ], [ :ok, :worksheet ])
    expect_exactly_once_commit_effects
    expect(payroll_item.reload.check_number).to eq("2500")
    expect(payroll_item.check_events.where(event_type: "renumbered").count).to eq(1)
  end

  it "reuses annual YTD aggregates across sequential pay-period commits" do
    second_period = create(
      :pay_period,
      company: company,
      status: "approved",
      approved_at: Time.current,
      approved_by_id: actor.id,
      start_date: pay_period.start_date + 14.days,
      end_date: pay_period.end_date + 14.days,
      pay_date: pay_period.pay_date + 14.days
    )
    create(
      :payroll_item,
      company: company,
      pay_period: second_period,
      employee: employee,
      gross_pay: 800,
      net_pay: 671.80,
      withholding_tax: 70,
      social_security_tax: 49.60,
      medicare_tax: 11.60,
      employer_social_security_tax: 49.60,
      employer_medicare_tax: 11.60
    )

    described_class.new(pay_period: pay_period, actor: actor).commit!
    expect {
      described_class.new(pay_period: second_period, actor: actor).commit!
    }.to raise_error(described_class::InvalidTransitionError, /Recalculate/)
    # A fresh calculation/review is required after the first commit.
    second_period.payroll_items.each do |item|
      item.update!(tax_rule_snapshot: item.tax_rule_snapshot.merge("annual_fica_context" =>
        EmployeeYearFicaContext.new(employee: item.employee, year: second_period.pay_date.year,
          excluding_pay_period_id: second_period.id).snapshot))
    end
    described_class.new(pay_period: second_period, actor: actor).commit!

    expect(EmployeeYtdTotal.find_by!(employee: employee, year: pay_period.pay_date.year).gross_pay).to eq(2_000)
    expect(CompanyYtdTotal.find_by!(company: company, year: pay_period.pay_date.year).gross_pay).to eq(2_000)
  end

  it "serializes a readiness change after the payroll transition decision" do
    EmployeeDocumentReadiness.seed_new_hire!(employee: employee, actor: actor)
    employee.employee_document_requirements.each do |requirement|
      document = create(:client_document, company: company, employee: employee, uploaded_by: actor)
      requirement.update!(
        client_document: document,
        status: "verified",
        received_at: 1.day.ago,
        reviewed_by: actor,
        reviewed_at: 1.day.ago,
        review_note: "Verified before payroll"
      )
    end
    requirement = employee.employee_document_requirements.first
    readiness_checked = Queue.new
    release_transition = Queue.new
    writer_backend_pid = Queue.new
    results = Queue.new

    allow(EmployeeDocumentReadiness).to receive(:require_payroll_ready!).and_wrap_original do |original, period|
      original.call(period)
      readiness_checked << true
      release_transition.pop
    end

    commit_thread = lifecycle_thread(results, :commit!)
    review_thread = nil
    begin
      Timeout.timeout(5) { readiness_checked.pop }
      review_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          thread_requirement = EmployeeDocumentRequirement.find(requirement.id)
          writer_backend_pid << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
          EmployeeDocumentRequirementReviewService.new(
            requirement: thread_requirement,
            actor: User.find(actor.id),
            attributes: {
              status: "received",
              lock_version: thread_requirement.lock_version
            }
          ).call!
          results << [ :ok, :review ]
        rescue StandardError => e
          results << [ :error, e ]
        end
      end
      backend_pid = Timeout.timeout(5) { writer_backend_pid.pop }
      wait_for_database_lock!(backend_pid)
      expect(review_thread.join(0.2)).to be_nil
    ensure
      release_transition << true
    end

    [ commit_thread, review_thread ].compact.each { |thread| Timeout.timeout(10) { thread.join } }

    expect(2.times.map { results.pop }).to contain_exactly([ :ok, :commit! ], [ :ok, :review ])
    expect(pay_period.reload).to be_committed
    expect(requirement.reload.status).to eq("received")
  end

  it "creates only one fresh revision when two unpaid reopen requests compete" do
    described_class.new(pay_period: pay_period, actor: actor).commit!
    paused, release = Queue.new, Queue.new
    results = Queue.new
    count = 0
    mutex = Mutex.new
    allow_any_instance_of(PayrollRevisionPaymentPreflight).to receive(:retire!).and_wrap_original do |original, **kwargs|
      first_call = mutex.synchronize { count += 1; count == 1 }
      if first_call
        paused << true
        release.pop
      end
      original.call(**kwargs)
    end
    first_thread = financial_revision_thread(results, :reopen)
    second_thread = nil
    begin
      Timeout.timeout(5) { paused.pop }
      second_thread = financial_revision_thread(results, :reopen)
    ensure
      release << true
      [ first_thread, second_thread ].compact.each { |thread| Timeout.timeout(10) { thread.join } }
    end
    outcomes = 2.times.map { results.pop }
    expect(outcomes.count { |status, _| status == :ok }).to eq(1)
    expect(outcomes.count { |status, error| status == :error && error.is_a?(PayPeriodCorrectionService::InvalidStateError) }).to eq(1)
    expect(pay_period.reload).to be_voided
    expect(PayPeriod.where(source_pay_period_id: pay_period.id).count).to eq(1)
    expect(payroll_item.check_events.where(event_type: "voided").count).to eq(1)
    expect(EmployeeYtdTotal.find_by!(employee: employee, year: pay_period.pay_date.year).gross_pay).to eq(0)
  end

  it "waits for a concurrent check delivery and then refuses to reverse its payroll" do
    described_class.new(pay_period: pay_period, actor: actor).commit!
    payroll_item.reload.update!(check_printed_at: Time.current)
    paused, release, void_backend_pid = Queue.new, Queue.new, Queue.new
    results = Queue.new
    allow_any_instance_of(PayrollItem).to receive(:lock!).and_wrap_original do |original, *args|
      value = original.call(*args)
      if Thread.current[:delivery_race]
        paused << true
        release.pop
      end
      value
    end
    delivery = Thread.new do
      Thread.current[:delivery_race] = true
      ActiveRecord::Base.connection_pool.with_connection do
        PayrollItem.find(payroll_item.id).mark_delivered!(expected_fingerprint: PayrollItem.find(payroll_item.id).issue_fingerprint, expected_check_number: payroll_item.check_number, expected_net_pay: payroll_item.net_pay, user: User.find(actor.id),
          delivered_on: PayrollItem.find(payroll_item.id).pay_period.pay_date, delivery_method: "hand_delivery", attestation: true)
        results << [ :ok, :delivered ]
      rescue StandardError => e
        results << [ :error, e ]
      end
    end
    reversal = nil
    begin
      Timeout.timeout(5) { paused.pop }
      reversal = financial_revision_thread(results, :void, backend_pid: void_backend_pid)
      wait_for_database_lock!(Timeout.timeout(5) { void_backend_pid.pop })
      expect(reversal.join(0.2)).to be_nil
    ensure
      release << true
      [ delivery, reversal ].compact.each { |thread| Timeout.timeout(10) { thread.join } }
    end
    outcomes = 2.times.map { results.pop }
    expect(outcomes).to include([ :ok, :delivered ])
    expect(outcomes.any? { |status, error| status == :error && error.is_a?(PayPeriodCorrectionService::InvalidStateError) }).to be(true)
    expect(pay_period.reload).not_to be_voided
    expect(payroll_item.reload).not_to be_voided
    expect(EmployeeYtdTotal.find_by!(employee: employee, year: pay_period.pay_date.year).gross_pay).to eq(1200)
  end

  it "serializes a payment attachment behind cascade void and rejects the now-voided target" do
    described_class.new(pay_period: pay_period, actor: actor).commit!
    payment = create(:non_employee_check, company: company, pay_period: nil,
      created_by: actor, check_number: "7777", payment_period_type: "none")
    controller = Api::V1::Admin::NonEmployeeChecksController
    allow_any_instance_of(controller).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(controller).to receive(:current_user).and_return(actor)
    paused, release, attachment_backend_pid = Queue.new, Queue.new, Queue.new
    results = Queue.new
    allow_any_instance_of(PayrollRevisionPaymentPreflight).to receive(:retire!).and_wrap_original do |original, **kwargs|
      paused << true
      release.pop
      original.call(**kwargs)
    end
    reversal = financial_revision_thread(results, :void)
    attachment = nil
    begin
      Timeout.timeout(5) { paused.pop }
      attachment = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          attachment_backend_pid << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.patch "/api/v1/admin/non_employee_checks/#{payment.id}",
            params: { **reviewed_check_params(payment), non_employee_check: { pay_period_id: pay_period.id } }, as: :json
          results << [ :ok, session.response.status ]
        rescue StandardError => e
          results << [ :error, e ]
        end
      end
      wait_for_database_lock!(Timeout.timeout(5) { attachment_backend_pid.pop })
      expect(attachment.join(0.2)).to be_nil
    ensure
      release << true
      [ reversal, attachment ].compact.each { |thread| Timeout.timeout(10) { thread.join } }
    end
    expect(2.times.map { results.pop }).to contain_exactly([ :ok, :void ], [ :ok, 422 ])
    expect(pay_period.reload).to be_voided
    expect(payment.reload.pay_period_id).to be_nil
    expect(payment).not_to be_voided
  end

  private

  def financial_revision_thread(results, operation, backend_pid: nil)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        backend_pid << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()") if backend_pid
        method = operation == :reopen ? :reopen_unpaid! : :void!
        PayPeriodCorrectionService.public_send(method,
          authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: PayPeriod.find(pay_period.id),
          actor: User.find(actor.id), reason: "Correct an unissued payroll")
        results << [ :ok, operation ]
      rescue StandardError => e
        results << [ :error, e ]
      end
    end
  end

  def wait_for_database_lock!(backend_pid)
    pid = Integer(backend_pid)
    Timeout.timeout(5) do
      loop do
        wait_event_type = ActiveRecord::Base.connection.select_value(
          "SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{pid}"
        )
        break if wait_event_type == "Lock"

        sleep 0.01
      end
    end
  end

  def lifecycle_thread(results, operation, **options)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        period = PayPeriod.find(pay_period.id)
        thread_actor = User.find(actor.id)
        described_class.new(pay_period: period, actor: thread_actor, ip_address: "127.0.0.1").public_send(operation, **options)
        results << [ :ok, operation ]
      rescue StandardError => e
        results << [ :error, e ]
      end
    end
  end

  def pause_first_commit_at_liability_posting
    first_at_posting = Queue.new
    release_first = Queue.new
    call_count = 0
    mutex = Mutex.new

    allow(PayrollLiabilityPostingService).to receive(:post!).and_wrap_original do |original, **kwargs|
      first_call = mutex.synchronize do
        call_count += 1
        call_count == 1
      end
      if first_call
        first_at_posting << true
        release_first.pop
      end
      original.call(**kwargs)
    end

    [ first_at_posting, release_first ]
  end

  def pause_commit_at_check_assignment
    commit_at_check_assignment = Queue.new
    release_commit = Queue.new
    paused_once = false
    mutex = Mutex.new

    allow_any_instance_of(Company).to receive(:assign_check_numbers!).and_wrap_original do |original, *args|
      first_call = mutex.synchronize do
        next false if paused_once

        paused_once = true
      end
      if first_call
        commit_at_check_assignment << true
        release_commit.pop
      end
      original.call(*args)
    end

    [ commit_at_check_assignment, release_commit ]
  end

  # The worksheet reaches the company lock through the check write lock.
  def observe_worksheet_company_lock
    worksheet_at_company_lock = Queue.new
    allow(CheckWriteLock).to receive(:lock!).and_wrap_original do |original, **kwargs|
      worksheet_at_company_lock << true if Thread.current[:check_number_worksheet]
      original.call(**kwargs)
    end
    worksheet_at_company_lock
  end

  def check_number_worksheet_thread(results)
    Thread.new do
      Thread.current[:check_number_worksheet] = true
      ActiveRecord::Base.connection_pool.with_connection do
        period = PayPeriod.find(pay_period.id)
        thread_actor = User.find(actor.id)
        CheckNumberBatchCorrectionService.new(
          pay_period: period,
          changes: [ { "source_type" => "payroll_item", "source_id" => payroll_item.id, "check_number" => "2500" } ],
          actor: thread_actor,
          ip_address: "127.0.0.1"
        ).call
        results << [ :ok, :worksheet ]
      rescue StandardError => e
        results << [ :error, e ]
      end
    end
  end

  def expect_exactly_once_commit_effects
    expect(pay_period.reload.status).to eq("committed")
    expect(EmployeeYtdTotal.find_by!(employee: employee, year: pay_period.pay_date.year).gross_pay).to eq(1_200)
    expect(CompanyYtdTotal.find_by!(company: company, year: pay_period.pay_date.year).gross_pay).to eq(1_200)
    expect(pay_period.payroll_liability_postings.where(posting_type: "commit").count).to eq(1)
    expect(payroll_item.check_events.where(event_type: "assigned").count).to eq(1)
  end

  def cleanup_concurrency_records
    company_id = company.id
    employee_id = employee.id
    pay_period_ids = PayPeriod.where(company_id: company_id).pluck(:id)
    payroll_item_ids = PayrollItem.where(pay_period_id: pay_period_ids).pluck(:id)

    delete_check_events_for_cleanup(payroll_item_ids)
    NonEmployeeCheck.where(company_id: company_id).find_each(&:destroy!)
    PayrollLiabilityEntry.where(company_id: company_id).delete_all
    PayrollLiabilityPosting.where(company_id: company_id).delete_all
    PayrollItemDeduction.where(payroll_item_id: payroll_item_ids).delete_all
    PayrollItem.where(id: payroll_item_ids).delete_all
    delete_readiness_events_for_cleanup(company_id)
    EmployeeDocumentRequirement.where(company_id: company_id).delete_all
    ClientDocument.where(company_id: company_id).delete_all
    EmployeeYtdTotal.where(employee_id: employee_id).delete_all
    CompanyYtdTotal.where(company_id: company_id).delete_all
    PayPeriodCorrectionEvent.where(company_id: company_id).delete_all
    PayPeriod.where(id: pay_period_ids).update_all(source_pay_period_id: nil, superseded_by_id: nil)
    PayPeriod.where(id: pay_period_ids).delete_all
    EmployeeCompensationChange.where(employee_id: employee_id).delete_all
    Employee.where(id: employee_id).delete_all
    Department.where(id: department.id).delete_all
    with_audit_log_owner_escape_hatch { AuditLog.where(company_id: company_id).delete_all }
    User.where(company_id: company_id).delete_all
    Company.where(id: company_id).delete_all
    Organization.where(id: organization.id).delete_all
  end

  def delete_readiness_events_for_cleanup(company_id)
    connection = EmployeeDocumentRequirementEvent.connection
    connection.execute(
      "ALTER TABLE employee_document_requirement_events DISABLE TRIGGER employee_document_requirement_events_append_only"
    )
    EmployeeDocumentRequirementEvent.where(company_id: company_id).delete_all
  ensure
    connection&.execute(
      "ALTER TABLE employee_document_requirement_events ENABLE TRIGGER employee_document_requirement_events_append_only"
    )
  end


  def delete_check_events_for_cleanup(payroll_item_ids)
    connection = CheckEvent.connection
    connection.execute("ALTER TABLE check_events DISABLE TRIGGER check_events_append_only")
    CheckEvent.where(payroll_item_id: payroll_item_ids).delete_all
  ensure
    connection&.execute("ALTER TABLE check_events ENABLE TRIGGER check_events_append_only")
  end
end
