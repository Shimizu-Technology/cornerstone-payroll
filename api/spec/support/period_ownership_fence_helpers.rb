# frozen_string_literal: true

# Builds the external time source's fence verification exactly as the handshake
# contract documents it (docs/TIMEKEEPING_PERIOD_OWNERSHIP_FENCE.md), plus a
# demo company with the switches the fence is dark-gated behind.
module PeriodOwnershipFenceHelpers
  FENCE = Timekeeping::PeriodOwnershipFence

  def fence_demo_company(name: "Harbor Finch Fence Demo", organization: create(:organization))
    slug = "pof-#{SecureRandom.hex(4)}"
    create(:company, organization: organization, name: name, payroll_environment: "live", demo: true, subdomain_slug: slug,
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => slug })
  end

  # A demo company cannot hold a time source (that is the dark gate's point),
  # so the fixture lifts that one database guard just long enough to save the
  # source, and always puts it back, to exercise the source-bound half of the
  # handshake that graduated companies will use.
  def fence_source!(company, source_type: "aire_services")
    connection = ApplicationRecord.connection
    connection.execute("ALTER TABLE time_tracking_sources DISABLE TRIGGER time_tracking_sources_refuse_demo_company")
    begin
      TimeTrackingSource.new(company: company, name: "Fence Source #{SecureRandom.hex(3)}", source_type: source_type,
        base_url: "https://time.example.com", shared_secret: "fence-shared-secret", active: true,
        cutoff_enforcement_starts_on: Date.new(2026, 10, 1)).tap { |source| source.save!(validate: false) }
    ensure
      connection.execute("ALTER TABLE time_tracking_sources ENABLE TRIGGER time_tracking_sources_refuse_demo_company")
    end
  end

  # Rotates the source's signing secret, lifting the same demo guard as
  # fence_source! for the moment of the save.
  def rotate_fence_source_secret!(source, secret: "rotated-#{SecureRandom.hex(8)}")
    connection = ApplicationRecord.connection
    connection.execute("ALTER TABLE time_tracking_sources DISABLE TRIGGER time_tracking_sources_refuse_demo_company")
    begin
      TenantScope.with_company(source.company_id) do
        source.reload.tap { |row| row.shared_secret = secret }.save!(validate: false)
      end
    ensure
      connection.execute("ALTER TABLE time_tracking_sources ENABLE TRIGGER time_tracking_sources_refuse_demo_company")
    end
    source.reload
  end

  def enable_fence_switches!(company, actor)
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Cutoff::PARENT_KEY, actor: actor, expected_id: nil)
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Cutoff::SWITCH_KEY, actor: actor, expected_id: nil)
    end
  end

  def fence_transitions(company, actor, now: Time.current)
    FENCE::Transitions.new(company: company, authorize: ->(_locked) { actor }, now: now)
  end

  def accounted(observed = 0)
    { "observed" => observed, "accounted" => observed }
  end

  def external_fence_verification(fence, source, overrides: {}, in_flight: {}, sign: true)
    proof = {
      "contract_version" => 1,
      "direction" => "activate_native",
      "source_key" => fence.external_source_key,
      "source_connection_uuid" => source.connection_uuid,
      "native_effective_on" => fence.native_effective_on.iso8601,
      "activation_generation" => fence.activation_generation,
      "fence_nonce" => fence.fence_nonce,
      "external_writes_fenced" => true,
      "fenced_from_work_date" => fence.native_effective_on.iso8601,
      "fenced_at" => 1.minute.ago.iso8601,
      "accounted_at" => 30.seconds.ago.iso8601,
      "in_flight" => FENCE::ExternalProof::IN_FLIGHT_CATEGORIES.index_with { accounted }.merge(in_flight)
    }.merge(overrides)
    proof["checksum"] = FENCE::ExternalProof.checksum(proof)
    proof["signature"] = FENCE::ExternalProof.sign(source, proof["checksum"]) if sign
    proof
  end

  # A fence row written directly, for the writers' tests that do not exercise
  # the handshake itself.
  def force_fence!(company, actor, state:, generation: 1, effective_on: Date.new(2026, 12, 16), source: nil, **extra)
    proof = if state == "native_active"
      { external_fenced_at: 1.hour.ago, external_fence_checksum: "a" * 64, external_in_flight_accounted_at: 1.hour.ago,
        native_in_flight_accounted_at: 1.hour.ago, activated_at: 1.hour.ago }
    else
      {}
    end
    TenantScope.with_company(company.id) do
      TimekeepingPeriodOwnershipFence.create!(
        { company_id: company.id, native_effective_on: effective_on, state: state, activation_generation: generation,
          updated_by_user: actor, fence_nonce: SecureRandom.hex(16), time_tracking_source: source,
          external_source_key: source&.source_type, native_fenced_at: Time.current }.merge(proof).merge(extra)
      )
    end
  end
end
