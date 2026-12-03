# frozen_string_literal: true

class W4CeremonyVersion < ApplicationRecord
  CEREMONY_KINDS = %w[self_service assisted_in_person].freeze
  DEMO_DRAFT_LABEL = "DEMO — draft wording, not counsel-approved"
  DEMO_DRAFT_REVISION = "v1"
  DEFAULT_DRAFT_NOTICE = "When you select Sign W-4, you are making the declaration above. Your electronic signature counts the same as signing the paper form. You can still give your employer a paper Form W-4 instead."
  LEGACY_2026_BUILTIN_VERSIONS = {
    "self_service" => "self-service-2026-12-draft",
    "assisted_in_person" => "assisted-in-person-2026-12-draft"
  }.freeze

  Readiness = Data.define(:ready, :status, :version, :ceremony)

  belongs_to :company

  scope :for_kind, ->(kind) { where(ceremony_kind: kind) }

  validates :version, :text, presence: true
  validates :version, uniqueness: { scope: :company_id }
  validates :ceremony_kind, inclusion: { in: CEREMONY_KINDS }
  validates :status, inclusion: { in: %w[draft approved] }
  validates :approved_at, :approval_reference, presence: true, if: -> { status == "approved" }
  validates :approved_at, :approval_reference, absence: true, if: -> { status == "draft" }
  before_validation :digest_text, on: :create

  def self.current_offered_edition(date: PayrollBusinessClock.today)
    offered = W4FormEdition.offered_on(date)
    offered.find { |edition| edition.year == date.to_date.year } || offered.first
  end

  def self.valid_text?(text, date: PayrollBusinessClock.today)
    jurat, notice = text.to_s.split(/\n\s*\n/, 2)
    notice.present? && W4FormEdition.offered_on(date).any? { |edition| edition.jurat == jurat }
  end

  def self.demo_draft_version(kind:, edition_year:, revision: DEMO_DRAFT_REVISION)
    "#{kind.to_s.tr('_', '-')}-#{Integer(edition_year)}-demo-draft-#{revision}"
  end

  def self.builtin_draft_version(kind:, edition_year:, revision: DEMO_DRAFT_REVISION)
    year = Integer(edition_year)
    return LEGACY_2026_BUILTIN_VERSIONS.fetch(kind.to_s) if year == 2026 && LEGACY_2026_BUILTIN_VERSIONS.key?(kind.to_s)

    "#{kind.to_s.tr('_', '-')}-#{year}-draft-#{revision}"
  end

  def self.demo_draft_text(edition:, notice: DEFAULT_DRAFT_NOTICE)
    [ edition.jurat, "#{DEMO_DRAFT_LABEL}.", notice ].join("\n\n")
  end

  def self.builtin_draft_text(edition:, notice: DEFAULT_DRAFT_NOTICE)
    [ edition.jurat, notice ].join("\n\n")
  end

  def self.demo_ceremony_eligible?(company)
    company.present? && company.demo? && !company.practice_copy?
  end

  def self.usable?(ceremony, date: PayrollBusinessClock.today)
    return false unless ceremony
    return false unless valid_text?(ceremony.text, date: date)

    case ceremony.status
    when "draft"
      true
    when "approved"
      ceremony.approval_reference.present? && ceremony.approved_at.present? && ceremony.approved_at <= Time.current
    else
      false
    end
  end

  # Pure read-only readiness check used by W4GoLiveGates. Never creates rows
  # or changes company settings.
  def self.readiness_for(company:, kind:, date: PayrollBusinessClock.today)
    kind_str = kind.to_s
    ceremonies = where(company_id: company.id).for_kind(kind_str)
    approved = latest_approved(ceremonies)
    if approved
      is_usable = usable?(approved, date: date)
      return Readiness.new(
        ready: is_usable,
        status: is_usable ? :approved : :invalid_approved,
        version: approved.version,
        ceremony: approved
      )
    end

    unless demo_ceremony_eligible?(company)
      return Readiness.new(ready: false, status: :missing, version: nil, ceremony: nil)
    end

    existing = resolve_for(company: company, kind: kind_str, create_demo_draft: false, date: date)
    if existing
      return Readiness.new(ready: true, status: :demo_draft, version: existing.version, ceremony: existing)
    end

    edition = current_offered_edition(date: date)
    return Readiness.new(ready: false, status: :no_edition, version: nil, ceremony: nil) unless edition

    planned_version, planned_text = next_demo_draft_spec(ceremonies: ceremonies, kind: kind_str, edition: edition)
    if valid_text?(planned_text, date: date)
      Readiness.new(ready: true, status: :demo_draft_pending, version: planned_version, ceremony: nil)
    else
      Readiness.new(ready: false, status: :no_edition, version: nil, ceremony: nil)
    end
  end

  # Shared ceremony resolver for W4GoLiveGates, setup, self-service signing, and
  # assisted signing. Real companies only ever receive a valid approved ceremony.
  # Demo companies prefer an approved ceremony if one exists; otherwise they
  # resolve the current offered edition's immutable demo-labeled draft (or
  # built-in draft). Reads pass create_demo_draft: false and never write.
  def self.resolve_for(company:, kind:, create_demo_draft: false, labeled_demo: false, date: PayrollBusinessClock.today)
    kind_str = kind.to_s
    ceremonies = where(company_id: company.id).for_kind(kind_str)
    approved = latest_approved(ceremonies)
    return approved if approved && usable?(approved, date: date)
    return nil if approved || !demo_ceremony_eligible?(company)

    edition = current_offered_edition(date: date)
    return nil unless edition

    demo_version = demo_draft_version(kind: kind_str, edition_year: edition.year)
    demo_draft = ceremonies.find_by(version: demo_version, status: "draft")
    return demo_draft if demo_draft && usable?(demo_draft, date: date)

    if labeled_demo
      return nil unless create_demo_draft

      return find_or_create_draft!(
        company: company,
        kind: kind_str,
        version: demo_version,
        text: demo_draft_text(edition: edition),
        date: date
      )
    end

    builtin_version = builtin_draft_version(kind: kind_str, edition_year: edition.year)
    builtin_draft = ceremonies.find_by(version: builtin_version, status: "draft")
    return builtin_draft if builtin_draft && usable?(builtin_draft, date: date)
    return nil unless create_demo_draft

    version, text = next_demo_draft_spec(ceremonies: ceremonies, kind: kind_str, edition: edition)
    find_or_create_draft!(company: company, kind: kind_str, version: version, text: text, date: date)
  end

  def self.ensure_demo_draft!(company:, kind:, date: PayrollBusinessClock.today)
    raise ArgumentError, "Demo W-4 ceremony drafts are only for demo companies" unless demo_ceremony_eligible?(company)

    kind_str = kind.to_s
    edition = current_offered_edition(date: date)
    return [ nil, false ] unless edition

    transaction do
      locked_company = Company.lock.find(company.id)
      raise ArgumentError, "Demo W-4 ceremony drafts are only for demo companies" unless demo_ceremony_eligible?(locked_company)

      ceremonies = where(company_id: locked_company.id).for_kind(kind_str)
      approved = latest_approved(ceremonies)
      next [ approved, false ] if approved

      version = demo_draft_version(kind: kind_str, edition_year: edition.year)
      existing = ceremonies.find_by(version: version, status: "draft")
      next [ existing, false ] if existing && usable?(existing, date: date)

      created = find_or_create_draft!(
        company: locked_company,
        kind: kind_str,
        version: version,
        text: demo_draft_text(edition: edition),
        date: date
      )
      [ created, created.present? ]
    end
  end

  def self.latest_approved(ceremonies)
    ceremonies.where(status: "approved", approved_at: ..Time.current).order(approved_at: :desc, id: :desc).first
  end
  private_class_method :latest_approved

  def self.next_demo_draft_spec(ceremonies:, kind:, edition:)
    use_demo_label = ceremonies.where(status: "draft").where("version LIKE ?", "%-demo-draft-%").exists?
    if use_demo_label
      [ demo_draft_version(kind: kind, edition_year: edition.year), demo_draft_text(edition: edition) ]
    else
      [ builtin_draft_version(kind: kind, edition_year: edition.year), builtin_draft_text(edition: edition) ]
    end
  end
  private_class_method :next_demo_draft_spec

  def self.find_or_create_draft!(company:, kind:, version:, text:, date:)
    created = transaction(requires_new: true) do
      create!(
        company: company,
        ceremony_kind: kind,
        version: version,
        status: "draft",
        text: text
      )
    end
    usable?(created, date: date) ? created : nil
  rescue ActiveRecord::RecordNotUnique
    find_existing_valid_draft(company: company, kind: kind, version: version, date: date)
  rescue ActiveRecord::RecordInvalid => error
    raise unless error.record.errors.of_kind?(:version, :taken)

    find_existing_valid_draft(company: company, kind: kind, version: version, date: date)
  end
  private_class_method :find_or_create_draft!

  def self.find_existing_valid_draft(company:, kind:, version:, date:)
    existing = where(company_id: company.id).for_kind(kind).find_by(version: version, status: "draft")
    existing && usable?(existing, date: date) ? existing : nil
  end
  private_class_method :find_existing_valid_draft

  def readonly?
    persisted? || super
  end

  private

  def digest_text
    self.digest = Digest::SHA256.hexdigest(text) if text
  end
end
