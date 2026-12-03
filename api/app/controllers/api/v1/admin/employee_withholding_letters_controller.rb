# frozen_string_literal: true

module Api
  module V1
    module Admin
      class EmployeeWithholdingLettersController < BaseController
        before_action :load_employee!

        rescue_from ModuleSwitch::Off do
          render json: { error: "Digital W-4 is not enabled for this company", code: "module_switched_off" }, status: :not_found
        end

        rescue_from W4WithholdingLetterRecording::Invalid, ActiveRecord::RecordInvalid, EmployeeW4ElectionChangeService::Error do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end

        def index
          date = params.key?(:on) ? EmployeeWithholdingLetter.parse_date!(params[:on]) : PayrollBusinessClock.today
          letters = @employee.employee_withholding_letters.to_a.sort_by { |letter| [ letter.effective_on, letter.id ] }.reverse
          timeline = W4WithholdingLetterTimeline.new(@employee)
          render json: { data: { locked: timeline.active_on(date).present?, letters: letters.map { |letter| serialize_letter(letter) } } }
        rescue Date::Error
          render json: { error: "Enter a valid date" }, status: :unprocessable_entity
        end

        def rehire_status
          date = EmployeeWithholdingLetter.parse_date!(params.require(:on))
          locked = W4WithholdingLetterTimeline.new(@employee).active_on(date, prospective_rehire: true).present?
          render json: { data: { locked: locked } }
        rescue Date::Error
          render json: { error: "Enter a valid date" }, status: :unprocessable_content
        end

        def create
          letter = EmployeeWithholdingLetter.transaction do
            current_company.lock!
            revalidate_current_company_write_access!(capability: :manage_client_configuration)
            @employee.lock!
            ModuleSwitch.with_open!(current_company, W4LockInGuard::KEY) do |activation|
              W4WithholdingLetterRecording.new(employee: @employee, actor: current_user, attributes: letter_params)
                .call!(activation: activation)
            end
          end

          render json: { data: serialize_letter(letter) }, status: :created
        end

        private

        def load_employee!
          skip_default_audit_log!
          response.headers["Cache-Control"] = "private, no-store"
          capability = action_name == "rehire_status" ? :manage_employee_status : :manage_client_configuration
          require_capability!(capability)
          return if performed?

          raise ModuleSwitch::Off unless ModuleSwitch.on?(current_company, W4LockInGuard::KEY)

          @employee = Employee.where(company_id: current_company_id).where.not(employment_type: "contractor").find(params[:employee_id])
        end

        def letter_params
          params.require(:letter).permit(:agency, :letter_type, :letter_date, :received_on, :begin_on, :filing_status, :reference,
            :corrects_letter_id, :copy_owner, adjustments: EmployeeWithholdingLetter::ADJUSTMENT_FIELDS)
        end

        def serialize_letter(letter)
          letter.as_json(only: %i[id agency letter_type letter_date received_on begin_on effective_on filing_status
            adjustments outcome reference comparison_grid corrects_letter_id]).merge(
            warning: ("Draft guidance: Check the date on this initial letter. Its begin date is fewer than 45 days after the letter date." if
              letter.letter_type == "lock_in" && letter.effective_on < letter.letter_date + 45)
          )
        end
      end
    end
  end
end
