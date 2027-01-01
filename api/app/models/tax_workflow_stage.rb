# frozen_string_literal: true

# One stage of an organization's Tax return workflow (#972), configured by
# Tax admins. What a stage does is decided by its behavior flags, never its
# slug or name, so a firm can rename or reorder stages freely:
#
# - requires_signature_before_entry: a return enters only once its signature
#   is signed or waived (TaxReturn and a database trigger both refuse it).
# - requests_signature_on_entry: entering asks the client to sign.
# - is_terminal: entering completes the return.
# - portal_action_kind: the action the Tax Client Portal shows (Phase 3).
# - notify_client: entering emails the client (TaxReturns::StageNotice). The
#   defaults email for the steps a client acts on or wants to hear about
#   (received, more needed, ready to sign, filing, ready); in-progress steps
#   never do.
#
# Stages are deactivated, never deleted, so returns keep their history.
class TaxWorkflowStage < ApplicationRecord
  include TaxPracticeRecord

  class LimitReached < StandardError; end

  MAX_PER_ORGANIZATION = 100
  PORTAL_ACTION_KINDS = %w[none documents_needed ready_to_sign ready_for_pickup].freeze
  SLUG_FORMAT = /\A[a-z][a-z0-9_]{0,59}\z/
  BEHAVIOR_FLAGS = %w[requires_review_before_entry requires_signature_before_entry requests_signature_on_entry is_terminal portal_action_kind].freeze
  REVIEW_STAGE_KEY = "in_review"
  FINISHED_STAGE_KEY = "complete"
  # The universal platform defaults an organization seeds from. Each seeded
  # stage keeps its platform_default_key, so seeding again adds only the
  # defaults the organization has never had, whatever it renamed.
  PLATFORM_DEFAULTS = [
    { platform_default_key: "intake_received", name: "Intake Received", color: "#6B7280", notify_client: true,
      description: "The client's intake has been received." },
    { platform_default_key: "documents_pending", name: "Documents Pending", color: "#F59E0B", notify_client: true,
      portal_action_kind: "documents_needed", description: "Waiting for the client's documents." },
    { platform_default_key: "in_preparation", name: "In Preparation", color: "#3B82F6",
      description: "A preparer is working on the return." },
    { platform_default_key: "in_review", name: "In Review", color: "#8B5CF6", description: "The return is being reviewed." },
    { platform_default_key: "ready_to_sign", name: "Ready to Sign", color: "#10B981", notify_client: true,
      requests_signature_on_entry: true, portal_action_kind: "ready_to_sign",
      description: "The return is ready for the client's signature." },
    { platform_default_key: "filing", name: "Filing", color: "#06B6D4", requires_signature_before_entry: true,
      notify_client: true, description: "The return is being filed with Guam DRT or the IRS." },
    { platform_default_key: "ready_for_pickup", name: "Ready for Pickup", color: "#22C55E", notify_client: true,
      requires_signature_before_entry: true, portal_action_kind: "ready_for_pickup",
      description: "The return is complete and ready for the client." },
    { platform_default_key: "complete", name: "Complete", color: "#64748B", requires_signature_before_entry: true,
      is_terminal: true, description: "The return is closed." }
  ].map do |stage|
    key = stage.fetch(:platform_default_key)
    stage.merge(slug: key, position: 0, requires_review_before_entry: TaxReturnReviewGuards::DEFAULT_STAGE_KEYS.include?(key)).freeze
  end.freeze

  has_many :tax_returns, dependent: :restrict_with_error

  attr_readonly :platform_default_key

  before_validation :normalize_fields

  validates :name, presence: true, length: { maximum: 80 }
  validates :slug, presence: true, format: { with: SLUG_FORMAT, message: "must start with a letter and use only a-z, 0-9 and _" }
  validates :slug, uniqueness: { scope: :organization_id }
  validates :description, length: { maximum: 500 }
  validates :color, format: { with: /\A#\h{6}\z/ }, allow_nil: true
  validates :position, numericality: { only_integer: true, in: 0..10_000 }
  validates :portal_action_kind, inclusion: { in: PORTAL_ACTION_KINDS }
  validates :platform_default_key, format: { with: SLUG_FORMAT }, allow_nil: true

  scope :active, -> { where(is_active: true) }
  scope :ordered, -> { order(:position, :id) }

  # Adds the platform defaults the organization has never had, after its
  # existing stages. Call it inside the organization's Tax staff scope while
  # holding the organization's lock. Returns the stages it created; raises
  # LimitReached, creating nothing, if they wouldn't fit under
  # MAX_PER_ORGANIZATION.
  def self.seed_defaults!(organization)
    existing = for_organization(organization).pluck(:platform_default_key, :slug)
    keys = existing.map(&:first).compact
    slugs = existing.map(&:last)
    missing = PLATFORM_DEFAULTS.reject { |stage| keys.include?(stage[:platform_default_key]) }
    if existing.size + missing.size > MAX_PER_ORGANIZATION
      raise LimitReached, "An organization can have at most #{MAX_PER_ORGANIZATION} stages"
    end

    next_position = (for_organization(organization).maximum(:position) || -10) + 10
    missing.map do |stage|
      slug = slugs.include?(stage[:slug]) ? unique_slug(stage[:slug], slugs) : stage[:slug]
      slugs << slug
      position = [ next_position, 10_000 ].min
      next_position += 10
      create!(stage.merge(organization: organization, slug: slug, position: position))
    end
  end

  # The stage a closed return goes to: the seeded finished stage while it
  # still is one, or the first finished stage of the firm's own. Locked FOR
  # SHARE, so nobody turns it off while a return enters it. Nil if none is on.
  def self.lock_finished(organization)
    finished = for_organization(organization).active.where(is_terminal: true).ordered.lock("FOR SHARE").to_a
    finished.find { |stage| stage.platform_default_key == FINISHED_STAGE_KEY } || finished.first
  end

  def self.unique_slug(slug, taken)
    (2..).lazy.map { |n| "#{slug.first(55)}_#{n}" }.find { |candidate| taken.exclude?(candidate) }
  end
  private_class_method :unique_slug

  # Returns in this stage whose signature is neither signed nor waived.
  def unsigned_returns?
    tax_returns.where.not(signature_status: TaxReturn::SIGNATURE_COMPLETE_STATUSES).exists?
  end

  def unapproved_returns?
    tax_returns.where.not(return_type: "notice").where(review_approval_event_id: nil, review_rule_exempt: false).exists?
  end

  def changed_behavior_flags
    (BEHAVIOR_FLAGS & saved_changes.keys).sort
  end

  private

  def normalize_fields
    self.name = name.to_s.squish.presence
    self.slug = slug.to_s.strip.downcase.presence ||
      name.to_s.parameterize(separator: "_").tr("-", "_").squeeze("_").first(60).presence
    self.description = description.to_s.strip.presence
    self.color = color.to_s.strip.presence
  end
end
