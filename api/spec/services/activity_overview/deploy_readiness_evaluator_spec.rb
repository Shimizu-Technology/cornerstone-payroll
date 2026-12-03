# frozen_string_literal: true

require "rails_helper"

RSpec.describe ActivityOverview::DeployReadinessEvaluator do
  def evaluate(overrides = {})
    defaults = {
      now: Time.zone.parse("2026-11-30 22:30:00 +1000"), # 10:30 PM Guam (quiet hours)
      active_users_15m: [],
      active_users_30m: [],
      last_other_activity_at: Time.zone.parse("2026-11-30 21:45:00 +1000"),
      presence_coverage_known: true,
      only_current_user_active: false,
      in_flight_pay_runs: [],
      queue_available: true,
      running_jobs_count: 0,
      queued_jobs_count: 0,
      blocked_jobs_count: 0,
      active_check_prints: [],
      active_work_hour_imports_count: 0,
      processing_timecards_count: 0,
      recent_pending_submissions_count: 0,
      aire_sources: [],
      counts: {
        active_users_5m: 0,
        active_users_15m: 0,
        active_users_60m: 0,
        other_active_users_15m: 0,
        open_pay_runs: 0,
        in_flight_pay_runs: 0,
        running_jobs: 0,
        queued_jobs: 0,
        blocked_jobs: 0,
        failed_jobs_24h: 0,
        active_check_prints: 0,
        pending_reviews: 0
      },
      excluded_current_user: true
    }
    described_class.new(**defaults.merge(overrides)).call
  end

  it "returns safe when quiet, presence is observed, no in-flight runs, no jobs, and AIRE is in quiet hours" do
    verdict = evaluate(
      aire_sources: [ { id: 1, company_id: 1, name: "AIRE Field", last_synced_at: 2.hours.ago } ]
    )

    expect(verdict[:status]).to eq("safe")
    expect(verdict[:safe_to_deploy]).to be(true)
    expect(verdict[:presence_coverage_known]).to be(true)
    expect(verdict[:queue_available]).to be(true)
    expect(verdict[:headline]).to eq("Looks quiet")
    expect(verdict[:summary]).to include("no one active for 45 minutes")
    expect(verdict[:summary]).to include("no runs mid-calculation")
    expect(verdict[:summary]).to include("no jobs running")
    expect(verdict[:aire][:connected]).to be(true)
    expect(verdict[:aire][:in_quiet_hours]).to be(true)
  end

  it "returns not_safe with plain reasons when people, pay runs, and jobs are active" do
    verdict = evaluate(
      active_users_15m: [ { id: 10 }, { id: 11 } ],
      in_flight_pay_runs: [
        { company_name: "Acme Bakery", short_period_label: "Nov 16–29", status: "calculated" }
      ],
      running_jobs_count: 1
    )

    expect(verdict[:status]).to eq("not_safe")
    expect(verdict[:safe_to_deploy]).to be(false)
    expect(verdict[:headline]).to eq("Not yet")
    expect(verdict[:blocking_reasons]).to eq([
      "2 people active in the last 15 minutes",
      "Acme Bakery Nov 16–29 is calculated (not committed)",
      "1 background job running"
    ])
    expect(verdict[:summary]).to eq(
      "Not yet: 2 people active in the last 15 minutes; Acme Bakery Nov 16–29 is calculated (not committed); 1 background job running."
    )
  end

  it "forces not_safe when another user is active within 15 minutes even with zero visible pay runs" do
    verdict = evaluate(
      active_users_15m_count: 1,
      in_flight_pay_runs: [],
      in_flight_pay_runs_count: 0
    )

    expect(verdict[:status]).to eq("not_safe")
    expect(verdict[:safe_to_deploy]).to be(false)
    expect(verdict[:blocking_reasons]).to eq([ "1 person active in the last 15 minutes" ])
  end

  it "forces not_safe when uncapped blocking pay run count exceeds displayed examples" do
    verdict = evaluate(
      in_flight_pay_runs: [
        { company_name: "Acme Bakery", short_period_label: "Nov 16–29", status: "approved" }
      ],
      in_flight_pay_runs_count: 4
    )

    expect(verdict[:status]).to eq("not_safe")
    expect(verdict[:safe_to_deploy]).to be(false)
    expect(verdict[:blocking_reasons]).to include(
      "Acme Bakery Nov 16–29 is approved (not committed)",
      "3 more uncommitted pay runs in progress"
    )
  end

  it "forces not_safe when the background job queue could not be checked" do
    verdict = evaluate(
      queue_available: false,
      running_jobs_count: 0,
      queued_jobs_count: 0
    )

    expect(verdict[:status]).to eq("not_safe")
    expect(verdict[:safe_to_deploy]).to be(false)
    expect(verdict[:queue_available]).to be(false)
    expect(verdict[:blocking_reasons]).to include("Background job queue could not be checked")
    expect(verdict[:quiet_signals]).not_to include("no jobs running")
  end

  it "forces not_safe when background jobs are waiting on a lock and omits no-jobs-running signal" do
    single = evaluate(blocked_jobs_count: 1)
    expect(single[:status]).to eq("not_safe")
    expect(single[:safe_to_deploy]).to be(false)
    expect(single[:blocking_reasons]).to include("1 background job waiting on a lock")
    expect(single[:quiet_signals]).not_to include("no jobs running")

    multiple = evaluate(blocked_jobs_count: 3)
    expect(multiple[:status]).to eq("not_safe")
    expect(multiple[:safe_to_deploy]).to be(false)
    expect(multiple[:blocking_reasons]).to include("3 background jobs waiting on a lock")
    expect(multiple[:quiet_signals]).not_to include("no jobs running")
  end

  it "returns caution rather than safe when presence coverage is unknown" do
    verdict = evaluate(
      last_other_activity_at: nil,
      presence_coverage_known: false,
      only_current_user_active: true
    )

    expect(verdict[:status]).to eq("caution")
    expect(verdict[:safe_to_deploy]).to be(false)
    expect(verdict[:presence_coverage_known]).to be(false)
    expect(verdict[:advisory_reasons]).to include(
      "User presence data is unavailable (no activity recorded yet for other users)"
    )
    expect(verdict[:quiet_signals]).not_to include("no recent user activity")
    expect(verdict[:quiet_signals]).not_to include("only you are active right now")
  end

  it "returns caution during AIRE active clock-in hours (05:00-20:00 Guam) when AIRE is connected" do
    morning_guam = Time.zone.parse("2026-11-30 09:15:00 +1000")
    verdict = evaluate(
      now: morning_guam,
      last_other_activity_at: morning_guam - 2.hours,
      aire_sources: [ { id: 1, company_id: 1, name: "AIRE Field", last_synced_at: morning_guam - 10.minutes } ]
    )

    expect(verdict[:status]).to eq("caution")
    expect(verdict[:safe_to_deploy]).to be(false)
    expect(verdict[:aire][:in_quiet_hours]).to be(false)
    expect(verdict[:advisory_reasons]).to include("AIRE clock-in hours are active (5:00 AM – 8:00 PM Guam (ChST))")
  end

  it "returns safe when only dormant open pay runs exist and explains what was ignored" do
    now = Time.zone.parse("2026-11-30 22:30:00 +1000")
    newest_dormant = now - 6.days

    verdict = evaluate(
      now: now,
      in_flight_pay_runs: [],
      in_flight_pay_runs_count: 0,
      dormant_pay_runs_count: 3,
      dormant_pay_run_companies_count: 2,
      newest_dormant_activity_at: newest_dormant
    )

    expect(verdict[:status]).to eq("safe")
    expect(verdict[:safe_to_deploy]).to be(true)
    expect(verdict[:headline]).to eq("Looks quiet")
    expect(verdict[:blocking_reasons]).to be_empty
    expect(verdict[:advisory_reasons]).to be_empty
    expect(verdict[:quiet_signals]).to include(
      "no runs mid-calculation",
      "3 dormant open runs across 2 companies ignored (newest touched 6 days ago)"
    )
    expect(verdict[:pay_run_activity]).to eq(
      active_window_minutes: 120,
      draft_window_minutes: 30,
      blocking_count: 0,
      blocking_company_count: 0,
      newest_blocking_activity_at: nil,
      dormant_count: 3,
      dormant_company_count: 2,
      newest_dormant_activity_at: newest_dormant.iso8601
    )
  end

  it "returns not_safe when a recent pay run is active and reports company count and newest activity time" do
    now = Time.zone.parse("2026-11-30 22:30:00 +1000")
    newest_active = now - 5.minutes

    verdict = evaluate(
      now: now,
      in_flight_pay_runs: [
        { company_id: 1, company_name: "Acme Bakery", short_period_label: "Nov 16–29", status: "calculated" }
      ],
      in_flight_pay_runs_count: 1,
      in_flight_pay_run_companies_count: 1,
      newest_in_flight_activity_at: newest_active,
      dormant_pay_runs_count: 2,
      dormant_pay_run_companies_count: 2,
      newest_dormant_activity_at: now - 10.days
    )

    expect(verdict[:status]).to eq("not_safe")
    expect(verdict[:safe_to_deploy]).to be(false)
    expect(verdict[:headline]).to eq("Not yet")
    expect(verdict[:blocking_reasons]).to include("Acme Bakery Nov 16–29 is calculated (not committed)")
    expect(verdict[:pay_run_activity]).to include(
      blocking_count: 1,
      blocking_company_count: 1,
      newest_blocking_activity_at: newest_active.iso8601,
      dormant_count: 2,
      dormant_company_count: 2
    )
  end

  it "returns not_safe when a background job is running even if all open pay runs are dormant" do
    now = Time.zone.parse("2026-11-30 22:30:00 +1000")

    verdict = evaluate(
      now: now,
      in_flight_pay_runs: [],
      in_flight_pay_runs_count: 0,
      dormant_pay_runs_count: 2,
      dormant_pay_run_companies_count: 1,
      newest_dormant_activity_at: now - 14.days,
      running_jobs_count: 1
    )

    expect(verdict[:status]).to eq("not_safe")
    expect(verdict[:safe_to_deploy]).to be(false)
    expect(verdict[:blocking_reasons]).to eq([ "1 background job running" ])
  end

  it "uses check-print wording when a dormant run blocks solely due to an active check print generation" do
    verdict = evaluate(
      in_flight_pay_runs: [
        {
          company_id: 1,
          company_name: "Acme Bakery",
          short_period_label: "Oct 1–14",
          status: "draft",
          recently_touched: false,
          active_check_print: true
        }
      ],
      in_flight_pay_runs_count: 1,
      active_check_prints_count: 1
    )

    expect(verdict[:status]).to eq("not_safe")
    expect(verdict[:blocking_reasons]).to include("Acme Bakery Oct 1–14 has a check print batch generating")
    expect(verdict[:blocking_reasons]).not_to include("Acme Bakery Oct 1–14 draft was edited in the last 30 minutes")
  end

  it "treats 04:59 Guam and 20:00 Guam as AIRE quiet hours and 05:00 / 19:59 as active" do
    aire = [ { id: 1, company_id: 1, name: "AIRE", last_synced_at: nil } ]

    expect(evaluate(now: Time.zone.parse("2026-11-30 04:59:00 +1000"), last_other_activity_at: nil, aire_sources: aire)[:aire][:in_quiet_hours]).to be(true)
    expect(evaluate(now: Time.zone.parse("2026-11-30 05:00:00 +1000"), last_other_activity_at: nil, aire_sources: aire)[:aire][:in_quiet_hours]).to be(false)
    expect(evaluate(now: Time.zone.parse("2026-11-30 19:59:00 +1000"), last_other_activity_at: nil, aire_sources: aire)[:aire][:in_quiet_hours]).to be(false)
    expect(evaluate(now: Time.zone.parse("2026-11-30 20:00:00 +1000"), last_other_activity_at: nil, aire_sources: aire)[:aire][:in_quiet_hours]).to be(true)
  end
end
