# frozen_string_literal: true

require "rails_helper"

RSpec.describe TimekeepingWorkAttribution, type: :model do
  # Each in its own organization, so each is its organization's practice company.
  let(:company) { demo_company_for(create(:organization), "attr-co") }
  let(:other_company) { demo_company_for(create(:organization), "attr-other") }

  before do
    refresh_practice_choices!(company)
    refresh_practice_choices!(other_company)
  end

  def attribution(client:, category: nil, task: nil)
    TenantScope.with_company(company.id) do
      described_class.new(company_id: company.id, client_choice: client, category_choice: category, task_choice: task,
                          client_name_snapshot: "x", catalog_revision: "r", recorded_at: Time.current, work_date: Date.current)
    end
  end

  it "needs each choice to be the right kind and in the same company" do
    own_client = practice_choice(company, "client", 2)
    own_category = practice_choice(company, "category", 10)
    foreign_client = practice_choice(other_company, "client", 2)

    expect(attribution(client: own_category).tap(&:valid?).errors[:base]).to include("client choice must be a client")
    expect(attribution(client: foreign_client).tap(&:valid?).errors[:base]).to include("client choice must belong to the same company")
    expect(attribution(client: own_client, category: own_client).tap(&:valid?).errors[:base]).to include("category choice must be a category")

    # Pointing multiple slots at the same record must still validate every slot (no hash key deduplication).
    expect(attribution(client: own_category, category: own_category).tap(&:valid?).errors[:base])
      .to include("client choice must be a client")
    expect(attribution(client: own_client, category: own_client, task: own_client).tap(&:valid?).errors[:base])
      .to include("category choice must be a category", "task choice must be a task")
  end

  it "is read-only once saved" do
    record = attribution(client: practice_choice(company, "client", 2))
    allow(record).to receive(:persisted?).and_return(true)

    expect(record).to be_readonly
  end
end
