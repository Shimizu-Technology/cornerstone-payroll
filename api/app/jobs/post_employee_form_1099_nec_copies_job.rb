# frozen_string_literal: true

# Posts one company's 1099-NEC contractor copies (Copy B) to the employee
# app for a tax year, after staff ask for it. Idempotent: a rerun posts only
# the copies still missing (EmployeeDocuments::PostForm1099NecCopies).
class PostEmployeeForm1099NecCopiesJob < ApplicationJob
  class InputsChanged < StandardError; end

  self.rls_mode = :company

  queue_as :default
  retry_on InputsChanged, wait: 1.minute, attempts: 3

  def perform(company_id, tax_year, user_id = nil)
    company = Company.find(company_id)
    user = user_id && User.find_by(id: user_id)
    result = EmployeeDocuments::PostForm1099NecCopies.new(company: company, year: tax_year, user: user).call
    raise InputsChanged if result.status == :changed

    Rails.logger.info("[PostEmployeeForm1099NecCopiesJob] company=#{company_id} year=#{tax_year} status=#{result.status} posted=#{result.posted_count}")
    result
  end
end
