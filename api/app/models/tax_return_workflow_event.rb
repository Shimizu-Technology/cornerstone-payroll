# frozen_string_literal: true

# One entry in a Tax return's append-only workflow history (#972). Rows are
# never updated or deleted: the model refuses it and database triggers
# refuse it for every role but a deliberate owner escape hatch. The actor's
# name and email are copied at write time, so history still names a staff
# member after their login or grant is gone; a Phase 4 import keeps a former
# employee's name in legacy_actor_name.
#
# Values are status names, stage names, payer names and whole cents. Review
# actions also record the reason or note for staff in the event description.
class TaxReturnWorkflowEvent < ApplicationRecord
  include TaxPracticeRecord

  EVENT_TYPES = %w[
    return_created status_changed assigned reviewed signature_updated filing_updated tax_outcome_updated
    payment_updated portal_updated notice_updated note_updated details_updated
    income_source_added income_source_updated income_source_removed approved sent_back bill_prepared
  ].freeze
  # cornerstone-tax history events Payroll doesn't record itself; only an
  # imported event (legacy_source_id, Phase 4 #994) keeps one by name.
  LEGACY_EVENT_TYPES = %w[note_added document_uploaded document_deleted client_notified].freeze
  ACTOR_TYPES = %w[staff tax_client system legacy].freeze
  # tax_returns column groups => the event a change to any of them records.
  FIELD_GROUPS = {
    "filing_updated" => %w[filing_status filed_at drt_confirmation irs_confirmation],
    "tax_outcome_updated" => %w[tax_outcome_status tax_outcome_amount_cents tax_outcome_notes],
    "payment_updated" => %w[
      base_fee_cents fee_line_items discount_amount_cents discount_reason amount_paid_cents payment_status paid_at payment_notes
      linked_invoice_id
    ],
    "portal_updated" => %w[portal_visible documents_enabled bill_shared bill_due_on],
    "notice_updated" => %w[notice_category notice_number notice_received_on payroll_notice_reference related_tax_return_id],
    "note_updated" => %w[notes],
    "details_updated" => %w[return_type form_type tax_year jurisdiction priority due_on received_at]
  }.freeze
  # The one field whose before and after values each group records.
  GROUP_VALUE_FIELDS = {
    "filing_updated" => "filing_status", "tax_outcome_updated" => "tax_outcome_status", "payment_updated" => "payment_status"
  }.freeze
  CENTS_FIELDS = %w[tax_outcome_amount_cents base_fee_cents discount_amount_cents amount_paid_cents].freeze

  belongs_to :tax_return
  belongs_to :actor_user, class_name: "User", optional: true

  validates :event_type, inclusion: { in: EVENT_TYPES }, unless: :legacy_source_id?
  validates :event_type, inclusion: { in: EVENT_TYPES + LEGACY_EVENT_TYPES }, if: :legacy_source_id?
  validates :actor_type, inclusion: { in: ACTOR_TYPES }
  validates :description, presence: true, length: { maximum: 500 }
  validates :old_value, :new_value, length: { maximum: 500 }
  validate { parent_in_same_organization(:tax_return) }

  scope :chronological, -> { order(:occurred_at, :id) }
  scope :staff_review_actions, -> { where(actor_type: "staff", legacy_source_id: nil, event_type: %w[approved sent_back]) }

  def readonly?
    persisted? || super
  end

  # The events for a return's last save: return_created for a new return,
  # otherwise one per changed group. Call it inside the save's transaction.
  # metadata: extra IDs kept with the creation, the move or the changed groups.
  def self.record_return_changes!(tax_return, actor:, metadata: {})
    changes = tax_return.saved_changes.except("updated_at", "created_at")
    if changes.key?("id")
      return [ record!(tax_return, actor, "return_created", "Return created", new_value: return_label(tax_return),
        metadata: { stage_id: tax_return.tax_workflow_stage_id, signature_status: tax_return.signature_status }.merge(metadata)) ]
    end

    events = TaxReturns::LetterDetails.record_history(tax_return, actor: actor, changes: changes)
    if changes.key?("tax_workflow_stage_id")
      previous_stage = TaxWorkflowStage.for_organization(tax_return.organization_id).find_by(id: changes["tax_workflow_stage_id"].first)
      events << record!(tax_return, actor, "status_changed",
        "Stage changed from #{previous_stage&.name || 'none'} to #{tax_return.stage&.name || 'none'}",
        old_value: previous_stage&.name, new_value: tax_return.stage&.name,
        metadata: { from_stage_id: changes["tax_workflow_stage_id"].first, to_stage_id: tax_return.tax_workflow_stage_id }.merge(metadata))
    end
    { "assigned_to_id" => [ "assigned", :assigned_to ], "reviewed_by_id" => [ "reviewed", :reviewed_by ] }
      .each do |column, (event_type, association)|
        next unless changes.key?(column)

        user = tax_return.public_send(association)
        events << record!(tax_return, actor, event_type, "#{event_type == 'assigned' ? 'Assigned to' : 'Reviewer set to'} " \
          "#{user&.name || 'nobody'}", new_value: user&.name,
          metadata: { from_user_id: changes[column].first, to_user_id: changes[column].last })
    end
    if changes.key?("signature_status")
      events << record!(tax_return, actor, "signature_updated",
        "Signature #{changes['signature_status'].first} to #{changes['signature_status'].last}",
        old_value: changes["signature_status"].first, new_value: changes["signature_status"].last)
    end
    FIELD_GROUPS.each do |event_type, fields|
      changed = fields & changes.keys
      next if changed.empty?

      value_field = GROUP_VALUE_FIELDS[event_type]
      old_value, new_value = changes[value_field] if value_field && changes.key?(value_field)
      cents = (CENTS_FIELDS & changed).to_h { |field| [ field, changes[field] ] }
      events << record!(tax_return, actor, event_type, "#{event_type.delete_suffix('_updated').humanize} updated: " \
        "#{changed.join(', ')}", old_value: old_value, new_value: new_value,
        metadata: { changed_fields: changed.sort, cents: cents.presence }.compact.merge(metadata))
    end
    events
  end

  def self.record!(tax_return, actor, event_type, description, old_value: nil, new_value: nil, metadata: {})
    create!(
      organization_id: tax_return.organization_id, tax_return: tax_return, event_type: event_type,
      description: description.first(500), old_value: old_value&.to_s&.first(500), new_value: new_value&.to_s&.first(500),
      metadata: metadata, **actor_attributes(actor)
    )
  end

  def self.actor_attributes(actor)
    return { actor_type: "system" } unless actor.is_a?(User)

    { actor_type: "staff", actor_user_id: actor.id, actor_name: actor.name.to_s.first(200),
      actor_email: actor.email.to_s.first(320) }
  end

  def self.return_label(tax_return)
    "#{tax_return.tax_year} #{tax_return.return_type} #{tax_return.display_form_type}"
  end
  private_class_method :actor_attributes, :return_label
end
