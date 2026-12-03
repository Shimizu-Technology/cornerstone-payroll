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

  def ceremony_for(mode, create_demo_draft: false)
    candidate = ceremony_candidate(mode, create_demo_draft: create_demo_draft)
    candidate if usable_ceremony?(candidate)
  end

  private

  def ceremony_candidate(mode, create_demo_draft: false)
    scope = W4CeremonyVersion.where(company_id: @company.id).for_kind(mode.to_s)
    approved = scope.where(status: "approved", approved_at: ..Time.current).order(approved_at: :desc, id: :desc).first
    return approved if approved
    return unless @company.demo?

    service = signing_service(mode)
    unless create_demo_draft
      return scope.find_by(version: service::DRAFT_VERSION, status: "draft")
    end

    scope.find_or_create_by!(version: service::DRAFT_VERSION, status: "draft") do |draft|
      draft.text = service::DRAFT_TEXT
    end
  end

  def signing_service(mode)
    mode == SELF_SERVICE ? W4EmployeeSigning : W4AssistedSigning
  end

  def usable_ceremony?(candidate)
    candidate && (candidate.status == "draft" || candidate.approval_reference.present?) && valid_ceremony_text?(candidate.text)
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
    service = signing_service(mode)
    key = mode == SELF_SERVICE ? "counsel_text" : "counsel_assisted_text"
    label = mode == SELF_SERVICE ? "Self-service signing text (counsel item 12a)" : "Assisted signing text (counsel item 12b)"
    version = ceremony_candidate(mode)
    # The built-in draft is created under the company lock on first use.
    demo_draft = @company.demo? && version.nil? && valid_ceremony_text?(service::DRAFT_TEXT)
    detail = if version&.status == "approved"
      "Counsel-approved version #{version.version} is available."
    else
      "Demo approval uses draft #{service::DRAFT_VERSION} for synthetic workers only."
    end
    check(key, label, usable_ceremony?(version) || demo_draft, "w4_ceremony_unavailable",
      "Load counsel-approved signing text for this company and an available Form W-4 edition.", detail)
  end

  def valid_ceremony_text?(text)
    jurat, notice = text.to_s.split(/\n\s*\n/, 2)
    notice.present? && W4FormEdition.offered_on.any? { |edition| edition.jurat == jurat }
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
