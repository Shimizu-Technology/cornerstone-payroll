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

  def self.valid_text?(text, date: PayrollBusinessClock.today, edition: nil)
    jurat, notice = text.to_s.split(/\n\s*\n/, 2)
    return false unless notice.present?

    if edition
      edition.jurat == jurat
    else
      W4FormEdition.offered_on(date).any? { |offered| offered.jurat == jurat }
    end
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

  def self.usable?(ceremony, date: PayrollBusinessClock.today, edition: nil)
    return false unless ceremony
    return false unless valid_text?(ceremony.text, date: date, edition: edition)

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
  # or changes company settings. Uses the same candidate-selection rules as
  # resolve_for so readiness cannot pass for a draft version that would fail to
  # insert on the company-wide unique index.
  def self.readiness_for(company:, kind:, date: PayrollBusinessClock.today, edition: nil)
    kind_str = kind.to_s
    ceremonies = where(company_id: company.id).for_kind(kind_str)
    approved = matching_approved(ceremonies, date: date, edition: edition)
    return Readiness.new(ready: true, status: :approved, version: approved.version, ceremony: approved) if approved

    if ceremonies.where(status: "approved").exists?
      latest = latest_approved(ceremonies) || ceremonies.where(status: "approved").order(approved_at: :desc, id: :desc).first
      status = latest&.approved_at&.future? ? :future_approved : :invalid_approved
      return Readiness.new(ready: false, status: status, version: latest&.version, ceremony: latest)
    end

    unless demo_ceremony_eligible?(company)
      return Readiness.new(ready: false, status: :missing, version: nil, ceremony: nil)
    end

    candidate_editions = if edition
      [ edition ]
    else
      offered = W4FormEdition.offered_on(date)
      preferred = current_offered_edition(date: date)
      preferred ? [ preferred, *(offered - [ preferred ]) ] : offered
    end
    return Readiness.new(ready: false, status: :no_edition, version: nil, ceremony: nil) if candidate_editions.empty?

    plans = candidate_editions.filter_map do |candidate_edition|
      demo_draft_plan(company: company, ceremonies: ceremonies, kind: kind_str, date: date, edition: candidate_edition)
    end
    return Readiness.new(ready: false, status: :no_edition, version: nil, ceremony: nil) if plans.empty?

    if (existing_plan = plans.find { |plan| plan[:existing] })
      return Readiness.new(ready: true, status: :demo_draft, version: existing_plan[:version], ceremony: existing_plan[:existing])
    end

    if (available_plan = plans.find { |plan| plan[:available] })
      return Readiness.new(ready: true, status: :demo_draft_pending, version: available_plan[:version], ceremony: nil)
    end

    Readiness.new(ready: false, status: :version_conflict, version: plans.first[:version], ceremony: nil)
  end

  # Shared ceremony resolver for W4GoLiveGates, setup, self-service signing, and
  # assisted signing. Real companies only ever receive a valid approved ceremony.
  # Demo companies prefer an approved ceremony if one exists (and fail closed if
  # any approved row exists — including future-dated or stale — rather than
  # falling back to draft); otherwise they resolve the target edition's
  # immutable demo-labeled draft (or built-in draft). Reads pass
  # create_demo_draft: false and never write.
  def self.resolve_for(company:, kind:, create_demo_draft: false, labeled_demo: false, date: PayrollBusinessClock.today, edition: nil)
    kind_str = kind.to_s
    ceremonies = where(company_id: company.id).for_kind(kind_str)
    approved = matching_approved(ceremonies, date: date, edition: edition)
    return approved if approved
    return nil if ceremonies.where(status: "approved").exists? || !demo_ceremony_eligible?(company)

    plan = demo_draft_plan(
      company: company,
      ceremonies: ceremonies,
      kind: kind_str,
      labeled_demo: labeled_demo,
      date: date,
      edition: edition
    )
    return nil unless plan
    return plan[:existing] if plan[:existing]
    return nil unless create_demo_draft && plan[:available]

    create_demo_draft_locked!(
      company: company,
      kind: kind_str,
      labeled_demo: labeled_demo,
      date: date,
      edition: edition
    ).first
  end

  def self.ensure_demo_draft!(company:, kind:, date: PayrollBusinessClock.today, edition: nil)
    raise ArgumentError, "Demo W-4 ceremony drafts are only for demo companies" unless demo_ceremony_eligible?(company)

    kind_str = kind.to_s
    target_edition = edition || current_offered_edition(date: date)
    return [ nil, false ] unless target_edition

    create_demo_draft_locked!(
      company: company,
      kind: kind_str,
      labeled_demo: true,
      date: date,
      edition: target_edition,
      require_demo: true,
      return_existing_approved: true
    )
  end

  def self.create_demo_draft_locked!(company:, kind:, labeled_demo:, date:, edition:, require_demo: false, return_existing_approved: false)
    transaction do
      locked_company = Company.lock("FOR KEY SHARE").find(company.id)
      unless demo_ceremony_eligible?(locked_company)
        raise ArgumentError, "Demo W-4 ceremony drafts are only for demo companies" if require_demo

        next [ nil, false ]
      end

      ceremonies = where(company_id: locked_company.id).for_kind(kind)
      approved = matching_approved(ceremonies, date: date, edition: edition)
      next [ approved, false ] if approved

      if ceremonies.where(status: "approved").exists?
        existing_approved = latest_approved(ceremonies) || ceremonies.where(status: "approved").order(approved_at: :desc, id: :desc).first
        next [ return_existing_approved ? existing_approved : nil, false ]
      end

      plan = demo_draft_plan(
        company: locked_company,
        ceremonies: ceremonies,
        kind: kind,
        labeled_demo: labeled_demo,
        date: date,
        edition: edition
      )
      next [ nil, false ] unless plan
      next [ plan[:existing], false ] if plan[:existing]
      next [ nil, false ] unless plan[:available]

      created = find_or_create_draft!(
        company: locked_company,
        kind: kind,
        version: plan[:version],
        text: plan[:text],
        date: date,
        edition: edition
      )
      [ created, created.present? ]
    end
  end
  private_class_method :create_demo_draft_locked!

  def self.matching_approved(ceremonies, date:, edition:)
    effective = ceremonies.where(status: "approved", approved_at: ..Time.current).order(approved_at: :desc, id: :desc)
    if edition
      effective.find { |row| usable?(row, date: date, edition: edition) }
    else
      candidate = effective.first
      candidate if candidate && usable?(candidate, date: date)
    end
  end
  private_class_method :matching_approved

  def self.latest_approved(ceremonies)
    ceremonies.where(status: "approved", approved_at: ..Time.current).order(approved_at: :desc, id: :desc).first
  end
  private_class_method :latest_approved

  def self.demo_draft_plan(company:, ceremonies:, kind:, date:, labeled_demo: false, edition: nil)
    target_edition = edition || current_offered_edition(date: date)
    return nil unless target_edition

    demo_version = demo_draft_version(kind: kind, edition_year: target_edition.year)
    demo_draft = ceremonies.find_by(version: demo_version, status: "draft")
    if demo_draft && usable?(demo_draft, date: date, edition: target_edition)
      return { existing: demo_draft, version: demo_draft.version, text: demo_draft.text, available: true }
    end

    unless labeled_demo
      builtin_version = builtin_draft_version(kind: kind, edition_year: target_edition.year)
      builtin_draft = ceremonies.find_by(version: builtin_version, status: "draft")
      if builtin_draft && usable?(builtin_draft, date: date, edition: target_edition)
        return { existing: builtin_draft, version: builtin_draft.version, text: builtin_draft.text, available: true }
      end
    end

    planned_version, planned_text = if labeled_demo
      [ demo_version, demo_draft_text(edition: target_edition) ]
    else
      next_demo_draft_spec(ceremonies: ceremonies, kind: kind, edition: target_edition)
    end

    occupied = where(company_id: company.id, version: planned_version).exists?
    available = !occupied && valid_text?(planned_text, date: date, edition: target_edition)
    { existing: nil, version: planned_version, text: planned_text, available: available }
  end
  private_class_method :demo_draft_plan

  def self.next_demo_draft_spec(ceremonies:, kind:, edition:)
    use_demo_label = ceremonies.where(status: "draft").where("version LIKE ?", "%-demo-draft-%").exists?
    if use_demo_label
      [ demo_draft_version(kind: kind, edition_year: edition.year), demo_draft_text(edition: edition) ]
    else
      [ builtin_draft_version(kind: kind, edition_year: edition.year), builtin_draft_text(edition: edition) ]
    end
  end
  private_class_method :next_demo_draft_spec

  def self.find_or_create_draft!(company:, kind:, version:, text:, date:, edition: nil)
    created = transaction(requires_new: true) do
      create!(
        company: company,
        ceremony_kind: kind,
        version: version,
        status: "draft",
        text: text
      )
    end
    usable?(created, date: date, edition: edition) ? created : nil
  rescue ActiveRecord::RecordNotUnique
    find_existing_valid_draft(company: company, kind: kind, version: version, date: date, edition: edition)
  rescue ActiveRecord::RecordInvalid => error
    raise unless error.record.errors.of_kind?(:version, :taken)

    find_existing_valid_draft(company: company, kind: kind, version: version, date: date, edition: edition)
  end
  private_class_method :find_or_create_draft!

  def self.find_existing_valid_draft(company:, kind:, version:, date:, edition: nil)
    existing = where(company_id: company.id).for_kind(kind).find_by(version: version, status: "draft")
    existing && usable?(existing, date: date, edition: edition) ? existing : nil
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
