# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayPeriodReadiness::Check do
  include_context "pay period readiness fixture"

  before { company }
  after { travel_back }

  def alerts_at(time, companies = [ company ])
    travel_to(time)
    described_class.for_companies(companies.map(&:reload))
  end

  it "warns that the next period needs a pay run once its cutoff is inside the lead window" do
    alert = alerts_at(guam.local(2026, 12, 3, 9)).sole

    expect(alert).to include(
      company_id: company.id, company_name: "Coral Reef Cleaning", source_kind: "calendar_source", source_name: "AIRE time tracking",
      state: "needs_pay_run", start_date: "2026-11-16", end_date: "2026-11-30", pay_date: "2026-12-15",
      pay_period_id: nil, lead_days: 5, publish_blocker: nil, schedule_blocker: nil, dates_provisional: true
    )
    expect(Time.iso8601(alert[:cutoff_at])).to eq(cutoff)
    expect(Time.iso8601(alert[:warn_from])).to eq(cutoff - 5.days)
  end

  it "stays quiet before the lead window opens" do
    second_half_run

    expect(alerts_at(guam.local(2026, 12, 2, 16, 59))).to be_empty
    expect(alerts_at(guam.local(2026, 12, 2, 17))).to contain_exactly(include(state: "needs_publication", dates_provisional: false))
  end

  it "warns that an existing run is not published yet" do
    run = second_half_run

    alert = alerts_at(guam.local(2026, 12, 3, 9)).sole

    expect(alert).to include(state: "needs_publication", pay_period_id: run.id, publish_blocker: nil)
    expect(Time.iso8601(alert[:cutoff_at])).to eq(cutoff)
  end

  it "explains why a run cannot be published yet" do
    second_half_run
    workweek.update_columns(confirmation_status: "needs_confirmation")

    expect(alerts_at(guam.local(2026, 12, 3, 9)).sole).to include(
      state: "needs_publication", publish_blocker: "Confirm the legal overtime workweek before publishing this period"
    )
  end

  it "has no warning once AIRE confirms the published cutoff" do
    publish!(second_half_run, delivery: "delivered")

    expect(alerts_at(guam.local(2026, 12, 3, 9))).to be_empty
    expect(alerts_at(guam.local(2026, 12, 8, 9))).to be_empty
  end

  # Review item 1: any local publication row used to count as ready.
  describe "a publication AIRE has not confirmed" do
    it "keeps a rejected first publication visible before and after the cutoff" do
      publish!(second_half_run, delivery: "rejected")

      expect(alerts_at(guam.local(2026, 12, 3, 9)).sole).to include(
        state: "publication_failed", publication_error: "The pay date does not match AIRE's payroll calendar"
      )
      expect(alerts_at(guam.local(2026, 12, 8, 9)).sole).to include(
        state: "cutoff_missed", publication_error: "The pay date does not match AIRE's payroll calendar"
      )
    end

    it "shows a cutoff still being delivered or retried as waiting for AIRE" do
      publish!(second_half_run, delivery: "pending")
      expect(alerts_at(guam.local(2026, 12, 3, 9)).sole).to include(state: "publication_pending")

      AirePayrollCalendarPublication.delete_all
      AirePayrollCalendarPeriod.delete_all
      publish!(company.pay_periods.find_by!(start_date: Date.new(2026, 11, 16)), delivery: "retrying")
      expect(alerts_at(guam.local(2026, 12, 3, 9)).sole).to include(state: "publication_pending")
    end
  end

  # Round 3 item 1: delivery status is reported apart from cutoff timing.
  describe "after a missed cutoff" do
    it "asks for a delivery retry when AIRE may have the cutoff (lost response)" do
      publish!(second_half_run, delivery: "unconfirmed")

      expect(alerts_at(guam.local(2026, 12, 3, 9)).sole).to include(state: "publication_pending", publication_status: "unconfirmed")
      expect(alerts_at(guam.local(2026, 12, 8, 9)).sole).to include(
        state: "cutoff_missed", publication_status: "unconfirmed", recovery: "retry_delivery",
        publication_error: "Net::ReadTimeout with #<TCPSocket:(closed)>"
      )
    end

    it "asks for a delivery retry while a retry is still scheduled" do
      publish!(second_half_run, delivery: "retrying")

      expect(alerts_at(guam.local(2026, 12, 8, 9)).sole).to include(recovery: "retry_delivery", publication_status: "pending")
    end

    it "gives the manual-lock recovery, with AIRE's reason, only when the period is known unpublished" do
      publish!(second_half_run, delivery: "rejected")
      expect(alerts_at(guam.local(2026, 12, 8, 9)).sole).to include(
        recovery: "lock_without_published_period", publication_status: "rejected",
        publication_error: "The pay date does not match AIRE's payroll calendar"
      )

      AirePayrollCalendarPublication.delete_all
      AirePayrollCalendarPeriod.delete_all
      expect(alerts_at(guam.local(2026, 12, 8, 9)).sole).to include(recovery: "lock_without_published_period", publication_status: "none")
    end
  end

  # Round 3 item 5: an ended payday exception can't produce a valid run.
  it "asks to fix the pay schedule when its payday exception has ended" do
    client = create(:company, organization: org, pay_frequency: "semimonthly", name: "Atoll Bakery")
    create(:time_tracking_source, company: client, source_type: "aire_services", cutoff_enforcement_starts_on: Date.new(2026, 10, 16))
    schedule = confirmed_schedule(client, pay_date_rule: "days_after_period_end", pay_date_offset_days: 31,
      payday_exception_reason: "Client pays a month in arrears until December", payday_exception_ends_on: Date.new(2026, 11, 30),
      time_tracking_cutoff_rule: "before_pay_date", time_tracking_cutoff_days: 5)
    [ [ Date.new(2026, 11, 1), Date.new(2026, 11, 15), Date.new(2026, 12, 16) ], [ Date.new(2026, 11, 16), Date.new(2026, 11, 30), Date.new(2026, 12, 31) ] ].each do |start_date, end_date, pay_date|
      create(:pay_period, company: client, company_pay_schedule: schedule, start_date: start_date, end_date: end_date, pay_date: pay_date,
        status: "committed", committed_at: Time.current)
    end

    alert = alerts_at(guam.local(2026, 12, 13, 9), [ client ]).sole
    expect(alert).to include(state: "needs_schedule_fix", start_date: "2026-12-01", create_blocked: true, dates_provisional: true,
      schedule_blocker: "This pay schedule's payday exception ended on November 30, 2026, so it can't set this period's payday. " \
        "Update the pay schedule, then create the pay run.")
    expect(alert[:pay_date]).not_to eq("2027-01-15")
  end

  # Round 5: same-date regular drafts are allowed, so any of them can be the
  # period's ready run.
  describe "more than one regular run for the period" do
    let!(:older) { second_half_run }
    let!(:newer) { second_half_run }

    it "is ready when any run's cutoff is confirmed, even the newer one" do
      publish!(newer, delivery: "delivered")

      expect(alerts_at(guam.local(2026, 12, 3, 9))).to be_empty
      expect(alerts_at(guam.local(2026, 12, 8, 9))).to be_empty
    end

    # Round 6 item 3: a refused newer run must not hide an older delivery
    # that may have reached AIRE.
    it "points to retrying delivery when any run's cutoff may have reached AIRE" do
      publish!(older, delivery: "unconfirmed")
      publish!(newer, delivery: "rejected")

      expect(alerts_at(guam.local(2026, 12, 3, 9)).sole).to include(state: "publication_pending", pay_period_id: older.id)
      expect(alerts_at(guam.local(2026, 12, 8, 9)).sole).to include(
        state: "cutoff_missed", pay_period_id: older.id, recovery: "retry_delivery", publication_status: "unconfirmed"
      )
    end

    it "gives manual-lock advice only when every run is unpublished or refused" do
      publish!(newer, delivery: "rejected")

      expect(alerts_at(guam.local(2026, 12, 8, 9)).sole).to include(pay_period_id: newer.id, recovery: "lock_without_published_period")
    end

    it "warns about the run with an unconfirmed publication, else the newest" do
      expect(alerts_at(guam.local(2026, 12, 3, 9)).sole).to include(state: "needs_publication", pay_period_id: newer.id)

      publish!(older, delivery: "rejected")
      expect(alerts_at(guam.local(2026, 12, 3, 9)).sole).to include(state: "publication_failed", pay_period_id: older.id)
    end
  end

  # Round 4 item 3: retired history is never the period's run.
  it "ignores a retired history run for the period" do
    retire!(second_half_run)

    expect(alerts_at(guam.local(2026, 12, 3, 9)).sole).to include(state: "needs_pay_run", pay_period_id: nil)
  end

  # Round 4 item 6: the prerequisite comes from the server with the same
  # pay-date-year rule PayPeriod validates.
  describe "recorded prior-provider history" do
    def record_history!(year:, bound:)
      batch = HistoricalImportBatch.create!(company: company, created_by: owner, applied_by: owner, applied_at: Time.current,
        status: "applied", source_system: "prior_provider", source_label: "Previous Payroll Provider",
        bundle_digest: SecureRandom.hex(32), importer_version: PriorProviderHistory::SourceAdapter::VERSION)
      PriorProviderHistoryOnboarding.create!(company: company, historical_import_batch: batch, created_by: owner, tax_year: year,
        takeover_on: Date.new(year, 1, 21), preview_digest: SecureRandom.hex(32), requires_admin_activation: bound,
        idempotency_key: "history-#{year}-#{SecureRandom.hex(6)}", evidence: { "payload" => {}, "source_run_ids" => [] })
    end

    it "asks to turn on year-to-date before creating the pay run" do
      record_history!(year: 2026, bound: false)

      expect(alerts_at(guam.local(2026, 12, 3, 9)).sole[:create_prerequisite]).to eq(
        message: "Turn on year-to-date for the recorded previous-provider history before creating this pay run.",
        link_label: "Turn on YTD", path: "/companies/#{company.id}/prior-provider-history"
      )
    end

    it "doesn't block a pay date before bound history's tax year" do
      record_history!(year: 2027, bound: true)

      expect(alerts_at(guam.local(2026, 12, 3, 9)).sole[:create_prerequisite]).to be_nil
    end
  end

  # CodeRabbit: weekly schedules saved without an anchor date.
  it "derives weekly periods from the start weekday when the schedule has no anchor date" do
    client = demo_company_for(org, "weekly-no-anchor")
    enable_phone_clock!(client)
    confirmed_schedule(client, frequency: "weekly", period_rule: "weekly", period_start_weekday: 0, period_anchor_date: nil,
      pay_date_rule: "days_after_period_end", pay_date_offset_days: 7, time_tracking_cutoff_rule: "before_pay_date", time_tracking_cutoff_days: 2)

    expect(alerts_at(guam.local(2026, 12, 13, 9), [ client ]).sole).to include(state: "needs_pay_run", start_date: "2026-12-06", end_date: "2026-12-12")
  end

  # CodeRabbit: a custom calendar source follows the schedule's timezone.
  it "prices a custom calendar source's cutoff in the schedule's timezone" do
    client = create(:company, organization: org, pay_frequency: "semimonthly", name: "Kona Coffee")
    create(:time_tracking_source, company: client, source_type: "custom", remote_source_identifier: "kona_time",
      expected_source_instance_id: SecureRandom.uuid, source_protocol: "shimizu_time_payroll", source_protocol_version: "1.0",
      identity_verified_at: Time.current, source_capabilities: %w[time_summary_v1 payroll_calendar_v2])
    schedule = confirmed_schedule(client, pay_date_rule: "days_after_period_end", pay_date_offset_days: 7, timezone: "Pacific/Honolulu",
      time_tracking_cutoff_rule: "before_pay_date", time_tracking_cutoff_days: 5)
    create(:pay_period, company: client, company_pay_schedule: schedule, start_date: Date.new(2026, 11, 16), end_date: Date.new(2026, 11, 30),
      pay_date: Date.new(2026, 12, 7), status: "committed", committed_at: Time.current)

    alert = alerts_at(guam.local(2026, 12, 14, 9), [ client ]).sole
    expect(alert).to include(source_kind: "calendar_source", state: "needs_pay_run", start_date: "2026-12-01")
    expect(Time.iso8601(alert[:cutoff_at])).to eq(Time.find_zone!("Pacific/Honolulu").local(2026, 12, 17, 17))
  end

  it "reports a missed cutoff, with or without a run, until payday" do
    expect(alerts_at(guam.local(2026, 12, 7, 17)).sole).to include(state: "cutoff_missed", pay_period_id: nil)

    run = second_half_run
    expect(alerts_at(guam.local(2026, 12, 8, 9)).sole).to include(state: "cutoff_missed", pay_period_id: run.id)
    expect(alerts_at(guam.local(2026, 12, 15, 9)).sole).to include(state: "cutoff_missed")
    expect(alerts_at(guam.local(2026, 12, 16, 9))).to be_empty
  end

  it "clears a missed cutoff once the recovery is imported or the run is committed" do
    run = second_half_run
    create(:time_tracking_import, :finalized_aire_batch, pay_period: run, time_tracking_source: source)
    expect(alerts_at(guam.local(2026, 12, 8, 9))).to be_empty

    TimeTrackingImport.delete_all
    run.update_columns(status: "committed", committed_at: Time.current)
    expect(alerts_at(guam.local(2026, 12, 8, 9))).to be_empty
  end

  it "uses an admin lock time from the run's contract" do
    run = second_half_run
    travel_to(guam.local(2026, 11, 20, 9))
    contract = source.connector.calendar_contract(run)
    allow(contract).to receive(:payload).and_return(contract.payload.merge("cutoff_at" => guam.local(2026, 12, 10, 12).iso8601))
    allow_any_instance_of(TimeTracking::Connector).to receive(:calendar_contract).and_wrap_original do |original, pay_period|
      pay_period.id == run.id ? contract : original.call(pay_period)
    end

    expect(alerts_at(guam.local(2026, 12, 4, 13))).to be_empty
    expect(Time.iso8601(alerts_at(guam.local(2026, 12, 5, 13)).sole[:cutoff_at])).to eq(guam.local(2026, 12, 10, 12))
  end

  # Review item 2: an 8-period cap and an early exit on period order.
  describe "every cycle in the bounded range" do
    it "reaches a weekly period past the eighth cycle of the lookback" do
      client = demo_company_for(org, "weekly-readiness")
      enable_phone_clock!(client)
      confirmed_schedule(client, frequency: "weekly", period_rule: "weekly", period_start_weekday: 0,
        period_anchor_date: Date.new(2026, 1, 4), pay_date_rule: "days_after_period_end", pay_date_offset_days: 7,
        time_tracking_cutoff_rule: "before_pay_date", time_tracking_cutoff_days: 2)

      alert = alerts_at(guam.local(2026, 12, 13, 9), [ client ]).sole
      # Saturday Dec 19 moves to Friday Dec 18; two days before is Dec 16.
      expect(alert).to include(source_kind: "native_timekeeping", state: "needs_pay_run", start_date: "2026-12-06", end_date: "2026-12-12",
        pay_date: "2026-12-18")
      expect(Time.iso8601(alert[:cutoff_at])).to eq(guam.local(2026, 12, 16, 17))
    end

    it "finds an earlier cutoff that follows a period with a long payday exception" do
      client = create(:company, organization: org, pay_frequency: "semimonthly", name: "Atoll Bakery")
      create(:time_tracking_source, company: client, source_type: "aire_services", cutoff_enforcement_starts_on: Date.new(2026, 10, 16))
      long = confirmed_schedule(client, pay_date_rule: "days_after_period_end", pay_date_offset_days: 31,
        payday_exception_reason: "Client pays a month in arrears until December", ends_on: Date.new(2026, 11, 30),
        time_tracking_cutoff_rule: "before_pay_date", time_tracking_cutoff_days: 7)
      confirmed_schedule(client, pay_date_rule: "days_after_period_end", pay_date_offset_days: 7, effective_on: Date.new(2026, 12, 1),
        time_tracking_cutoff_rule: "before_pay_date", time_tracking_cutoff_days: 5)
      [ [ Date.new(2026, 10, 16), Date.new(2026, 10, 31), Date.new(2026, 12, 1) ], [ Date.new(2026, 11, 1), Date.new(2026, 11, 15), Date.new(2026, 12, 16) ] ].each do |start_date, end_date, pay_date|
        create(:pay_period, company: client, company_pay_schedule: long, start_date: start_date, end_date: end_date, pay_date: pay_date,
          status: "committed", committed_at: Time.current)
      end

      alerts = alerts_at(guam.local(2026, 12, 13, 9), [ client ])
      expect(alerts.map { |alert| [ alert[:state], alert[:start_date] ] }).to eq([ [ "needs_pay_run", "2026-12-01" ] ])
      expect(Time.iso8601(alerts.sole[:cutoff_at])).to eq(guam.local(2026, 12, 17, 17))
    end
  end

  # Review item 3: readiness used an off-schedule adjacent payday AIRE rejects.
  it "estimates from the scheduled previous payday and reports an off-schedule adjacent payday" do
    client = connected_client("Lagoon Laundry")
    client.pay_periods.find_by!(start_date: Date.new(2026, 11, 1)).update_columns(pay_date: Date.new(2026, 12, 4))

    alert = alerts_at(guam.local(2026, 12, 3, 9), [ client ]).sole
    expect(alert).to include(state: "needs_pay_run", dates_provisional: true,
      schedule_blocker: "The previous regular payday must use the fixed scheduled date.")
    expect(Time.iso8601(alert[:cutoff_at])).to eq(cutoff)
  end

  it "estimates the cutoff from the schedule when the previous run isn't in Payroll yet" do
    first_half.update_columns(correction_status: "voided")

    alert = alerts_at(guam.local(2026, 12, 3, 9)).sole
    expect(alert).to include(state: "needs_pay_run", dates_provisional: true, schedule_blocker: nil)
    expect(Time.iso8601(alert[:cutoff_at])).to eq(cutoff)
  end

  context "when the AIRE lock rollout starts after the period" do
    it "skips periods that lock manually" do
      client = create(:company, organization: org, pay_frequency: "semimonthly")
      create(:time_tracking_source, company: client, source_type: "aire_services", cutoff_enforcement_starts_on: Date.new(2026, 12, 1))
      confirmed_schedule(client, pay_date_rule: "semimonthly_15th_and_month_end",
        time_tracking_cutoff_rule: "after_previous_regular_payday", time_tracking_cutoff_days: 7)

      expect(alerts_at(guam.local(2026, 12, 8, 9), [ client ])).to be_empty
    end
  end

  context "with native timekeeping and no external source" do
    let(:native) do
      demo_company_for(org, "native-readiness").tap do |client|
        enable_phone_clock!(client)
        client_schedule = confirmed_schedule(client, pay_date_rule: "semimonthly_15th_and_month_end",
          time_tracking_cutoff_rule: "after_previous_regular_payday", time_tracking_cutoff_days: 7)
        create(:pay_period, company: client, company_pay_schedule: client_schedule, start_date: Date.new(2026, 11, 1),
          end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 30), status: "committed", committed_at: Time.current)
      end
    end

    def native_run
      create(:pay_period, company: native, company_pay_schedule: native.company_pay_schedules.sole, start_date: Date.new(2026, 11, 16),
        end_date: Date.new(2026, 11, 30), pay_date: Date.new(2026, 12, 15))
    end

    it "warns until the pay period exists, using the schedule's cutoff" do
      alert = alerts_at(guam.local(2026, 12, 3, 9), [ native ]).sole
      expect(alert).to include(source_kind: "native_timekeeping", source_name: "Timekeeping", state: "needs_pay_run", pay_period_id: nil)
      expect(Time.iso8601(alert[:cutoff_at])).to eq(cutoff)

      native_run
      expect(alerts_at(guam.local(2026, 12, 3, 9), [ native ])).to be_empty
    end

    it "reports a missed cutoff only while the pay period is still missing" do
      expect(alerts_at(guam.local(2026, 12, 8, 9), [ native ]).sole).to include(source_kind: "native_timekeeping", state: "cutoff_missed")

      native_run
      expect(alerts_at(guam.local(2026, 12, 8, 9), [ native ])).to be_empty
    end
  end

  it "prefers an external time source over native timekeeping" do
    allow(ModuleSwitch).to receive(:enabled_company_ids).and_return([ company.id ])

    expect(alerts_at(guam.local(2026, 12, 3, 9)).sole).to include(source_kind: "calendar_source")
  end

  it "ignores companies with neither a calendar source nor native timekeeping" do
    source.update_columns(active: false)
    expect(alerts_at(guam.local(2026, 12, 3, 9))).to be_empty

    source.update_columns(active: true, source_type: "custom", remote_source_identifier: nil)
    expect(alerts_at(guam.local(2026, 12, 3, 9))).to be_empty

    expect(alerts_at(guam.local(2026, 12, 3, 9), [ create(:company, organization: org) ])).to be_empty
  end

  it "waits for a confirmed schedule and approved history" do
    schedule.update_columns(confirmation_status: "needs_confirmation")
    expect(alerts_at(guam.local(2026, 12, 3, 9))).to be_empty

    schedule.update_columns(confirmation_status: "confirmed")
    source.update_columns(historical_reconciliation_required: true)
    expect(alerts_at(guam.local(2026, 12, 3, 9))).to be_empty
  end

  it "orders missed cutoffs first across companies" do
    late = connected_client("Atoll Bakery")
    second_half_run(late)
    run = second_half_run
    publish!(run, delivery: "rejected")

    alerts = alerts_at(guam.local(2026, 12, 8, 9), [ late, company ])
    expect(alerts.map { |alert| [ alert[:company_name], alert[:state] ] }).to eq([ [ "Atoll Bakery", "cutoff_missed" ], [ "Coral Reef Cleaning", "cutoff_missed" ] ])
  end

  # Review item 5: per-client queries made the Inbox grow with every client.
  describe "query count" do
    def queries_for(companies)
      count = 0
      counter = lambda do |_name, _start, _finish, _id, payload|
        next if payload[:cached] || %w[SCHEMA TRANSACTION].include?(payload[:name])
        next if payload[:sql].match?(/\A\s*(SET|RESET|SAVEPOINT|RELEASE|BEGIN|COMMIT|ROLLBACK|SHOW|SELECT set_config)/i)

        count += 1
      end
      ActiveRecord::Base.uncached do
        ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { described_class.for_companies(companies) }
      end
      count
    end

    # Ready: Nov 16-30 is published and confirmed; Dec 1-15 locks Dec 22.
    def ready_client(name)
      connected_client(name).tap { |client| publish!(second_half_run(client), delivery: "delivered") }
    end

    it "stays flat as ready clients are added" do
      one = [ ready_client("Ready 1") ]
      five = one + (2..5).map { |n| ready_client("Ready #{n}") }
      travel_to(guam.local(2026, 12, 3, 9))
      described_class.for_companies(one.map(&:reload))

      expect(queries_for(five.map(&:reload))).to eq(queries_for(one.map(&:reload)))
    end

    # Round 3 item 4: on Dec 1 every client's Nov 16-30 cutoff (Dec 7) is
    # close to, but outside, the lead window.
    it "stays flat as clients approach the lead window without a warning due" do
      one = [ connected_client("Soon 1") ]
      five = one + (2..5).map { |n| connected_client("Soon #{n}") }
      travel_to(guam.local(2026, 12, 1, 9))
      expect(described_class.for_companies(five.map(&:reload))).to be_empty

      expect(queries_for(five.map(&:reload))).to eq(queries_for(one.map(&:reload)))
    end

    # Round 4 item 7: a Sunday payday made every client an exact-read
    # candidate. Nov 16-30 pays Sun Dec 6, so its cutoff (three days before)
    # is Dec 1 at the earliest; on Nov 25 it is outside the window.
    it "stays flat for weekend paydays without a warning due" do
      weekend_client = lambda do |name|
        create(:company, organization: org, pay_frequency: "semimonthly", name: name).tap do |client|
          create(:time_tracking_source, company: client, source_type: "aire_services", cutoff_enforcement_starts_on: Date.new(2026, 10, 16))
          confirmed_schedule(client, pay_date_rule: "days_after_period_end", pay_date_offset_days: 6,
            time_tracking_cutoff_rule: "before_pay_date", time_tracking_cutoff_days: 3)
        end
      end
      one = [ weekend_client.call("Weekend 1") ]
      five = one + (2..5).map { |n| weekend_client.call("Weekend #{n}") }
      travel_to(guam.local(2026, 11, 25, 9))
      expect(described_class.for_companies(five.map(&:reload))).to be_empty

      expect(queries_for(five.map(&:reload))).to eq(queries_for(one.map(&:reload)))
    end

    it "adds only a bounded number of queries for each warning shown" do
      one = [ connected_client("Warn 1") ]
      three = one + [ connected_client("Warn 2"), connected_client("Warn 3") ]
      travel_to(guam.local(2026, 12, 3, 9))
      base = queries_for(one.map(&:reload))
      expect(described_class.for_companies(three.map(&:reload)).size).to eq(3)

      expect(queries_for(three.map(&:reload)) - base).to be <= 2 * 15
    end
  end
end
