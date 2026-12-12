# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::WorkLines do
  let(:work_date) { Date.new(2026, 12, 7) }

  describe ".parse_lines!" do
    it "reads duration-only lines with a month, quarter or year service period" do
      lines = described_class.parse_lines!([
        { "minutes" => 90, "client_id" => "12", "period_type" => "month", "period_start" => "2026-11-01", "description" => "  Bank rec " },
        { "minutes" => "45", "period_type" => "quarter", "period_start" => "2026-10-01" },
        { "minutes" => 30, "period_type" => "year", "period_start" => "2026-01-01", "description" => "" }
      ], work_date: work_date)

      expect(lines.map { |line| [ line.position, line.minutes, line.period_type, line.period_start ] }).to eq([
        [ 1, 90, "month", Date.new(2026, 11, 1) ], [ 2, 45, "quarter", Date.new(2026, 10, 1) ], [ 3, 30, "year", Date.new(2026, 1, 1) ]
      ])
      expect(lines.first).to have_attributes(client_id: 12, description: "Bank rec")
      expect(lines.last.description).to be_nil
    end

    it "refuses periods that don't start their month, quarter or year, or sit far from the work date" do
      [
        { "period_type" => "month", "period_start" => "2026-11-02" },
        { "period_type" => "quarter", "period_start" => "2026-11-01" },
        { "period_type" => "year", "period_start" => "2026-07-01" },
        { "period_type" => "week", "period_start" => "2026-11-01" },
        { "period_type" => "month" },
        { "period_type" => "year", "period_start" => "2019-01-01" },
        { "period_type" => "month", "period_start" => "2026-02-30" }
      ].each do |period|
        expect { described_class.parse_lines!([ { "minutes" => 30 }.merge(period) ], work_date: work_date) }
          .to raise_error(described_class::ValidationError) { |error| expect(error).to have_attributes(code: "invalid_service_period", details: { "line" => 1 }) }
      end
    end

    it "refuses empty, oversized and malformed submissions" do
      expect { described_class.parse_lines!([], work_date: work_date) }.to raise_error(described_class::ValidationError, /between 1 and 30/)
      expect { described_class.parse_lines!(Array.new(31) { { "minutes" => 1 } }, work_date: work_date) }.to raise_error(described_class::ValidationError)
      expect { described_class.parse_lines!([ { "minutes" => 0 } ], work_date: work_date) }
        .to raise_error(described_class::ValidationError) { |error| expect(error.code).to eq("invalid_minutes") }
      expect { described_class.parse_lines!([ { "minutes" => 10, "client_id" => "-4" } ], work_date: work_date) }
        .to raise_error(described_class::ValidationError) { |error| expect(error.code).to eq("invalid_work_choice") }
      expect { described_class.parse_lines!([ { "minutes" => 10, "description" => "x" * 501 } ], work_date: work_date) }
        .to raise_error(described_class::ValidationError) { |error| expect(error.code).to eq("invalid_description") }
    end
  end

  describe ".missing_details" do
    let(:setting) { TimekeepingWorkDetailSetting.new(required_from: work_date, task_required: true, version: 1) }
    let(:with_tasks) { Set[10] }

    def missing(work_date:, client_id: nil, category_id: nil, category_source_id: nil, task_id: nil, rule: setting)
      described_class.missing_details(client_id: client_id, category_id: category_id, category_source_id: category_source_id, task_id: task_id,
        work_date: work_date, setting: rule, categories_with_tasks: with_tasks)
    end

    it "requires nothing the day before the required date and a client and category from it" do
      expect(missing(work_date: work_date - 1)).to eq([])
      expect(missing(work_date: work_date)).to eq(%w[client category])
      expect(missing(work_date: work_date, rule: TimekeepingWorkDetailSetting.new(required_from: nil, task_required: true))).to eq([])
    end

    it "requires a task only with the setting on and a category that has active tasks" do
      expect(missing(work_date: work_date, client_id: 1, category_id: 2, category_source_id: 10)).to eq([ "task" ])
      expect(missing(work_date: work_date, client_id: 1, category_id: 3, category_source_id: 11)).to eq([])
      setting.task_required = false
      expect(missing(work_date: work_date, client_id: 1, category_id: 2, category_source_id: 10)).to eq([])
    end
  end

  describe ".session_lock_range" do
    let(:overnight) { Struct.new(:clock_in_work_date, :clock_out_work_date).new(Date.new(2026, 12, 5), Date.new(2026, 12, 6)) }

    it "spans an overnight session's raw dates, so a lock on the second day is caught" do
      session = { clock_in_work_date: Date.new(2026, 12, 5), clock_out_work_date: Date.new(2026, 12, 6) }
      expect(described_class.session_lock_range(overnight, session)).to eq([ Date.new(2026, 12, 5), Date.new(2026, 12, 6) ])
    end

    it "adds the corrected dates to the raw ones" do
      session = { clock_in_work_date: Date.new(2026, 12, 3), clock_out_work_date: Date.new(2026, 12, 4) }
      expect(described_class.session_lock_range(overnight, session)).to eq([ Date.new(2026, 12, 3), Date.new(2026, 12, 6) ])
    end
  end
end
