# frozen_string_literal: true

require "rails_helper"

# W-B1: lunch-only default, company break types with the federal pay rule,
# and the meal_relief_question toggle on the client break settings.
RSpec.describe Timekeeping::BreakTypes do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, role: "org_admin") }
  let(:authorize) { ->(locked) { actor if locked == company } }

  def in_company(&block)
    TenantScope.with_company(company.id, &block)
  end

  def save(types, version)
    in_company { described_class.save!(company: company, break_types: types, expected_version: version, authorize: authorize) }
  end

  it "offers lunch only by default, as a built-in option the clients can send back" do
    in_company do
      options = described_class.options(company).map(&:as_json)
      expect(options.map { |option| option.values_at("id", "kind", "name", "paid") })
        .to eq([ [ "built_in:unpaid_meal", "unpaid_meal", "Lunch", false ] ])
      expect(Timekeeping::KioskSettings.for(company).break_types).to eq(%w[unpaid_meal])
      expect(Timekeeping::PolicySettings.break_settings(company)).to include("break_types" => %w[unpaid_meal],
        "meal_relief_question" => false, "custom_break_types" => false)
    end
  end

  it "saves the company's own types, syncs the kiosk kinds, bumps the version and audits old to new" do
    result = save([
      { id: "built_in:unpaid_meal", built_in_key: "unpaid_meal", name: "Lunch", kind: "unpaid_meal", expected_minutes: 45,
        minimum_unpaid_minutes: 45 },
      { name: "Coffee", kind: "paid_rest", expected_minutes: 10, minimum_unpaid_minutes: nil }
    ], 1)

    expect(result).to include("version" => 2, "custom_break_types" => true)
    in_company do
      rows = TimekeepingBreakType.where(company_id: company.id).ordered
      expect(rows.map { |row| row.slice(:name, :kind, :paid, :minimum_unpaid_minutes, :built_in_key, :sort_order).values })
        .to eq([ [ "Lunch", "unpaid_meal", false, 45, "unpaid_meal", 0 ], [ "Coffee", "paid_rest", true, nil, nil, 1 ] ])
      expect(Timekeeping::KioskSettings.for(company).break_types).to eq(%w[paid_rest unpaid_meal])
      audit = AuditLog.where(company_id: company.id, action: "timekeeping_policy#break_types_updated").sole
      expect(audit.metadata).to include("version_from" => 1, "version_to" => 2)
      expect(audit.metadata.dig("break_types", "from").map { |option| option["id"] }).to eq([ "built_in:unpaid_meal" ])
      expect(audit.metadata.dig("break_types", "to").map { |option| option["name"] }).to eq(%w[Lunch Coffee])
    end

    coffee = in_company { TimekeepingBreakType.find_by!(company_id: company.id, name: "Coffee") }
    lunch = in_company { TimekeepingBreakType.find_by!(company_id: company.id, name: "Lunch") }
    save([ { id: lunch.id.to_s, name: "Lunch", kind: "unpaid_meal", expected_minutes: 45, minimum_unpaid_minutes: 45 } ], 2)
    in_company do
      expect(coffee.reload).to have_attributes(status: "archived", archived_by_user_id: actor.id)
      expect(Timekeeping::KioskSettings.for(company).break_types).to eq(%w[unpaid_meal])
    end

    expect { save([ { id: lunch.id.to_s, name: "Lunch", kind: "paid_rest", expected_minutes: 10, minimum_unpaid_minutes: nil } ], 3) }
      .to raise_error(Timekeeping::PolicySettings::Error) { |error| expect(error.code).to eq("break_type_kind_locked") }
    expect { save([ { id: coffee.id.to_s, name: "Coffee", kind: "paid_rest", expected_minutes: 10, minimum_unpaid_minutes: nil } ], 3) }
      .to raise_error(Timekeeping::PolicySettings::Error) { |error| expect(error.code).to eq("break_type_archived") }
    expect { save([ { name: "Lunch", kind: "unpaid_meal", expected_minutes: 30, minimum_unpaid_minutes: 30 } ], 1) }
      .to raise_error(Timekeeping::PolicySettings::Error, /Reload/)
  end

  it "refuses an unpaid short break, a paid break marked unpaid and over-limit breaks in plain words, writing nothing" do
    [
      [ { name: "Smoke", kind: "unpaid_meal", expected_minutes: 15, minimum_unpaid_minutes: 15 }, "unpaid_break_too_short",
        /at least|30 to 180 minutes.*29 CFR 785.18/ ],
      [ { name: "Smoke", kind: "paid_rest", paid: false, expected_minutes: 15, minimum_unpaid_minutes: nil }, "unpaid_break_not_allowed",
        /Only a meal break of at least 30 minutes can be unpaid/ ],
      [ { name: "Long rest", kind: "paid_rest", expected_minutes: 45, minimum_unpaid_minutes: nil }, "invalid_break_type",
        /at most 30 minutes|long/ ],
      [ { name: "Long lunch", kind: "unpaid_meal", expected_minutes: 120, minimum_unpaid_minutes: 120 }, "invalid_break_type",
        /90/ ]
    ].each do |item, code, message|
      expect { save([ item ], 1) }.to raise_error(Timekeeping::PolicySettings::Error) { |error|
        expect(error.code).to eq(code)
        expect(error.message).to match(message)
      }
    end
    expect { save([ { name: "A", kind: "paid_rest", expected_minutes: 10, minimum_unpaid_minutes: nil },
      { name: "a", kind: "paid_rest", expected_minutes: 10, minimum_unpaid_minutes: nil } ], 1) }
      .to raise_error(Timekeeping::PolicySettings::Error) { |error| expect(error.code).to eq("duplicate_break_type") }
    expect { save([], 1) }.to raise_error(Timekeeping::PolicySettings::Error, /at least one/)
    expect { save(Array.new(11) { |index| { name: "Break #{index}", kind: "paid_rest", expected_minutes: 10 } }, 1) }
      .to raise_error(Timekeeping::PolicySettings::Error, /at most 10/)
    in_company { expect(TimekeepingBreakType.where(company_id: company.id)).to be_empty }
    expect(AuditLog.where(company_id: company.id, action: "timekeeping_policy#break_types_updated")).to be_empty
  end

  it "follows the legacy break_types list for a company with its own types" do
    save([ { name: "Lunch", built_in_key: "unpaid_meal", kind: "unpaid_meal", expected_minutes: 30, minimum_unpaid_minutes: 30 } ], 1)
    in_company do
      Timekeeping::PolicySettings.update_break_settings!(company: company, attributes: { break_types: %w[unpaid_meal paid_rest] },
        expected_version: 2, authorize: authorize)
      expect(TimekeepingBreakType.where(company_id: company.id).active.pluck(:kind)).to contain_exactly("unpaid_meal", "paid_rest")
      Timekeeping::PolicySettings.update_break_settings!(company: company, attributes: { break_types: %w[paid_rest] },
        expected_version: 3, authorize: authorize)
      expect(TimekeepingBreakType.where(company_id: company.id).active.pluck(:kind)).to eq(%w[paid_rest])
    end
  end

  describe "replacing types in one save" do
    def active_rows
      in_company { TimekeepingBreakType.where(company_id: company.id).active.ordered.map { |row| row.slice(:name, :kind, :built_in_key).values } }
    end

    def row(name)
      in_company { TimekeepingBreakType.where(company_id: company.id).active.find_by!(name: name) }
    end

    it "removes a paid 'Lunch' and adds an unpaid 'Lunch' in the same save" do
      save([ { name: "Lunch", kind: "on_duty_meal", expected_minutes: 30, minimum_unpaid_minutes: nil } ], 1)
      old = row("Lunch")

      save([ { name: "Lunch", kind: "unpaid_meal", expected_minutes: 30, minimum_unpaid_minutes: 30 } ], 2)
      expect(active_rows).to eq([ [ "Lunch", "unpaid_meal", nil ] ])
      in_company { expect(old.reload.status).to eq("archived") }
    end

    it "replaces an active built-in type with a new one in the same save" do
      save([ { id: "built_in:unpaid_meal", built_in_key: "unpaid_meal", name: "Lunch", kind: "unpaid_meal", expected_minutes: 30,
               minimum_unpaid_minutes: 30 } ], 1)
      old = row("Lunch")

      save([ { built_in_key: "unpaid_meal", name: "Meal", kind: "unpaid_meal", expected_minutes: 45, minimum_unpaid_minutes: 45 } ], 2)
      expect(active_rows).to eq([ [ "Meal", "unpaid_meal", "unpaid_meal" ] ])
      in_company { expect(old.reload.status).to eq("archived") }
    end

    it "swaps the names of two kept types" do
      save([ { name: "Coffee", kind: "paid_rest", expected_minutes: 10, minimum_unpaid_minutes: nil },
             { name: "Stretch", kind: "paid_rest", expected_minutes: 5, minimum_unpaid_minutes: nil } ], 1)
      coffee = row("Coffee")
      stretch = row("Stretch")

      save([ { id: coffee.id.to_s, name: "Stretch", kind: "paid_rest", expected_minutes: 10, minimum_unpaid_minutes: nil },
             { id: stretch.id.to_s, name: "Coffee", kind: "paid_rest", expected_minutes: 5, minimum_unpaid_minutes: nil } ], 2)
      in_company do
        expect(coffee.reload).to have_attributes(name: "Stretch", status: "active", expected_minutes: 10)
        expect(stretch.reload).to have_attributes(name: "Coffee", status: "active", expected_minutes: 5)
      end
    end

    it "checks every id before writing anything" do
      save([ { name: "Coffee", kind: "paid_rest", expected_minutes: 10, minimum_unpaid_minutes: nil } ], 1)
      coffee = row("Coffee")

      expect {
        save([ { name: "Lunch", kind: "unpaid_meal", expected_minutes: 30, minimum_unpaid_minutes: 30 },
               { id: coffee.id.to_s, name: "Coffee", kind: "on_duty_meal", expected_minutes: 10, minimum_unpaid_minutes: nil } ], 2)
      }.to raise_error(Timekeeping::PolicySettings::Error) { |error| expect(error.code).to eq("break_type_kind_locked") }
      expect(active_rows).to eq([ [ "Coffee", "paid_rest", nil ] ])
    end
  end

  it "adds a kind from the legacy list under a free name, ordered after the active types" do
    save([ { name: "Short break", kind: "unpaid_meal", expected_minutes: 30, minimum_unpaid_minutes: 30 } ], 1)
    in_company do
      TimekeepingBreakType.where(company_id: company.id).update_all(sort_order: 1000)
      Timekeeping::PolicySettings.update_break_settings!(company: company, attributes: { break_types: %w[paid_rest unpaid_meal] },
        expected_version: 2, authorize: authorize)
      rest = TimekeepingBreakType.where(company_id: company.id).active.find_by!(kind: "paid_rest")
      expect(rest).to have_attributes(name: "Short break 2", sort_order: 1000)
    end
  end

  it "refuses a legacy list that would leave more than ten active types, writing nothing" do
    save((1..10).map { |n| { name: "Rest #{n}", kind: "paid_rest", expected_minutes: 10, minimum_unpaid_minutes: nil } }, 1)
    in_company do
      expect {
        Timekeeping::PolicySettings.update_break_settings!(company: company, attributes: { break_types: %w[paid_rest unpaid_meal] },
          expected_version: 2, authorize: authorize)
      }.to raise_error(Timekeeping::PolicySettings::Error) { |error| expect(error.code).to eq("invalid_break_types") }
      expect(TimekeepingBreakType.where(company_id: company.id).active.count).to eq(10)
      expect(Timekeeping::PolicySettings.for(company).version).to eq(2)
    end
    # Renaming one of the ten still saves.
    save((1..10).map { |n| { id: row_id("Rest #{n}"), name: n == 1 ? "Coffee" : "Rest #{n}", kind: "paid_rest", expected_minutes: 10,
                             minimum_unpaid_minutes: nil } }, 2)
  end

  def row_id(name)
    in_company { TimekeepingBreakType.where(company_id: company.id).active.find_by!(name: name).id.to_s }
  end

  it "builds a newly offered Lunch from the minimum saved in the same request, leaving custom lengths alone" do
    save([ { name: "Coffee", kind: "paid_rest", expected_minutes: 12, minimum_unpaid_minutes: nil } ], 1)
    in_company do
      Timekeeping::PolicySettings.update_break_settings!(company: company,
        attributes: { minimum_unpaid_meal_minutes: 45, break_types: %w[paid_rest unpaid_meal] },
        expected_version: 2, authorize: authorize)
      lunch = TimekeepingBreakType.where(company_id: company.id).active.find_by!(kind: "unpaid_meal")
      expect(lunch).to have_attributes(name: "Lunch", minimum_unpaid_minutes: 45, expected_minutes: 45)
      expect(TimekeepingBreakType.where(company_id: company.id).active.find_by!(name: "Coffee").expected_minutes).to eq(12)
      expect(Timekeeping::PolicySettings.for(company)).to have_attributes(minimum_unpaid_meal_minutes: 45, version: 3)
    end
  end

  describe "meal_relief_question on the client break settings" do
    it "lets a client manager turn the question on and off, versioned and audited" do
      result = in_company do
        Timekeeping::PolicySettings.update_break_settings!(company: company, attributes: { "meal_relief_question" => true },
          expected_version: 1, authorize: authorize)
      end
      expect(result).to include("meal_relief_question" => true, "version" => 2)
      in_company do
        expect(Timekeeping::PolicySettings.for(company).meal_relief_question).to be(true)
        audit = AuditLog.where(company_id: company.id, action: "timekeeping_policy#settings_updated").sole
        expect(audit.metadata.dig("changes", "meal_relief_question")).to eq("from" => false, "to" => true)
        Timekeeping::PolicySettings.update_break_settings!(company: company, attributes: { meal_relief_question: false },
          expected_version: 2, authorize: authorize)
        expect(Timekeeping::PolicySettings.for(company).meal_relief_question).to be(false)
      end
    end

    it "accepts only true or false" do
      [ "true", 1, nil, "yes", [] ].each do |raw|
        expect do
          in_company do
            Timekeeping::PolicySettings.update_break_settings!(company: company, attributes: { meal_relief_question: raw },
              expected_version: 1, authorize: authorize)
          end
        end.to raise_error(Timekeeping::PolicySettings::Error)
      end
      in_company { expect(TimekeepingPolicySetting.where(company_id: company.id)).to be_empty }
    end
  end
end
