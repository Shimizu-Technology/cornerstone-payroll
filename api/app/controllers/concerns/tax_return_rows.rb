# frozen_string_literal: true

# What the Returns list and Tax Home share (p2.85): the firm's list query, a
# page of returns with their bill, client, stage and people, and what each
# return needs next for the signed-in person. Include it in a
# Api::V1::TaxPractice::BaseController.
module TaxReturnRows
  extend ActiveSupport::Concern

  private

  # The returns with their bill, client, stage and people. Preparers and
  # reviewers are read together, so the number of queries never depends
  # on who is on the page.
  def load_rows(scope)
    returns = TaxReturns::BillSql.with_bill(scope).includes(:tax_client, :stage).to_a
    people = User.where(id: returns.flat_map { |row| [ row.assigned_to_id, row.reviewed_by_id ] }.compact.uniq).index_by(&:id)
    returns.each do |row|
      row.association(:assigned_to).target = people[row.assigned_to_id]
      row.association(:reviewed_by).target = people[row.reviewed_by_id]
    end
  end

  def summaries(returns)
    steps = next_steps.for(returns)
    returns.map { |tax_return| TaxReturnPayload.summary(tax_return, next_step: steps.fetch(tax_return.id)) }
  end

  # What each return needs next, for the signed-in person.
  def next_steps
    TaxReturns::NextStep.new(organization: tax_organization, actor: current_user, admin: current_tax_grant.admin?,
      stages: @list_query&.stages)
  end

  def list_query
    @list_query ||= TaxReturnListQuery.new(organization: tax_organization, user_id: current_user.id)
  end

  # Every read is in the Tax audit log, also when a page left open read it
  # again by itself. The entry says so, so nobody takes it for a person.
  def page_refresh_metadata
    ActiveModel::Type::Boolean.new.cast(params[:refresh]) ? { refresh: true } : {}
  end
end
