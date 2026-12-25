# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-0.3: projects, layered regimes and
# classifications, with the tenant keys, unique codes and archive-only guards
# the database enforces.
RSpec.describe "Certified payroll projects, regimes and classifications" do
  let(:company) { create(:company) }
  let(:other_company) { create(:company) }
  let(:actor) { create(:user, company: company, role: "org_admin") }
  let(:site) { TimekeepingSite.create!(company: company, name: "Harbor Yard", created_by_user: actor) }
  let(:category) { TimekeepingWorkCategory.create!(company: company, name: "Carpentry", created_by_user: actor) }

  def project!(attrs = {})
    CertifiedPayrollProject.create!({ company: company, code: "GU20260002", name: "NDAA Building", contractor_role: "prime", created_by: actor }.merge(attrs))
  end

  def classification!(attrs = {})
    CertifiedPayrollClassification.create!({ company: company, code: "CARP", name: "Carpenter (Form Work Only)", created_by: actor }.merge(attrs))
  end

  def regime!(project, attrs = {})
    CertifiedPayrollProjectRegime.create!({ company: company, project: project, regime_key: "federal_dbra", effective_on: Date.new(2026, 1, 2), created_by: actor }.merge(attrs))
  end

  def db_error(error_class = ActiveRecord::StatementInvalid, message = nil, &block)
    expect { ApplicationRecord.transaction(requires_new: true, &block) }.to raise_error(error_class, message)
  end

  describe CertifiedPayrollProject do
    it "starts with the conservative line settings from SR-02 and SR-08 and a WH-347 channel" do
      project = project!

      expect(project).to have_attributes(
        status: "active", weighted_ot_floor_mode: "per_classification_wd_floor",
        excess_cash_fringe_ot_treatment: "include_full_cash_rate", ccpwr_offsets_fringe: false,
        submission_channel: "wh347_pdf", requires_no_work_reports: false, cwhssa_applicable: true,
        next_payroll_sequence_number: 1
      )
      expect(project.regimes).to be_empty
    end

    it "reports line breaks and other control characters in the code or name as validation errors, not database errors" do
      project = described_class.new(company: company, code: "GU\n1", name: "Tab\there", contractor_role: "prime", created_by: actor)
      expect(project).not_to be_valid
      expect(project.errors[:code].join).to include("control characters")
      expect(project.errors[:name].join).to include("control characters")
    end

    it "requires a code, a name and an explicit prime or subcontractor role" do
      project = described_class.new(company: company, created_by: actor)
      expect(project).not_to be_valid
      expect(project.errors.attribute_names).to include(:code, :name, :contractor_role)
    end

    it "keeps codes unique per company, ignoring case and spaces, but not across companies" do
      project!(code: "GU20260002")
      duplicate = described_class.new(company: company, code: " gu20260002 ", name: "Again", contractor_role: "prime", created_by: actor)
      expect(duplicate).not_to be_valid
      expect(duplicate.errors[:code].join).to include("already used")
      expect(described_class.new(company: other_company, code: "GU20260002", name: "Mine", contractor_role: "prime",
        created_by: create(:user, company: other_company))).to be_valid
    end

    it "lets one active project use a job site, and a completed one keeps its link" do
      first = project!(code: "A", timekeeping_site_id: site.id)
      second = described_class.new(company: company, code: "B", name: "B", contractor_role: "prime", created_by: actor, timekeeping_site_id: site.id)
      expect(second).not_to be_valid
      expect(second.errors[:timekeeping_site_id].join).to include("another active project")

      first.update!(status: "completed")
      expect(second).to be_valid
    end

    it "refuses a job site from another company" do
      foreign_site = TimekeepingSite.create!(company: other_company, name: "Elsewhere", created_by_user: create(:user, company: other_company))
      project = described_class.new(company: company, code: "A", name: "A", contractor_role: "prime", created_by: actor, timekeeping_site_id: foreign_site.id)
      expect(project).not_to be_valid
      expect(project.errors[:timekeeping_site].join).to include("isn't one of this company's job sites")
      expect { ApplicationRecord.transaction(requires_new: true) { project.save!(validate: false) } }
        .to raise_error(ActiveRecord::InvalidForeignKey, /fk_certified_payroll_projects_site/)
    end

    it "limits subcontract details to a subcontractor and keeps completion after the start" do
      prime = described_class.new(company: company, code: "A", name: "A", contractor_role: "prime", created_by: actor,
        subcontract_number: "SC-1", starts_on: Date.new(2026, 3, 1), prime_contract_completed_on: Date.new(2026, 2, 1))
      expect(prime).not_to be_valid
      expect(prime.errors.attribute_names).to include(:subcontract_number, :prime_contract_completed_on)

      sub = prime.dup.tap { |copy| copy.contractor_role = "subcontractor"; copy.prime_contract_completed_on = Date.new(2027, 1, 1) }
      expect(sub).to be_valid
    end

    it "validates the setting values and the sequence number" do
      project = described_class.new(company: company, code: "A", name: "A", contractor_role: "prime", created_by: actor,
        weighted_ot_floor_mode: "never", excess_cash_fringe_ot_treatment: "maybe", submission_channel: "fax",
        next_payroll_sequence_number: 0)
      expect(project).not_to be_valid
      expect(project.errors.attribute_names).to include(:weighted_ot_floor_mode, :excess_cash_fringe_ot_treatment,
        :submission_channel, :next_payroll_sequence_number)
    end

    it "enforces the same rules in the database, not only the model" do
      project = project!
      {
        "certified_payroll_projects_status_check" => { status: "paused" },
        "certified_payroll_projects_contractor_role_check" => { contractor_role: "owner" },
        "certified_payroll_projects_ot_floor_mode_check" => { weighted_ot_floor_mode: "x" },
        "certified_payroll_projects_excess_cash_check" => { excess_cash_fringe_ot_treatment: "x" },
        "certified_payroll_projects_submission_channel_check" => { submission_channel: "x" },
        "certified_payroll_projects_sequence_positive" => { next_payroll_sequence_number: 0 },
        "certified_payroll_projects_code_shape" => { code: " padded " },
        "certified_payroll_projects_name_shape" => { name: "" },
        "certified_payroll_projects_archival_check" => { status: "archived" }
      }.each do |constraint, change|
        db_error(ActiveRecord::StatementInvalid, /#{constraint}/) { project.update_columns(change) }
      end
    end

    it "is archived, never deleted, and keeps its company and creator" do
      project = project!
      expect { project.destroy }.not_to change(described_class, :count)
      expect(project.errors).to be_empty
      # CP-1.8a: the retention lock decides a project delete (held while it has no completion date).
      db_error(ActiveRecord::StatementInvalid, /certified_retention_locked/) { described_class.where(id: project.id).delete_all }
      db_error(ActiveRecord::StatementInvalid, /keep their company and creator/) { project.update_columns(company_id: other_company.id) }
      db_error(ActiveRecord::StatementInvalid, /keep their company and creator/) { project.update_columns(created_by_user_id: create(:user, company: company).id) }
      db_error(ActiveRecord::StatementInvalid, /archived, never deleted/) { ApplicationRecord.connection.execute("TRUNCATE certified_payroll_projects CASCADE") }
      expect(project.reload.code).to eq("GU20260002")
    end
  end

  describe CertifiedPayrollProjectRegime do
    # Databases built from schema.rb get the version 1 rows from the seed file.
    before { load Rails.root.join("db/seeds/certified_payroll_rule_sets.rb") }

    let(:project) { project! }

    it "lets a project hold zero, one or several layers, including two different regimes at once" do
      expect(project.regimes).to be_empty
      regime!(project)
      regime!(project, regime_key: "govguam_5gca_5801")
      expect(project.regimes.reload.pluck(:regime_key)).to contain_exactly("federal_dbra", "govguam_5gca_5801")
    end

    it "defaults the paid-holiday requirement from the rule library for every regime" do
      expect(described_class.default_paid_holidays("govguam_5gca_5801", on: Date.new(2026, 6, 1))).to eq(10)
      expect(described_class.default_paid_holidays("federal_dbra", on: Date.new(2026, 6, 1))).to eq(0)
      expect(described_class.default_paid_holidays("govguam_ch55", on: Date.new(2026, 6, 1))).to eq(0)
    end

    it "uses the version in effect today for a layer that began before the first rule-set version" do
      expect(described_class.default_paid_holidays("govguam_5gca_5801", on: Date.new(2024, 3, 1))).to eq(10)
    end

    it "refuses to guess when the library has a gap at the date, even though a later version exists today" do
      CertifiedPayrollRuleSet.where(regime_key: "govguam_5gca_5801").update_all(effective_to: Date.new(2026, 12, 31))

      expect(described_class.default_paid_holidays("govguam_5gca_5801", on: Date.new(2026, 6, 1))).to eq(10)
      expect { described_class.default_paid_holidays("govguam_5gca_5801", on: Date.new(2027, 1, 1)) }
        .to raise_error(CertifiedPayroll::Rules::NotFound)
    end

    it "rejects an overlapping layer of the same regime, in the model and the database" do
      regime!(project, effective_on: Date.new(2026, 1, 1), ends_on: Date.new(2026, 6, 30))
      overlap = described_class.new(company: company, project: project, regime_key: "federal_dbra", effective_on: Date.new(2026, 6, 30),
        created_by: actor)
      expect(overlap).not_to be_valid
      expect(overlap.errors[:effective_on].join).to include("overlaps")
      db_error(ActiveRecord::StatementInvalid, /certified_payroll_project_regimes_no_overlap/) { overlap.save!(validate: false) }

      expect(described_class.new(company: company, project: project, regime_key: "federal_dbra", effective_on: Date.new(2026, 7, 1),
        created_by: actor)).to be_valid
      expect(described_class.new(company: company, project: project, regime_key: "govguam_ch55", effective_on: Date.new(2026, 6, 1),
        created_by: actor)).to be_valid
    end

    it "keeps the end date after the start" do
      layer = described_class.new(company: company, project: project, regime_key: "federal_dbra", effective_on: Date.new(2026, 1, 1),
        ends_on: Date.new(2025, 12, 31), created_by: actor)
      expect(layer).not_to be_valid
      expect(layer.errors.attribute_names).to include(:ends_on)
      db_error(ActiveRecord::StatementInvalid, /certified_payroll_project_regimes_range_check/) { layer.save!(validate: false) }
    end

    it "keeps a layer on its own company's project" do
      foreign = described_class.new(company: other_company, project: project, regime_key: "federal_dbra", effective_on: Date.new(2026, 1, 1),
        created_by: create(:user, company: other_company))
      expect(foreign).not_to be_valid
      db_error(ActiveRecord::InvalidForeignKey, /fk_certified_payroll_project_regimes_project/) { foreign.save!(validate: false) }
    end

    it "keeps its project and regime after creation but can be ended, edited, or removed while unused" do
      layer = regime!(project)
      db_error(ActiveRecord::StatementInvalid, /keeps its project and regime/) { layer.update_columns(regime_key: "govguam_ch55") }
      other_project = project!(code: "OTHER")
      layer.reload
      db_error(ActiveRecord::StatementInvalid, /keeps its project and regime/) { layer.update_columns(project_id: other_project.id) }
      layer.reload.update!(ends_on: Date.new(2026, 12, 31))
      # CASCADE because the wage determination table (CP-0.4) now references the layers.
      db_error(ActiveRecord::StatementInvalid, /certified_payroll_project_regimes cannot be truncated/) do
        ApplicationRecord.connection.execute("TRUNCATE certified_payroll_project_regimes CASCADE")
      end
      expect { layer.destroy! }.to change(described_class, :count).by(-1)
    end

    it "keeps a project that has layers: the foreign key refuses the delete the trigger would also refuse" do
      regime!(project)
      expect(project.destroy).to be(false)
      expect(described_class.where(project_id: project.id).count).to eq(1)
    end
  end

  describe CertifiedPayrollClassification do
    it "keeps codes unique per company and active names unique, and lets an archived name be reused" do
      first = classification!
      expect(described_class.new(company: company, code: "carp", name: "Other", created_by: actor)).not_to be_valid
      expect(described_class.new(company: company, code: "CARP2", name: "carpenter (form work only)", created_by: actor)).not_to be_valid

      first.update!(status: "archived", archived_at: Time.current, archived_by: actor)
      expect(described_class.new(company: company, code: "CARP2", name: "Carpenter (Form Work Only)", created_by: actor)).to be_valid
      expect(described_class.new(company: company, code: "CARP", name: "Reused code", created_by: actor)).not_to be_valid
    end

    it "reports control characters in the code or name as validation errors" do
      record = described_class.new(company: company, code: "C\rD", name: "Line\nbreak", created_by: actor)
      expect(record).not_to be_valid
      expect(record.errors[:code].join).to include("control characters")
      expect(record.errors[:name].join).to include("control characters")
    end

    it "maps a clock-in work category to at most one active classification" do
      classification!(timekeeping_work_category_id: category.id)
      other = described_class.new(company: company, code: "FRAME", name: "Framer", timekeeping_work_category_id: category.id, created_by: actor)
      expect(other).not_to be_valid
      expect(other.errors[:timekeeping_work_category_id].join).to include("already maps")
      db_error(ActiveRecord::RecordNotUnique, /idx_certified_payroll_classifications_active_category/) { other.save!(validate: false) }
    end

    it "refuses a work category from another company" do
      foreign = TimekeepingWorkCategory.create!(company: other_company, name: "Elsewhere", created_by_user: create(:user, company: other_company))
      record = described_class.new(company: company, code: "X", name: "X", timekeeping_work_category_id: foreign.id, created_by: actor)
      expect(record).not_to be_valid
      db_error(ActiveRecord::InvalidForeignKey, /fk_certified_payroll_classifications_category/) { record.save!(validate: false) }
    end

    it "is archived, never deleted, and keeps its company and creator" do
      record = classification!
      expect { record.destroy }.not_to change(described_class, :count)
      db_error(ActiveRecord::StatementInvalid, /archived, never deleted/) { described_class.where(id: record.id).delete_all }
      db_error(ActiveRecord::StatementInvalid, /keep their company and creator/) { record.update_columns(company_id: other_company.id) }
      db_error(ActiveRecord::StatementInvalid, /archived, never deleted/) { ApplicationRecord.connection.execute("TRUNCATE certified_payroll_classifications CASCADE") }
      db_error(ActiveRecord::StatementInvalid, /certified_payroll_classifications_archival_check/) { record.update_columns(status: "archived") }
    end
  end

  it "installs the guards in the integrity snapshot, so a schema load restores them" do
    expect(DatabaseIntegrity.verify!(ApplicationRecord.connection)).to be(true)
    snapshot = DatabaseIntegrity.snapshot_sql
    CertifiedPayrollGuards::PROJECT_TRIGGER_FUNCTION_NAMES.each do |name|
      expect(snapshot).to include("CREATE OR REPLACE FUNCTION #{name}()")
      expect(DatabaseIntegrity::FUNCTION_ATTRIBUTES).to include(name => CertifiedPayrollGuards::TRIGGER_FUNCTION_ATTRIBUTES)
    end
  end
end
