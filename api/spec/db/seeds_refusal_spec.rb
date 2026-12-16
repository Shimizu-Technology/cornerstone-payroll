# frozen_string_literal: true

require "rails_helper"
require "rake"

# The local production copy and staging never run db/seeds.rb: the local copy
# seeds from ops/local-prod/fixtures.lock, and staging is a migrated clone.
RSpec.describe "db/seeds.rb deployment refusal" do
  let(:seeds) { Rails.root.join("db/seeds.rb") }

  def with_deployment_env(value)
    previous = ENV.fetch("DEPLOYMENT_ENV", nil)
    ENV["DEPLOYMENT_ENV"] = value
    yield
  ensure
    ENV["DEPLOYMENT_ENV"] = previous
  end

  def business_rows = AnnualTaxConfig.count + TaxTable.count + AnnualRetirementLimit.count + InformationReturnThreshold.count

  it "refuses as its first statement, before any load" do
    first = Prism.parse(seeds.read).value.statements.body.first
    expect(first).to be_a(Prism::IfNode)
    expect(first.predicate.slice).to include('ENV["DEPLOYMENT_ENV"]')
    expect(first.statements.body.first.slice).to start_with("raise")
  end

  %w[local staging].each do |deployment|
    it "refuses a direct load, db:seed and db:prepare's seed step under DEPLOYMENT_ENV=#{deployment}, writing nothing" do
      Rails.application.load_tasks unless Rake::Task.task_defined?("db:seed")
      before = business_rows
      with_deployment_env(deployment) do
        expect { load seeds }.to raise_error(RuntimeError, /db\/seeds\.rb is refused for DEPLOYMENT_ENV=#{deployment}/)
        expect { Rails.application.load_seed }.to raise_error(RuntimeError, /refused for DEPLOYMENT_ENV=#{deployment}/)
        expect { ActiveRecord::Tasks::DatabaseTasks.load_seed }.to raise_error(RuntimeError, /refused/)
        Rake::Task["db:seed"].reenable
        expect { Rake::Task["db:seed"].invoke }.to raise_error(RuntimeError, /refused/)
      end
      expect(business_rows).to eq(before)
    end
  end

  it "treats the setting the way it is spelled in env files (case and spaces)" do
    with_deployment_env(" Local ") do
      expect { load seeds }.to raise_error(RuntimeError, /refused for DEPLOYMENT_ENV=local/)
    end
  end
end
