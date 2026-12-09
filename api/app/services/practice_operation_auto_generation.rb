# frozen_string_literal: true

# Automatic Operations Board cycle generation for one organization (#977):
# every active, auto-generating, non-payroll assignment whose window covers
# the ChST date, on an active, auto-generating, non-payroll template, gets
# its cycle for that date's period; an archived client's assignment is
# skipped. Run it inside the audited Tax system scope
# (PracticeOperationCycleGenerationJob); it reads and writes only the given
# organization's rows. Each assignment runs in its own savepoint, so one
# refusal or failure never undoes another's cycle. Running it again the same
# day creates nothing.
class PracticeOperationAutoGeneration
  Summary = Data.define(:created_ids, :existing_count, :refused, :failed_ids)

  def self.run!(organization_id:, date: PayrollBusinessClock.today)
    created_ids = []
    existing = 0
    refused = Hash.new(0)
    failed = []
    eligible(organization_id, date).find_each do |assignment|
      result = PracticeOperationCycle.transaction(requires_new: true) do
        PracticeOperationCycleGenerator.generate!(assignment: assignment, date: date, mode: "auto")
      end
      result.created ? created_ids << result.cycle.id : existing += 1
    rescue PracticeOperationCycleGenerator::Refused => error
      refused[error.code] += 1
    rescue StandardError => error
      failed << assignment.id
      Rails.error.report(error, handled: true, severity: :error,
        context: { event: "practice_operation_auto_generation_failed", assignment_id: assignment.id })
    end
    Summary.new(created_ids: created_ids, existing_count: existing, refused: refused.to_h, failed_ids: failed)
  end

  def self.eligible(organization_id, date)
    templates = PracticeOperationTemplate.for_organization(organization_id).active
      .where(auto_generate: true, legacy_readonly: false, category: PracticeOperationRecord::ACTIVE_CATEGORIES)
    clients = TaxClient.for_organization(organization_id).active
    PracticeClientOperationAssignment.for_organization(organization_id).active
      .where(auto_generate: true, legacy_readonly: false, practice_operation_template_id: templates.select(:id),
        tax_client_id: clients.select(:id))
      .where("active_from IS NULL OR active_from <= ?", date).where("active_until IS NULL OR active_until >= ?", date)
  end
  private_class_method :eligible
end
