# frozen_string_literal: true

# One revision of a wage determination on a project's regime layer
# (docs/certified-payroll/BUILD_PLAN.md CP-0.4, SPEC.md §4.1 item 3): for
# example GU20260002 Mod 0 from 2026-01-02, then Mod 1 from 2026-05-18. A new
# modification is a new row with its own effective_on, so earlier revisions stay
# as they were. Two revisions of one layer never apply on the same date; an
# open-ended revision runs to the end of its layer. The incorporated PDF sits in
# private storage (source_document_*), never as a URL. Written only through
# CertifiedPayroll::WageDeterminationSetup; the database keeps the revision
# inside its layer's dates and refuses to delete it (CertifiedPayrollGuards).
class CertifiedPayrollWageDetermination < ApplicationRecord
  # The kind of wage determination each WD-backed regime layer takes. The H-2B
  # layer has none: its floor is the Guam CCPWR schedule (CP-4.1).
  SOURCE_BY_REGIME = {
    "federal_dbra" => "sam_dba",
    "govguam_5gca_5801" => "sam_sca_govguam",
    "govguam_ch55" => "gdol_ch55"
  }.freeze
  SOURCE_TYPES = SOURCE_BY_REGIME.values.freeze
  CONSTRUCTION_TYPES = %w[building heavy highway residential multi service_procurement].freeze
  CHANGE_REASONS = %w[initial_award option_exercise annual_anniversary renewal scope_modification conformance].freeze
  STRING_LIMITS = { wd_number: 80, modification_number: 40, source_url: 500 }.freeze

  belongs_to :company
  belongs_to :project, class_name: "CertifiedPayrollProject"
  # inverse_of: false keeps a revision built on a layer out of the layer's own list, so
  # saving the layer never saves or validates a revision it didn't load.
  belongs_to :project_regime, class_name: "CertifiedPayrollProjectRegime", inverse_of: false
  belongs_to :created_by, class_name: "User", foreign_key: :created_by_user_id
  belongs_to :source_document_uploaded_by, class_name: "User", foreign_key: :source_document_uploaded_by_user_id, optional: true
  has_many :rates, class_name: "CertifiedPayrollWdRate", foreign_key: :wage_determination_id,
    inverse_of: :wage_determination, dependent: :restrict_with_error

  before_validation :normalize_fields
  before_destroy { throw :abort }

  validates :wd_number, :modification_number, presence: true
  STRING_LIMITS.each { |attribute, limit| validates attribute, length: { maximum: limit }, allow_nil: true }
  # A layer with no wage determination (the H-2B layer) is reported once, on the layer.
  validates :wd_source_type, inclusion: { in: SOURCE_TYPES }, if: -> { project_regime.nil? || SOURCE_BY_REGIME.key?(project_regime.regime_key) }
  validates :construction_type, inclusion: { in: CONSTRUCTION_TYPES }, allow_nil: true
  validates :change_reason, inclusion: { in: CHANGE_REASONS }
  validates :effective_on, presence: true
  validate :no_control_characters
  validate :dates_are_real_dates
  validate :source_url_is_web_address
  validate :ends_on_follows_effective_on
  validate :scoped_to_company_and_project
  validate :layer_takes_this_source
  validate :falls_inside_layer
  validate :revision_unique_on_layer
  validate :revision_does_not_overlap

  scope :ordered, -> { order(:effective_on, :id) }

  # True when a PDF is, or ever was, recorded under this key: on a revision now, or in the audit trail of one
  # whose PDF was later replaced. Replaced PDFs are retained records, so cleanup must leave them alone.
  def self.document_key_used?(key)
    where(source_document_storage_key: key).exists? ||
      AuditLog.where(action: "certified_payroll_wage_determination#attach_document").where("metadata ->> 'storage_key' = ?", key).exists?
  end

  def document?
    source_document_storage_key.present?
  end

  def label
    "#{wd_number} Mod #{modification_number}"
  end

  private

  def normalize_fields
    self.wd_number = wd_number.strip if wd_number.is_a?(String)
    self.modification_number = modification_number.strip if modification_number.is_a?(String)
    self.source_url = source_url.is_a?(String) ? source_url.strip.presence : source_url
  end

  # The database refuses control characters (newlines, tabs, NUL); say so here instead.
  def no_control_characters
    %i[wd_number modification_number].each do |attribute|
      errors.add(attribute, "can't contain line breaks or other control characters") if self[attribute].to_s.match?(/[[:cntrl:]]/)
    end
  end

  # A date that can't be read is cast to nil, which would silently clear an end date
  # (an open-ended revision) or blank a start date. Say so instead. A blank string
  # is the same as null: no end date.
  def dates_are_real_dates
    %i[effective_on ends_on].each do |attribute|
      raw = read_attribute_before_type_cast(attribute.to_s)
      next if raw.nil? || raw.to_s.strip.empty?

      errors.add(attribute, "isn't a valid date (use YYYY-MM-DD)") unless self[attribute].is_a?(Date)
    end
  end

  # The date rules below compare dates; they wait until both are dates or blank.
  def dates_usable?
    [ effective_on, ends_on ].all? { |value| value.nil? || value.is_a?(Date) }
  end

  def source_url_is_web_address
    return if source_url.blank?

    errors.add(:source_url, "must be a web address starting with http:// or https://") unless source_url.match?(%r{\Ahttps?://[^[:space:][:cntrl:]]+\z})
  end

  def ends_on_follows_effective_on
    return unless dates_usable? && effective_on && ends_on

    errors.add(:ends_on, "can't be before the revision takes effect") if ends_on < effective_on
  end

  def scoped_to_company_and_project
    return if project_regime.nil? || company_id.blank?

    errors.add(:project_regime, "isn't one of this company's regime layers") if project_regime.company_id != company_id
    errors.add(:project_regime, "belongs to a different project") if project_id.present? && project_regime.project_id != project_id
  end

  def layer_takes_this_source
    return if project_regime.nil?

    expected = SOURCE_BY_REGIME[project_regime.regime_key]
    if expected.nil?
      errors.add(:project_regime, "takes its rates from the Guam CCPWR schedule, not a wage determination")
    elsif wd_source_type.present? && wd_source_type != expected
      errors.add(:wd_source_type, "doesn't match the layer's regime")
    end
  end

  # The revision lives inside its layer: it can't start before the layer does,
  # start after it ends, or run past its end. An open-ended revision runs to the
  # end of the layer, so it is fine under a layer that has an end date.
  def falls_inside_layer
    return if project_regime.nil? || effective_on.blank? || !dates_usable?

    layer_start = project_regime.effective_on
    layer_end = project_regime.ends_on
    errors.add(:effective_on, "is before this regime layer starts (#{layer_start.iso8601})") if layer_start && effective_on < layer_start
    return unless layer_end

    errors.add(:effective_on, "is after this regime layer ends (#{layer_end.iso8601})") if effective_on > layer_end
    errors.add(:ends_on, "is after this regime layer ends (#{layer_end.iso8601})") if ends_on && ends_on > layer_end
  end

  def revision_unique_on_layer
    return if project_regime_id.blank? || wd_number.blank? || modification_number.blank?

    scope = self.class.where(project_regime_id: project_regime_id)
      .where("lower(btrim(wd_number)) = ? AND lower(btrim(modification_number)) = ?", wd_number.downcase, modification_number.downcase)
    scope = scope.where.not(id: id) if persisted?
    errors.add(:modification_number, "is already recorded for #{wd_number} on this regime layer") if scope.exists?
  end

  def revision_does_not_overlap
    return if project_regime_id.blank? || effective_on.blank? || !dates_usable?
    return if ends_on && ends_on < effective_on

    scope = self.class.where(project_regime_id: project_regime_id)
    scope = scope.where.not(id: id) if persisted?
    clash = scope.where("daterange(effective_on, ends_on, '[]') && daterange(?, ?, '[]')", effective_on, ends_on).order(:effective_on, :id).first
    errors.add(:effective_on, "overlaps #{clash.label}, which applies #{range_text(clash)} on this regime layer") if clash
  end

  def range_text(record)
    record.ends_on ? "from #{record.effective_on.iso8601} to #{record.ends_on.iso8601}" : "from #{record.effective_on.iso8601} with no end date"
  end
end
