# frozen_string_literal: true

require "rails_helper"

# Two first changes to a company's setting at once: the second finds the
# first's row instead of failing on the unique company index.
RSpec.describe OnboardingForms::Settings, :postgres_concurrency, :detached_check_corrections, employee_terms_fixture: false do
  include EmployeeLinkHelpers

  self.use_transactional_tests = false

  prepend_before { @floor = committed_floor }
  after { purge_committed_rows!(@floor) }

  let!(:company) { create(:company, name: "Settings Race Synthetic Co") }
  let!(:manager) { create(:user, company: company, role: :admin) }

  it "turns the setting on when another request created the row first" do
    raced = false
    allow(OnboardingFormSetting).to receive(:new).and_wrap_original do |original, *args, **kwargs, &block|
      unless raced
        raced = true
        # Another request commits the first row between the lookup and the insert.
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            TenantScope.with_company(company.id) { OnboardingFormSetting.create!(company_id: company.id) }
          end
        end.join
      end
      original.call(*args, **kwargs, &block)
    end

    setting = TenantScope.with_company(company.id) do
      described_class.update!(company: company, actor: manager, redo_all: true)
    end
    expect(setting.redo_all?).to be(true)
    expect(OnboardingFormSetting.where(company_id: company.id).count).to eq(1)
  end
end
