# frozen_string_literal: true

# Whom a client asked, in the Tax Client Portal, to share their profile with
# (p2.57): the person's name, email and how they're related, recorded with the
# client's signed portal_third_party_access consent. The consent's text and
# hash never hold the email; it is here, for staff to send the invitation.
#
# The client's request invites nobody. It is something for staff to do:
# inviting (TaxPortal::StaffPortalAccessService) or dismissing it closes it,
# once. It counts as waiting only while its consent is active.
class TaxPortalShareRequest < ApplicationRecord
  include TaxPracticeRecord

  RELATIONSHIPS = %w[spouse child parent relative friend advisor business_owner other].freeze
  # The account link relationship staff invite each one with.
  LINK_RELATIONSHIPS = { "spouse" => "spouse", "parent" => "parent", "business_owner" => "business_owner" }.freeze
  DEFAULT_LINK_RELATIONSHIP = "authorized_representative"
  STATUSES = %w[open invited dismissed].freeze

  belongs_to :tax_client
  belongs_to :tax_return_consent
  belongs_to :requested_by_link, class_name: "TaxClientAccountLink", optional: true
  belongs_to :tax_client_account_link, optional: true
  belongs_to :closed_by, class_name: "User", optional: true

  attr_readonly :tax_client_id, :tax_return_consent_id, :requested_by_link_id, :person_name, :email, :relationship

  before_validation :normalize_fields, on: :create

  validates :person_name, presence: true, length: { maximum: 200 }
  validates :email, length: { in: 3..320 }, format: { with: URI::MailTo::EMAIL_REGEXP }
  validates :relationship, inclusion: { in: RELATIONSHIPS }
  validates :status, inclusion: { in: STATUSES }
  validate { parent_in_same_organization(:tax_return_consent) }

  # Open, with its consent still unrevoked and unexpired.
  scope :waiting_at, ->(time) { where(status: "open").joins(:tax_return_consent).merge(TaxReturnConsent.active_at(time)) }

  def self.normalized_email(value)
    email = value.is_a?(String) ? value.strip.downcase : ""
    email if email.length.between?(3, 320) && email.match?(URI::MailTo::EMAIL_REGEXP)
  end

  def link_relationship
    LINK_RELATIONSHIPS.fetch(relationship, DEFAULT_LINK_RELATIONSHIP)
  end

  def close!(status, actor:, link: nil)
    update!(status: status, closed_at: Time.current, closed_by: actor, tax_client_account_link: link)
  end

  private

  def normalize_fields
    self.person_name = person_name.to_s.squish.presence
    self.email = email.to_s.strip.downcase.presence
    self.relationship = relationship.to_s.strip.downcase.presence
  end
end
