module ModuleSwitch
  KEYS = %w[
    hr.checklists
    hr.checklists.client_view
    hr.i9_dates
    hr.new_hire_report
    hr.policies
    hr.credentials
    hr.final_pay_proof
    hr.w4_summary
    hr.pto_handoff
    payroll.remittance_estimates
    payroll.remittance_recording
    payroll.remittance_tax_dates
    payroll.remittance_client_view
    payroll.remittance_queue
  ].freeze

  class Off < StandardError; end

  def self.on?(company, key)
    raise NotImplementedError
  end

  def self.with_open!(company, key, &block)
    raise NotImplementedError
  end

  def self.with_open_or_skip(company, key, &block)
    raise NotImplementedError
  end
end
