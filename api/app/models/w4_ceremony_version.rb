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

  # Shared ceremony resolver for setup, self-service signing, and assisted signing.
  # Real companies only ever receive a valid approved ceremony. Demo companies
  # prefer an approved ceremony if one exists; otherwise they resolve the
  # current offered edition's immutable demo-labeled draft (or built-in draft).
  def self.resolve_for(company:, kind:, create_demo_draft: false, labeled_demo: false, date: PayrollBusinessClock.today)
    ceremonies = where(company_id: company.id).for_kind(kind)
    approved = ceremonies.where(status: "approved", approved_at: ..Time.current).order(approved_at: :desc, id: :desc).first
    return approved if approved && valid_text?(approved.text, date: date)
    return nil if approved || !company.demo?

    edition = current_offered_edition(date: date)
    return nil unless edition

    demo_version = demo_draft_version(kind: kind, edition_year: edition.year)
    demo_draft = ceremonies.find_by(version: demo_version, status: "draft")
    return demo_draft if demo_draft && valid_text?(demo_draft.text, date: date)

    if labeled_demo
      return nil unless create_demo_draft

      return find_or_create_draft!(
        company: company,
        kind: kind,
        version: demo_version,
        text: demo_draft_text(edition: edition),
        date: date
      )
    end

    builtin_version = builtin_draft_version(kind: kind, edition_year: edition.year)
    builtin_draft = ceremonies.find_by(version: builtin_version, status: "draft")
    return builtin_draft if builtin_draft && valid_text?(builtin_draft.text, date: date)
    return nil unless create_demo_draft

    use_demo_label = ceremonies.where(status: "draft").where("version LIKE ?", "%-demo-draft-%").exists?
    version = use_demo_label ? demo_version : builtin_version
    text = use_demo_label ? demo_draft_text(edition: edition) : builtin_draft_text(edition: edition)
    find_or_create_draft!(company: company, kind: kind, version: version, text: text, date: date)
  end

  def self.ensure_demo_draft!(company:, kind:, date: PayrollBusinessClock.today)
    raise ArgumentError, "Demo W-4 ceremony drafts are only for demo companies" unless company&.demo? && !company.practice_copy?

    edition = current_offered_edition(date: date)
    return [ nil, false ] unless edition

    transaction do
      locked_company = Company.lock.find(company.id)
      raise ArgumentError, "Demo W-4 ceremony drafts are only for demo companies" unless locked_company.demo? && !locked_company.practice_copy?

      ceremonies = where(company_id: locked_company.id).for_kind(kind)
      approved = ceremonies.where(status: "approved", approved_at: ..Time.current).order(approved_at: :desc, id: :desc).first
      next [ approved, false ] if approved

      version = demo_draft_version(kind: kind, edition_year: edition.year)
      existing = ceremonies.find_by(version: version, status: "draft")
      next [ existing, false ] if existing && valid_text?(existing.text, date: date)

      created = find_or_create_draft!(
        company: locked_company,
        kind: kind,
        version: version,
        text: demo_draft_text(edition: edition),
        date: date
      )
      [ created, created.present? ]
    end
  end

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
    valid_text?(created.text, date: date) ? created : nil
  rescue ActiveRecord::RecordNotUnique
    find_existing_valid_draft(company: company, kind: kind, version: version, date: date)
  rescue ActiveRecord::RecordInvalid => error
    raise unless error.record.errors.of_kind?(:version, :taken)

    find_existing_valid_draft(company: company, kind: kind, version: version, date: date)
  end
  private_class_method :find_or_create_draft!

  def self.find_existing_valid_draft(company:, kind:, version:, date:)
    existing = where(company_id: company.id).for_kind(kind).find_by(version: version, status: "draft")
    existing && valid_text?(existing.text, date: date) ? existing : nil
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
