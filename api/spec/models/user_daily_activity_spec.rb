# frozen_string_literal: true

require "rails_helper"

RSpec.describe UserDailyActivity, type: :model do
  let(:org_one) { create(:organization, name: "Harbor Services") }
  let(:org_two) { create(:organization, name: "Coral Group") }
  let(:company_one) { create(:company, organization: org_one, name: "Acme Bakery") }
  let(:company_two) { create(:company, organization: org_two, name: "Coral Hardware") }
  let(:super_admin) { create(:user, company: company_one, organization: org_one, role: :super_admin) }
  let(:org_admin) { create(:user, company: company_one, organization: org_one, role: :org_admin) }
  let(:user_one) { create(:user, company: company_one, organization: org_one, role: :manager) }
  let(:user_two) { create(:user, company: company_two, organization: org_two, role: :manager) }

  before do
    described_class.record_hit!(user: user_one, area: "employees", occurred_at: Time.current)
    described_class.record_hit!(user: user_two, area: "pay_runs", occurred_at: Time.current)
  end

  describe "write validation" do
    it "rejects records whose organization does not match the user's organization" do
      invalid = described_class.new(
        user: user_one,
        organization: org_two,
        activity_date: Date.current,
        role_group: "staff",
        area: "dashboard",
        hit_count: 1,
        last_seen_at: Time.current
      )

      expect(invalid).not_to be_valid
      expect(invalid.errors[:organization]).to include("must match the user's organization")
    end

    it "rejects mismatched organization_id in record_hit!" do
      expect do
        described_class.record_hit!(user: user_one, area: "dashboard", organization_id: org_two.id)
      end.to raise_error(ArgumentError, /must match the user's organization/)
    end
  end

  describe "model-level read scope guard" do
    it "refuses unscoped reads across all query entry points" do
      expect { described_class.all.to_a }.to raise_error(described_class::UnscopedReadError)
      expect { described_class.count }.to raise_error(described_class::UnscopedReadError)
      expect { described_class.pluck(:user_id) }.to raise_error(described_class::UnscopedReadError)
      expect { described_class.where(area: "employees").to_a }.to raise_error(described_class::UnscopedReadError)
      expect { described_class.exists?(area: "employees") }.to raise_error(described_class::UnscopedReadError)
      expect { described_class.find_by(user: user_one) }.to raise_error(described_class::UnscopedReadError)
      expect { described_class.find_by!(user: user_one) }.to raise_error(described_class::UnscopedReadError)
      expect { described_class.where(area: "employees").find_by(user: user_one) }.to raise_error(described_class::UnscopedReadError)
      row_id = described_class.for_organization(org_one.id).first!.id
      expect { described_class.find(row_id) }.to raise_error(described_class::UnscopedReadError)
    end

    it "requires a positive organization_id for .for_organization and cannot be bypassed via unscope" do
      expect { described_class.for_organization(nil) }.to raise_error(ArgumentError)
      expect { described_class.for_organization(0) }.to raise_error(ArgumentError)

      rows = described_class.for_organization(org_one.id).to_a
      expect(rows.map(&:user_id)).to eq([ user_one.id ])

      expect do
        described_class.for_organization(org_one.id).unscope(where: :organization_id).to_a
      end.to raise_error(described_class::UnscopedReadError)
    end

    it "restricts .for_platform to super_admin or active TenantScope.as_system" do
      expect { described_class.for_platform(viewer: org_admin) }.to raise_error(described_class::UnauthorizedScopeError)
      expect { described_class.for_platform }.to raise_error(described_class::UnauthorizedScopeError)

      platform_rows = described_class.for_platform(viewer: super_admin).to_a
      expect(platform_rows.map(&:user_id)).to contain_exactly(user_one.id, user_two.id)
    end

    it "ensures no controller or service reads UserDailyActivity without an authorized scope" do
      files = Dir.glob(Rails.root.join("app/{controllers,services}/**/*.rb"))
      offenders = []

      files.each do |file|
        File.readlines(file, chomp: true).each_with_index do |line, idx|
          next unless line.include?("UserDailyActivity.")
          next if line.match?(/UserDailyActivity\.(for_organization|for_platform|record_hit!|role_group_for)/)

          offenders << "#{Pathname.new(file).relative_path_from(Rails.root)}:#{idx + 1}: #{line.strip}"
        end
      end

      expect(offenders).to be_empty, "Found unscoped UserDailyActivity calls:\n#{offenders.join("\n")}"
    end
  end
end
