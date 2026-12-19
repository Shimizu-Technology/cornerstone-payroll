# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/CALCULATION_DESIGN.md §3.1-§3.3 and §10 H1: the
# frozen line table's derived arrays, CHECKs, unique indexes and freeze, and
# the protection of the WD rates, revisions and layers a frozen line names.
RSpec.describe "Certified payroll line guards (CP-1.3a §10 H1)" do
  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:j2) { j2_setup!(company, admin) }
  let(:worker) { joaquin!(company) }
  let(:run) { weekly_run!(company) }
  let(:carpenter_rate) { CertifiedPayrollWdRate.find_by!(classification: j2.fetch(:carpenter)) }
  let(:item) do
    certified_entries!(run, worker, admin, [ [ "2026-06-08", 8, j2.fetch(:project), j2.fetch(:carpenter) ], [ "2026-06-09", 8, nil, nil ] ])
    certified_calculate!(run, worker)
  end
  let(:line) { item.certified_lines.in_line_order.first }

  before { open_certified_switch!(company, admin) }

  def refused(pattern = /certified_/, error: ActiveRecord::StatementInvalid, &block)
    expect { ApplicationRecord.transaction(requires_new: true, &block) }.to raise_error(error, pattern)
  end

  def approve! = certified_approve!(run, admin)

  describe "the line table" do
    it "derives the id arrays from regime_floors, overwriting application values and stripping CCPWR nulls" do
      expect(line.project_regime_ids).to eq([ j2.fetch(:layer).id ])
      expect(line.wage_determination_ids).to eq([ j2.fetch(:wd).id ])
      expect(line.wd_rate_ids).to eq([ carpenter_rate.id ])
      line.update_columns(wd_rate_ids: [ 999 ], wage_determination_ids: [])
      expect(line.reload.wd_rate_ids).to eq([ carpenter_rate.id ])
      ccpwr = line.regime_floors + [ line.regime_floors.first.merge("regime_key" => "guam_h2b_ccpwr", "wage_determination_id" => nil,
        "wd_rate_id" => nil, "project_regime_id" => j2.fetch(:layer).id) ]
      line.update_columns(regime_floors: ccpwr)
      expect(line.reload.wd_rate_ids).to eq([ carpenter_rate.id ])
      expect(item.certified_lines.in_line_order.last.wd_rate_ids).to eq([]) # Private line.
    end

    it "refuses a non-array regime_floors in the trigger, and enforces the hour, NULL-element and unique constraints" do
      line # Created outside the savepoints each refusal rolls back.
      refused(/regime_floors must be an array/) { line.update_columns(regime_floors: { "a" => 1 }) }
      refused(/regime_floors must be an array/) do
        ApplicationRecord.connection.execute("UPDATE payroll_item_certified_lines SET regime_floors = '\"x\"'::jsonb WHERE id = #{line.id}")
      end
      refused(/certified_lines_hours_check/) { line.reload.update_columns(regular_hours: 7) }
      refused(/certified_lines_id_arrays_check/) { line.reload.update_columns(binding_regime_keys: [ nil ]) }
      refused(/idx_certified_lines_item_index/, error: ActiveRecord::RecordNotUnique) do
        PayrollItemCertifiedLine.create!(line.reload.attributes.except("id").merge("time_entry_id" => item.certified_lines.last.time_entry_id))
      end
      refused(/idx_certified_lines_item_entry/, error: ActiveRecord::RecordNotUnique) do
        PayrollItemCertifiedLine.create!(line.reload.attributes.except("id").merge("line_index" => 7))
      end
    end

    it "freezes lines on approved and committed runs and refuses truncation" do
      line
      approve!
      refused(/certified_lines_frozen/) { line.update_columns(st_basic_amount: 1) }
      refused(/certified_lines_frozen/) { PayrollItemCertifiedLine.where(id: line.id).delete_all }
      refused(/locked once the pay period is approved/) { CertifiedPayrollTimeEntry.where(pay_period: run).delete_all }
      refused(/can't be truncated/) { ApplicationRecord.connection.execute("TRUNCATE payroll_item_certified_lines CASCADE") }
      certified_commit!(run, admin)
      refused(/certified_lines_frozen/) { line.update_columns(st_basic_amount: 1) }
    end

    it "cascades lines away when entries are replaced on a calculated run" do
      line
      CertifiedPayrollTimeEntry.where(pay_period: run).delete_all
      expect(PayrollItemCertifiedLine.where(payroll_item_id: item.id)).to be_empty
    end
  end

  describe "what frozen lines reference" do
    let(:wd_setup) { CertifiedPayroll::WageDeterminationSetup }

    it "lets a rate change while only calculated, and refuses update and delete once approved, as 409" do
      line
      carpenter_rate.update!(fringe_hourly_rate: "1.30")
      carpenter_rate.update!(fringe_hourly_rate: "1.25")
      approve!
      refused(/certified_rate_frozen/) { carpenter_rate.update!(basic_hourly_rate: "18.00") }
      refused(/certified_rate_frozen/) { carpenter_rate.destroy! }
      carpenter_rate.reload.touch # A write that leaves the rate, fringe and conformance flag alone passes.

      expect { wd_setup.destroy_rate!(rate: carpenter_rate, actor: admin) }
        .to raise_error(CertifiedPayroll::Setup::Conflict, CertifiedPayroll::WageDeterminationSetup::FROZEN_RATE)
    end

    it "allows the WD close when no frozen line works later and the document attach, and refuses other WD edits" do
      line
      approve!
      wd = j2.fetch(:wd)
      refused(/after that end date/) { wd.update_columns(ends_on: Date.new(2026, 6, 7)) }
      wd.update_columns(ends_on: Date.new(2026, 6, 8))
      wd.update_columns(source_document_storage_key: "certified_payroll/company_#{company.id}/wage_determinations/mod1.pdf",
        source_document_filename: "GU20260010-mod1.pdf", source_document_content_type: "application/pdf", source_document_byte_size: 1024,
        source_document_sha256: "a" * 64, source_document_uploaded_at: Time.current, source_document_uploaded_by_user_id: admin.id)
      refused(/certified_wd_frozen/) { wd.update_columns(construction_type: "building") }
      refused(/certified_wd_frozen/) { wd.update_columns(ends_on: Date.new(2026, 6, 20)) }
    end

    it "refuses removing a used layer (including an H-2B layer with no WD) and stranding a frozen line, as 409" do
      h2b = certified_layer!(j2.fetch(:project), admin, regime_key: "guam_h2b_ccpwr")
      expect(line.project_regime_ids).to contain_exactly(j2.fetch(:layer).id, h2b.id)
      expect(line.wage_determination_ids).to eq([ j2.fetch(:wd).id ])
      approve!
      refused(/certified_layer_frozen/) { h2b.destroy! }
      expect { CertifiedPayroll::Setup.remove_regime!(regime: h2b.reload, actor: admin) }
        .to raise_error(CertifiedPayroll::Setup::Conflict, "This layer was used on an approved payroll, so it can't be removed. Set an end date instead.")
      refused(/certified_layer_frozen/) { h2b.update_columns(effective_on: Date.new(2026, 6, 9)) }
      h2b.update_columns(ends_on: Date.new(2026, 12, 31))
    end

    it "returns 409 from a rate import that would change a frozen rate" do
      line
      approve!
      text = "classification,basic,fringe\nCARP,18.00,1.25\n"
      expect { CertifiedPayroll::WageDeterminationSetup.import_rates!(wage_determination: j2.fetch(:wd), actor: admin, text: text) }
        .to raise_error(CertifiedPayroll::Setup::Conflict)
    end
  end
end
