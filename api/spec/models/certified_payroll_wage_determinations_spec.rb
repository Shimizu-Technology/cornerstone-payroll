# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-0.4: wage determination revisions and
# their trade rates, with the tenant keys, date rules and guards the database
# enforces, and the two hand-off rules from CP-0.3: a layer holding a
# determination can't be deleted, and can't move its dates to leave one uncovered.
RSpec.describe "Certified payroll wage determinations and rates" do
  let(:company) { create(:company) }
  let(:other_company) { create(:company) }
  let(:actor) { create(:user, company: company, role: "org_admin") }
  let(:project) do
    CertifiedPayrollProject.create!(company: company, code: "GU20260002", name: "NDAA Building", contractor_role: "prime", created_by: actor)
  end
  let(:layer) do
    CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "federal_dbra",
      effective_on: Date.new(2026, 1, 1), created_by: actor)
  end

  def wd!(attrs = {})
    CertifiedPayrollWageDetermination.create!({
      company: company, project: project, project_regime: layer, wd_number: "GU20260002", modification_number: "0",
      wd_source_type: "sam_dba", effective_on: Date.new(2026, 1, 2), ends_on: Date.new(2026, 5, 31), created_by: actor
    }.merge(attrs))
  end

  def wd_new(attrs = {})
    CertifiedPayrollWageDetermination.new({
      company: company, project: project, project_regime: layer, wd_number: "GU20260002", modification_number: "0",
      wd_source_type: "sam_dba", effective_on: Date.new(2026, 1, 2), ends_on: Date.new(2026, 5, 31), created_by: actor
    }.merge(attrs))
  end

  def classification!(attrs = {})
    CertifiedPayrollClassification.create!({ company: company, code: "LAB", name: "Laborer: Common or General", created_by: actor }.merge(attrs))
  end

  def rate!(wd, classification = classification!, attrs = {})
    CertifiedPayrollWdRate.create!({
      company: company, wage_determination: wd, classification: classification, basic_hourly_rate: "11.45",
      fringe_hourly_rate: "0.00", created_by: actor
    }.merge(attrs))
  end

  def db_error(error_class = ActiveRecord::StatementInvalid, message = nil, &block)
    expect { ApplicationRecord.transaction(requires_new: true, &block) }.to raise_error(error_class, message)
  end

  describe CertifiedPayrollWageDetermination do
    it "holds a revision of a layer, then a later one, without touching the earlier one's rates" do
      mod0 = wd!(ends_on: Date.new(2026, 5, 17))
      carpenter = rate!(mod0, classification!(code: "CARP", name: "Carpenter (Form Work Only)"), basic_hourly_rate: "17.48", fringe_hourly_rate: "1.25")
      mod1 = wd!(modification_number: "1", effective_on: Date.new(2026, 5, 18), ends_on: nil)

      expect(layer.wage_determinations.order(:effective_on)).to eq([ mod0, mod1 ])
      expect(mod1).to have_attributes(label: "GU20260002 Mod 1", change_reason: "initial_award", document?: false, ends_on: nil)
      expect(carpenter.reload).to have_attributes(basic_hourly_rate: BigDecimal("17.48"), fringe_hourly_rate: BigDecimal("1.25"))
    end

    it "takes the kind of determination its regime layer takes, and none for the H-2B layer" do
      expect(described_class::SOURCE_BY_REGIME).to eq(CertifiedPayrollGuards::WD_SOURCE_BY_REGIME)
      sca = CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "govguam_5gca_5801",
        effective_on: Date.new(2026, 1, 1), created_by: actor)
      expect(wd_new(project_regime: sca, wd_number: "2015-5693", modification_number: "Rev 27", wd_source_type: "sam_sca_govguam")).to be_valid

      mismatched = wd_new(project_regime: sca, wd_source_type: "sam_dba")
      expect(mismatched).not_to be_valid
      expect(mismatched.errors[:wd_source_type].join).to include("doesn't match")
      db_error(ActiveRecord::StatementInvalid, /can't hold this kind of wage determination/) { mismatched.save!(validate: false) }

      h2b = CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "guam_h2b_ccpwr",
        effective_on: Date.new(2026, 1, 1), created_by: actor)
      none = wd_new(project_regime: h2b)
      expect(none).not_to be_valid
      expect(none.errors[:project_regime].join).to include("Guam CCPWR schedule")
      db_error(ActiveRecord::StatementInvalid, /can't hold this kind of wage determination/) { none.save!(validate: false) }
    end

    it "requires a number, a modification, a start date and a valid reason, source and construction type" do
      record = described_class.new(company: company, project: project, project_regime: layer, created_by: actor, wd_source_type: "x",
        construction_type: "bridge", change_reason: "because")
      expect(record).not_to be_valid
      expect(record.errors.attribute_names).to include(:wd_number, :modification_number, :effective_on, :wd_source_type, :construction_type, :change_reason)
    end

    it "reports control characters, long values and a bad web address as validation errors" do
      record = wd_new(wd_number: "GU\n1", modification_number: "M\t1", source_url: "ftp://example.com/wd.pdf")
      expect(record).not_to be_valid
      expect(record.errors[:wd_number].join).to include("control characters")
      expect(record.errors[:modification_number].join).to include("control characters")
      expect(record.errors[:source_url].join).to include("http")
      expect(wd_new(wd_number: "G" * 81)).not_to be_valid
      expect(wd_new(source_url: "https://sam.gov/wage-determination/GU20260002/0")).to be_valid
      db_error(ActiveRecord::StatementInvalid, /certified_payroll_wds_source_url_check/) { wd!.update_columns(source_url: "javascript:alert(1)") }
    end

    it "keeps a revision inside its layer's dates" do
      bounded = CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "govguam_ch55",
        effective_on: Date.new(2026, 3, 1), ends_on: Date.new(2026, 9, 30), created_by: actor)
      attrs = { project_regime: bounded, wd_source_type: "gdol_ch55", wd_number: "CH55-1" }

      early = wd_new(attrs.merge(effective_on: Date.new(2026, 2, 28)))
      expect(early).not_to be_valid
      expect(early.errors[:effective_on].join).to include("before this regime layer starts (2026-03-01)")
      late = wd_new(attrs.merge(effective_on: Date.new(2026, 10, 1)))
      expect(late).not_to be_valid
      expect(late.errors[:effective_on].join).to include("after this regime layer ends")
      past_end = wd_new(attrs.merge(effective_on: Date.new(2026, 4, 1), ends_on: Date.new(2026, 10, 1)))
      expect(past_end).not_to be_valid
      expect(past_end.errors[:ends_on].join).to include("after this regime layer ends")
      [ early, late, past_end ].each { |record| db_error(ActiveRecord::StatementInvalid, /must fall inside its regime layer/) { record.save!(validate: false) } }

      # An open-ended revision runs to the end of a bounded layer.
      expect(wd_new(attrs.merge(effective_on: Date.new(2026, 4, 1)))).to be_valid
      expect(wd_new(attrs.merge(effective_on: Date.new(2026, 3, 1), ends_on: Date.new(2026, 9, 30)))).to be_valid
    end

    it "refuses two revisions applying on the same date, in the model and the database, but allows adjacent ones" do
      wd!(ends_on: Date.new(2026, 5, 17))
      overlap = wd_new(modification_number: "1", effective_on: Date.new(2026, 5, 17))
      expect(overlap).not_to be_valid
      expect(overlap.errors[:effective_on].join).to include("overlaps GU20260002 Mod 0, which applies from 2026-01-02 to 2026-05-17")
      db_error(ActiveRecord::StatementInvalid, /certified_payroll_wds_no_overlap/) { overlap.save!(validate: false) }

      expect(wd_new(modification_number: "1", effective_on: Date.new(2026, 5, 18))).to be_valid
      wd!(modification_number: "1", effective_on: Date.new(2026, 5, 18), ends_on: nil)
      open_ended = wd_new(modification_number: "2", effective_on: Date.new(2026, 8, 1), ends_on: nil)
      expect(open_ended).not_to be_valid
      expect(open_ended.errors[:effective_on].join).to include("overlaps GU20260002 Mod 1")
    end

    it "keeps one record per number and modification on a layer, ignoring case, but not across layers" do
      wd!(modification_number: "Rev 27", ends_on: Date.new(2026, 3, 31))
      same = wd_new(wd_number: "gu20260002", modification_number: "rev 27", effective_on: Date.new(2026, 6, 1), ends_on: nil)
      expect(same).not_to be_valid
      expect(same.errors[:modification_number].join).to include("already recorded")
      db_error(ActiveRecord::RecordNotUnique, /idx_certified_payroll_wds_revision/) { same.save!(validate: false) }

      layer.update!(ends_on: Date.new(2026, 12, 31))
      later = CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "federal_dbra",
        effective_on: Date.new(2027, 1, 1), created_by: actor)
      expect(wd_new(project_regime: later, modification_number: "Rev 27", effective_on: Date.new(2027, 1, 2), ends_on: nil)).to be_valid
    end

    it "refuses a date it can't read instead of treating it as no date" do
      %w[not-a-date 2026-13-45 05/18/2026].each do |text|
        record = wd_new(ends_on: text)
        expect(record).not_to be_valid, -> { "expected #{text.inspect} to be refused" }
        expect(record.errors[:ends_on].join).to include("isn't a valid date")
      end
      record = wd_new(effective_on: "tomorrow")
      expect(record).not_to be_valid
      expect(record.errors[:effective_on].join).to include("isn't a valid date")
      expect(wd_new(ends_on: [ "2026-05-31" ])).not_to be_valid

      # Null and a blank string both mean no end date, and a real date text is read as a date.
      expect(wd_new(ends_on: nil)).to be_valid
      expect(wd_new(ends_on: "")).to be_valid
      expect(wd_new(ends_on: "2026-05-31").ends_on).to eq(Date.new(2026, 5, 31))
    end

    it "keeps the end date after the start" do
      record = wd_new(ends_on: Date.new(2026, 1, 1))
      expect(record).not_to be_valid
      expect(record.errors[:ends_on].join).to include("before the revision takes effect")
      db_error(ActiveRecord::StatementInvalid, /certified_payroll_wds_range_check/) { record.save!(validate: false) }
    end

    it "keeps a revision on its own company's layer and project" do
      other_actor = create(:user, company: other_company)
      other_project = CertifiedPayrollProject.create!(company: other_company, code: "OTHER", name: "Other", contractor_role: "prime", created_by: other_actor)
      foreign = wd_new(company: other_company, created_by: other_actor, project: other_project)
      expect(foreign).not_to be_valid
      expect(foreign.errors[:project_regime].join).to include("isn't one of this company's regime layers")
      # The guard trigger answers before the foreign key does, so the foreign key is a second line of defence.
      db_error(ActiveRecord::StatementInvalid, /belongs to a regime layer of its own project/) { foreign.save!(validate: false) }

      wrong_project = CertifiedPayrollProject.create!(company: company, code: "SECOND", name: "Second", contractor_role: "prime", created_by: actor)
      mismatch = wd_new(project: wrong_project)
      expect(mismatch).not_to be_valid
      expect(mismatch.errors[:project_regime].join).to include("different project")
      db_error(ActiveRecord::StatementInvalid, /belongs to a regime layer of its own project/) { mismatch.save!(validate: false) }
    end

    it "is kept, never deleted or truncated, and keeps its project, layer and creator" do
      record = wd!
      expect { record.destroy }.not_to change(described_class, :count)
      # CP-1.8a: the retention lock decides a delete (held while the project has no completion date).
      db_error(ActiveRecord::StatementInvalid, /certified_retention_locked/) { described_class.where(id: record.id).delete_all }
      db_error(ActiveRecord::StatementInvalid, /certified_payroll_wage_determinations are kept, never deleted/) do
        ApplicationRecord.connection.execute("TRUNCATE certified_payroll_wage_determinations CASCADE")
      end
      other_layer = CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "govguam_ch55",
        effective_on: Date.new(2026, 1, 1), created_by: actor)
      db_error(ActiveRecord::StatementInvalid, /keeps its project, regime layer and creator/) { record.update_columns(project_regime_id: other_layer.id) }
      db_error(ActiveRecord::StatementInvalid, /keeps its project, regime layer and creator/) { record.update_columns(created_by_user_id: create(:user, company: company).id) }
      db_error(ActiveRecord::StatementInvalid, /keeps its project, regime layer and creator/) { record.update_columns(company_id: other_company.id) }
      expect(record.reload.wd_number).to eq("GU20260002")
    end

    it "enforces the value rules in the database, not only the model" do
      record = wd!
      {
        "certified_payroll_wds_number_shape" => { wd_number: " padded " },
        "certified_payroll_wds_modification_shape" => { modification_number: "" },
        "certified_payroll_wds_construction_type_check" => { construction_type: "bridge" },
        "certified_payroll_wds_change_reason_check" => { change_reason: "because" }
      }.each do |constraint, change|
        db_error(ActiveRecord::StatementInvalid, /#{constraint}/) { record.update_columns(change) }
      end
    end

    it "stores the document fields all together or not at all" do
      record = wd!
      document = {
        source_document_storage_key: "certified_payroll/company_1/wage_determinations/2026/12/a.pdf", source_document_filename: "GU20260002.pdf",
        source_document_content_type: "application/pdf", source_document_byte_size: 1234, source_document_sha256: "a" * 64,
        source_document_uploaded_at: Time.current, source_document_uploaded_by_user_id: actor.id
      }
      record.update!(document)
      expect(record.reload).to be_document

      db_error(ActiveRecord::StatementInvalid, /certified_payroll_wds_document_check/) { record.update_columns(source_document_filename: nil) }
      db_error(ActiveRecord::StatementInvalid, /certified_payroll_wds_document_check/) { record.update_columns(source_document_sha256: "xyz") }
      db_error(ActiveRecord::StatementInvalid, /certified_payroll_wds_document_check/) { record.update_columns(source_document_content_type: "image/png") }
      db_error(ActiveRecord::StatementInvalid, /certified_payroll_wds_document_check/) { record.update_columns(source_document_byte_size: 11.megabytes) }
      %i[source_document_sha256 source_document_byte_size source_document_content_type].each do |column|
        db_error(ActiveRecord::StatementInvalid, /certified_payroll_wds_document_check/) { record.update_columns(column => nil) }
      end
      db_error(ActiveRecord::RecordNotUnique, /idx_certified_payroll_wds_document_key/) do
        wd!(modification_number: "1", effective_on: Date.new(2026, 6, 1), ends_on: nil).update_columns(document.merge(source_document_uploaded_at: Time.current))
      end
    end
  end

  describe CertifiedPayrollWdRate do
    let(:wd) { wd! }

    it "holds a basic and fringe rate per trade, defaulting the fringe to zero" do
      rate = described_class.create!(company: company, wage_determination: wd, classification: classification!, basic_hourly_rate: "11.45", created_by: actor)
      expect(rate.reload).to have_attributes(basic_hourly_rate: BigDecimal("11.45"), fringe_hourly_rate: BigDecimal("0"),
        is_conformance: false, conformance_sf1444_status: "none", conformance_retroactive_from: nil)
      expect(wd.rates).to contain_exactly(rate)
    end

    it "allows one rate per trade on a revision, but the same trade on another revision" do
      trade = classification!
      rate!(wd, trade)
      duplicate = described_class.new(company: company, wage_determination: wd, classification: trade, basic_hourly_rate: "12", created_by: actor)
      expect(duplicate).not_to be_valid
      expect(duplicate.errors[:classification_id].join).to include("already has a rate")
      db_error(ActiveRecord::RecordNotUnique, /idx_certified_payroll_wd_rates_trade/) { duplicate.save!(validate: false) }

      later = wd!(modification_number: "1", effective_on: Date.new(2026, 6, 1), ends_on: nil)
      expect { rate!(later, trade, basic_hourly_rate: "12.00") }.to change(described_class, :count).by(1)
    end

    it "requires a positive basic rate, a non-negative fringe, and at most four decimals" do
      trade = classification!
      {
        { basic_hourly_rate: "0" } => :basic_hourly_rate, { basic_hourly_rate: "-1" } => :basic_hourly_rate,
        { basic_hourly_rate: "10001" } => :basic_hourly_rate, { basic_hourly_rate: nil } => :basic_hourly_rate,
        { fringe_hourly_rate: "-0.01" } => :fringe_hourly_rate, { fringe_hourly_rate: "10001" } => :fringe_hourly_rate,
        { basic_hourly_rate: "11.45678" } => :basic_hourly_rate, { fringe_hourly_rate: "1.23456" } => :fringe_hourly_rate
      }.each do |change, attribute|
        record = described_class.new({ company: company, wage_determination: wd, classification: trade, basic_hourly_rate: "11.45", created_by: actor }.merge(change))
        expect(record).not_to be_valid, -> { "expected #{change} to be invalid" }
        expect(record.errors.attribute_names).to include(attribute)
      end
      expect(described_class.new(company: company, wage_determination: wd, classification: trade, basic_hourly_rate: "17.4825",
        fringe_hourly_rate: "1.2500", created_by: actor)).to be_valid
      record = rate!(wd, trade)
      db_error(ActiveRecord::StatementInvalid, /certified_payroll_wd_rates_basic_check/) { record.update_columns(basic_hourly_rate: 0) }
      db_error(ActiveRecord::StatementInvalid, /certified_payroll_wd_rates_fringe_check/) { record.update_columns(fringe_hourly_rate: -1) }
    end

    it "keeps the conformance fields consistent" do
      trade = classification!
      plain = described_class.new(company: company, wage_determination: wd, classification: trade, basic_hourly_rate: "11", created_by: actor,
        conformance_sf1444_status: "pending_dol", conformance_retroactive_from: Date.new(2026, 1, 2))
      expect(plain).not_to be_valid
      expect(plain.errors.attribute_names).to include(:conformance_sf1444_status, :conformance_retroactive_from)
      db_error(ActiveRecord::StatementInvalid, /certified_payroll_wd_rates_conformance_check/) { plain.save!(validate: false) }

      conformed = rate!(wd, trade, is_conformance: true, conformance_sf1444_status: "pending_dol", conformance_retroactive_from: Date.new(2026, 1, 2))
      expect(conformed.reload).to have_attributes(is_conformance: true, conformance_sf1444_status: "pending_dol")
      expect(conformed.tap { |record| record.conformance_sf1444_status = "maybe" }).not_to be_valid
      db_error(ActiveRecord::StatementInvalid, /certified_payroll_wd_rates_conformance_status_check/) { conformed.update_columns(conformance_sf1444_status: "maybe") }
    end

    it "refuses a retroactive date it can't read" do
      trade = classification!
      record = described_class.new(company: company, wage_determination: wd, classification: trade, basic_hourly_rate: "11", created_by: actor,
        is_conformance: true, conformance_sf1444_status: "pending_dol", conformance_retroactive_from: "someday")
      expect(record).not_to be_valid
      expect(record.errors[:conformance_retroactive_from].join).to include("isn't a valid date")
      [ true, 42, "infinity", "-infinity" ].each do |odd|
        expect(described_class.new(company: company, wage_determination: wd, classification: trade, basic_hourly_rate: "11", created_by: actor,
          is_conformance: true, conformance_sf1444_status: "pending_dol", conformance_retroactive_from: odd)).not_to be_valid, -> { "expected #{odd.inspect} to be refused" }
      end
    end

    it "takes only this company's classifications and an active one for a new rate" do
      foreign = CertifiedPayrollClassification.create!(company: other_company, code: "X", name: "X", created_by: create(:user, company: other_company))
      record = described_class.new(company: company, wage_determination: wd, classification: foreign, basic_hourly_rate: "11", created_by: actor)
      expect(record).not_to be_valid
      expect(record.errors[:classification].join).to include("isn't one of this company's classifications")
      db_error(ActiveRecord::InvalidForeignKey, /fk_certified_payroll_wd_rates_classification/) { record.save!(validate: false) }

      archived = classification!(code: "OLD", name: "Old trade")
      existing = rate!(wd, archived)
      archived.update!(status: "archived", archived_at: Time.current, archived_by: actor)
      expect(described_class.new(company: company, wage_determination: wd!(modification_number: "1", effective_on: Date.new(2026, 6, 1), ends_on: nil),
        classification: archived, basic_hourly_rate: "11", created_by: actor)).not_to be_valid
      expect(existing.reload.update(basic_hourly_rate: "12")).to be(true)
    end

    it "keeps a rate on its own company's revision" do
      other_actor = create(:user, company: other_company)
      record = described_class.new(company: other_company, wage_determination: wd, classification: classification!, basic_hourly_rate: "11", created_by: other_actor)
      expect(record).not_to be_valid
      db_error(ActiveRecord::InvalidForeignKey, /fk_certified_payroll_wd_rates_/) { record.save!(validate: false) }
    end

    it "keeps its revision and classification, can't be truncated, and can be removed" do
      record = rate!(wd)
      db_error(ActiveRecord::StatementInvalid, /keeps its determination and classification/) { record.update_columns(classification_id: classification!(code: "B", name: "B").id) }
      db_error(ActiveRecord::StatementInvalid, /keeps its determination and classification/) { record.update_columns(wage_determination_id: wd!(modification_number: "1", effective_on: Date.new(2026, 6, 1), ends_on: nil).id) }
      db_error(ActiveRecord::StatementInvalid, /cannot be truncated/) { ApplicationRecord.connection.execute("TRUNCATE certified_payroll_wd_rates") }
      expect { record.destroy! }.to change(described_class, :count).by(-1)
    end

    it "keeps a revision that has rates: the foreign key refuses what the trigger would also refuse" do
      rate!(wd)
      expect(wd.destroy).to be(false)
      expect(CertifiedPayrollWageDetermination.where(id: wd.id)).to exist
    end
  end

  # The CP-0.3 hand-off (BUILD_PLAN.md CP-0.4): nothing referenced a regime layer
  # until now, so it could be removed or have its dates changed freely.
  describe "the regime layer's hand-off rules" do
    let!(:mod0) { wd!(ends_on: Date.new(2026, 5, 17)) }
    let!(:mod1) { wd!(modification_number: "1", effective_on: Date.new(2026, 5, 18), ends_on: nil) }

    it "can't be deleted once it has a wage determination: the foreign key refuses it" do
      db_error(ActiveRecord::InvalidForeignKey, /fk_certified_payroll_wds_regime/) { layer.destroy! }
      db_error(ActiveRecord::InvalidForeignKey, /fk_certified_payroll_wds_regime/) { CertifiedPayrollProjectRegime.where(id: layer.id).delete_all }
      expect(CertifiedPayrollProjectRegime.where(id: layer.id)).to exist
    end

    it "can be deleted again when it has none, and a sibling layer without determinations changes freely" do
      empty = CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "govguam_ch55",
        effective_on: Date.new(2026, 1, 1), created_by: actor)
      empty.update!(effective_on: Date.new(2026, 2, 1), ends_on: Date.new(2026, 3, 1))
      expect { empty.destroy! }.to change(CertifiedPayrollProjectRegime, :count).by(-1)
    end

    it "can't start after one of its determinations takes effect" do
      layer.effective_on = Date.new(2026, 1, 3)
      expect(layer).not_to be_valid
      expect(layer.errors[:effective_on].join).to include("can't be after 2026-01-02, when GU20260002 Mod 0 takes effect")
      expect(layer.reload.effective_on).to eq(Date.new(2026, 1, 1))
    end

    it "can start earlier or on the same day as its first determination" do
      layer.update!(effective_on: Date.new(2025, 12, 1))
      layer.update!(effective_on: Date.new(2026, 1, 2))
      expect(layer.reload.effective_on).to eq(Date.new(2026, 1, 2))
    end

    it "can't end before a determination starts or ends, but can end later or on the last day" do
      # mod1 is open-ended and starts 2026-05-18, so the layer must run past that day.
      layer.ends_on = Date.new(2026, 5, 17)
      expect(layer).not_to be_valid
      expect(layer.errors[:ends_on].join).to include("can't be before GU20260002 Mod 1 is over (from 2026-05-18)")

      layer.ends_on = Date.new(2026, 5, 18)
      expect(layer).to be_valid
      layer.save!
      layer.update!(ends_on: Date.new(2026, 12, 31))

      # A revision with its own end date can't outlast the layer.
      mod1.update!(ends_on: Date.new(2026, 12, 31))
      layer.reload.ends_on = Date.new(2026, 12, 30)
      expect(layer).not_to be_valid
      expect(layer.errors[:ends_on].join).to include("2026-05-18 to 2026-12-31")
      layer.ends_on = Date.new(2026, 12, 31)
      expect(layer).to be_valid
    end

    it "lets an open-ended determination run to a layer end date set later" do
      layer.update!(ends_on: Date.new(2026, 12, 31))
      expect(layer.reload.ends_on).to eq(Date.new(2026, 12, 31))
      expect(mod1.reload.ends_on).to be_nil
    end

    it "is refused in the database too, so a path that skips the model can't leave a determination uncovered" do
      db_error(ActiveRecord::StatementInvalid, /must keep covering its wage determinations \(GU20260002 mod 0\)/) do
        layer.update_columns(effective_on: Date.new(2026, 1, 3))
      end
      db_error(ActiveRecord::StatementInvalid, /must keep covering its wage determinations \(GU20260002 mod 1\)/) do
        layer.update_columns(ends_on: Date.new(2026, 5, 17))
      end
      db_error(ActiveRecord::StatementInvalid, /must keep covering/) do
        ApplicationRecord.connection.execute("UPDATE certified_payroll_project_regimes SET ends_on = '2026-03-01' WHERE id = #{layer.id}")
      end
      # Only a revision's own end date can refuse this one: both revisions still start inside the layer.
      layer.reload
      mod1.reload.update!(ends_on: Date.new(2026, 12, 31))
      db_error(ActiveRecord::StatementInvalid, /must keep covering its wage determinations \(GU20260002 mod 1\)/) do
        layer.update_columns(ends_on: Date.new(2026, 12, 30))
      end
      layer.update_columns(effective_on: Date.new(2025, 6, 1), ends_on: Date.new(2027, 6, 1))
      expect(layer.reload).to have_attributes(effective_on: Date.new(2025, 6, 1), ends_on: Date.new(2027, 6, 1))
      layer.update_columns(paid_holidays_per_year_required: 3)
    end
  end

  it "installs the guards in the integrity snapshot, so a schema load restores them" do
    expect(DatabaseIntegrity.verify!(ApplicationRecord.connection)).to be(true)
    snapshot = DatabaseIntegrity.snapshot_sql
    CertifiedPayrollGuards::WD_TRIGGER_FUNCTION_NAMES.each do |name|
      expect(snapshot).to include("CREATE OR REPLACE FUNCTION #{name}()")
      expect(DatabaseIntegrity::FUNCTION_ATTRIBUTES).to include(name => CertifiedPayrollGuards::TRIGGER_FUNCTION_ATTRIBUTES)
    end
    expect(snapshot).to include("CREATE TRIGGER #{CertifiedPayrollGuards::REGIME_COVERAGE_TRIGGER}")
  end
end
