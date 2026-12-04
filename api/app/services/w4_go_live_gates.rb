# frozen_string_literal: true

# Computed prerequisites shared by both switch writers and the signing APIs.
# Reads never create a demo ceremony or change company settings.
class W4GoLiveGates
  SELF_SERVICE = :self_service
  ASSISTED = :assisted_in_person
  DRT_REFERENCE_ENV = "W4_DRT_ANSWER_REFERENCE"

  Check = Data.define(:key, :name, :status, :detail, :code) do
    def blocking?
      status == "failed"
    end

    def as_json(*)
      { key: key, name: name, status: status, detail: detail, code: code }
    end
  end

  def self.for(company, env: ENV)
    new(company, env: env)
  end

  def self.drt_answer_recorded?(env: ENV)
    env[DRT_REFERENCE_ENV].present?
  end

  def initialize(company, env:)
    @company = company
    @env = env
  end

  def checks_for(mode)
    case mode
    when SELF_SERVICE then common_checks + [ ceremony_check(mode), mfa_check ]
    when ASSISTED then common_checks + [ ceremony_check(mode), lock_in_check, proxy_check ]
    else raise ArgumentError, "Unknown W-4 signing mode"
    end
  end

  def ready?(mode)
    first_failure(mode).nil?
  end

  def first_failure(mode)
    checks_for(mode).find(&:blocking?)
  end

  def require_ready!(mode)
    failure = first_failure(mode)
    return unless failure

    raise W4EmployeeEntries::Error.new(failure.code, failure.detail, status: :forbidden)
  end

  def as_json(*)
    [ SELF_SERVICE, ASSISTED ].index_with { |mode| checks_for(mode).map(&:as_json) }
  end

  def ceremony_for(mode, create_demo_draft: false, edition: nil)
    W4CeremonyVersion.resolve_for(
      company: @company,
      kind: ceremony_kind_for(mode),
      create_demo_draft: create_demo_draft,
      edition: edition
    )
  end

  private

  def ceremony_kind_for(mode)
    case mode
    when SELF_SERVICE then "self_service"
    when ASSISTED then "assisted_in_person"
    else raise ArgumentError, "Unknown W-4 signing mode"
    end
  end

  def common_checks
    @common_checks ||= [
      check("w4_digital", "Digital W-4 is on", ModuleSwitch.on?(@company, W4PaperEntryService::KEY),
        "module_switched_off", "Turn on Digital W-4 for this company in Modules.", "Digital W-4 is on for this company."),
      drt_check
    ]
  end

  def drt_check
    demo = @company.demo?
    check("drt_answer", "Guam DRT answer", demo || self.class.drt_answer_recorded?(env: @env), "w4_drt_answer_missing",
      "Record the Guam DRT answer on Form W-4, the exempt date, and agency letters before enabling electronic signing.",
      demo ? "Demo approval for synthetic workers. Guam DRT confirmation is required for real companies." :
        "The API has a reference to the Guam DRT answer.")
  end

  def ceremony_check(mode)
    kind = ceremony_kind_for(mode)
    key = mode == SELF_SERVICE ? "counsel_text" : "counsel_assisted_text"
    label = mode == SELF_SERVICE ? "Self-service signing text (counsel item 12a)" : "Assisted signing text (counsel item 12b)"
    date = PayrollBusinessClock.today
    readiness = W4CeremonyVersion.readiness_for(company: @company, kind: kind, date: date)
    if readiness.status == :no_edition
      return check(key, label, false, "w4_ceremony_unavailable",
        "No final Form W-4 edition is available for #{date.year}. Electronic signing is unavailable until Payroll adds a final edition.", nil)
    end

    detail = if readiness.status == :approved
      "Counsel-approved version #{readiness.version} is available."
    else
      "Demo approval uses draft #{readiness.version} for synthetic workers only."
    end
    check(key, label, readiness.ready, "w4_ceremony_unavailable",
      "Load counsel-approved signing text for this company and an available Form W-4 edition.", detail)
  end

  def mfa_check
    check("w4_mfa", "Two-step sign-in for self-service W-4", MfaPolicy.enabled?(env: @env), "w4_mfa_not_enforced",
      "Online W-4 signing requires two-step sign-in. Enable REQUIRE_MFA on both services.",
      "This API requires two-step sign-in. Signing also requires a recent second factor.")
  end

  def lock_in_check
    check("lock_in_guard", "Pre-sign withholding lock-in guard",
      W4LockInGuard.respond_to?(:check!) && EmployeeWithholdingLetter.table_exists?, "w4_lock_in_guard_unavailable",
      "Deploy the W4-5 signing guard and withholding letter schema before enabling assisted signing.",
      "The deployed W4-5 guard checks withholding decreases before signing.")
  end

  def proxy_check
    check("assisted_proxy", "Assisted signing proxy secret", AssistedW4ProxyIp.configured?, "w4_assisted_proxy_unavailable",
      "Configure the assisted signing proxy secret on the Payroll API and staff site.",
      "Payroll API secret is configured. The production launch also verifies the staff site's signed request.")
  end

  def check(key, name, passed, code, failure_detail, success_detail)
    Check.new(key: key, name: name, status: passed ? "passed" : "failed",
      detail: passed ? success_detail : failure_detail, code: code)
  end
end
