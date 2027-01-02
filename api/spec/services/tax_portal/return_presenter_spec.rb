# frozen_string_literal: true

require "rails_helper"

# p2.86: the one headline, the line under it and the four steps a tax client
# sees, for every kind of stage a firm can have. Names are made up.
RSpec.describe TaxPortal::ReturnPresenter do
  let!(:org) { create(:organization, name: "Lagoon Tax Services") }
  let!(:client) { staff { TaxClient.create!(organization: org, first_name: "Avery", last_name: "Sample") } }
  let!(:stages) do
    staff do
      TaxWorkflowStage.seed_defaults!(org)
      # Staff's review rule; here it only gets in the way of reaching a stage.
      TaxWorkflowStage.for_organization(org).find_each { |stage| stage.update!(requires_review_before_entry: false) }
      TaxWorkflowStage.for_organization(org).index_by(&:platform_default_key)
    end
  end

  let(:filings) { {} }

  def staff(&)
    TenantScope.with_tax_staff(org.id, &)
  end

  # A filing needs a reviewer's approval on record, so what was filed is set on
  # the record the presenter reads (see seen).
  def tax_return!(stage, filing_status: nil, **attributes)
    created = staff do
      TaxReturn.create!({ organization: org, tax_client: client, tax_year: 2026, form_type: "1040", portal_visible: true,
        stage: stage.is_a?(String) ? stages.fetch(stage) : stage }.merge(attributes))
    end
    filings[created.id] = filing_status if filing_status
    created
  end

  def stage!(name, position:, **flags)
    staff { TaxWorkflowStage.create!({ organization: org, name: name, slug: name.parameterize(separator: "_"), position: position }.merge(flags)) }
  end

  def ask!(tax_return, label = "W-2", **attributes)
    staff do
      TaxDocumentRequest.create!({ organization: org, tax_client: client, tax_return: tax_return, label: label, category: "w2",
        asked_at: Time.current }.merge(attributes))
    end
  end

  def seen(tax_return, can_upload: true, bill: nil)
    staff do
      record = TaxReturn.find(tax_return.id)
      record.filing_status = filings[record.id] if filings.key?(record.id)
      described_class.new(organization_id: org.id, returns: [ record ], can_upload: can_upload,
        bills: instance_double(TaxPortal::BillPresenter, bill: bill)).summary(record)
    end
  end

  # "Papers now" is where the line is; the steps before it are done.
  def line_of(summary)
    summary.fetch(:steps).map { |step| step.values_at(:key, :state).join(" ") }
  end

  def steps(papers, preparing, signing, done)
    [ "papers #{papers}", "preparing #{preparing}", "signing #{signing}", "done #{done}" ]
  end

  nothing = "Nothing for you to do right now."
  at_papers = %w[current upcoming upcoming upcoming]
  at_preparing = %w[complete current upcoming upcoming]
  at_signing = %w[complete complete current upcoming]
  signed = %w[complete complete complete upcoming]
  all_done = %w[complete complete complete complete]

  describe "each default stage" do
    {
      "intake_received" => [ {}, "Your return is on our list", nothing, at_papers, false ],
      "documents_pending" => [ {}, "We need papers from you", "Send what you have here, or bring it to our office. When we need a certain paper, its name shows here.", at_papers, true ],
      "in_preparation" => [ {}, "We’re preparing your return", nothing, at_preparing, false ],
      "in_review" => [ {}, "We’re preparing your return", nothing, at_preparing, false ],
      "ready_to_sign" => [ {}, "Your return is ready to sign", "Come by our office to sign, or call us to set a time.", at_signing, true ],
      "filing" => [ { signature_status: "signed" }, "We have your signature", "We’re finishing your return. #{nothing}", signed, false ],
      "ready_for_pickup" => [ { signature_status: "signed" }, "Your return is ready to pick up", "Come by our office to get your copy.", signed, true ],
      "complete" => [ { signature_status: "signed" }, "Your 2026 return is finished", nothing, all_done, false ]
    }.each do |key, (attributes, headline, line, expected, needed)|
      it "says “#{headline}” in #{key}, and never the stage’s own name or staff description" do
        summary = seen(tax_return!(key, **attributes))
        expect(summary).to include(headline: headline, line: line, action_needed: needed, finished: key == "complete", office_words: nil,
          title: "2026 tax return", letter: false)
        expect(line_of(summary)).to eq(steps(*expected))
        stage = stages.fetch(key)
        expect(summary.to_json).not_to include(stage.name, stage.description)
      end
    end
  end

  it "says what a return with no stage yet can be sure of" do
    summary = seen(tax_return!(nil))
    expect(summary).to include(headline: "Your return is on our list", line: nothing, action_needed: false)
    expect(line_of(summary)).to eq(steps(*at_papers))
  end

  describe "papers we asked for by name" do
    it "counts them, and says why by how far the return had got" do
      waiting = tax_return!("documents_pending")
      ask!(waiting)
      expect(seen(waiting)).to include(headline: "We need one paper from you", line: "We can start once it’s here.", action_needed: true, papers_needed: "named")
      ask!(waiting, "Photo ID")
      expect(seen(waiting)).to include(headline: "We need 2 papers from you", line: "We can start once they’re here.")
    end

    it "comes first in a late stage, and takes the line back to Papers" do
      { "in_review" => "We need it to finish your return.", "ready_to_sign" => "We still need it for your return. We also need your signature.",
        "filing" => "We still need it for your return.", "ready_for_pickup" => "We still need it for your return.",
        "complete" => "We still need it for your return." }.each_with_index do |(key, line), index|
        tax_return = tax_return!(key, tax_year: 2010 + index, signature_status: key == "ready_to_sign" ? "requested" : "signed")
        ask!(tax_return)
        summary = seen(tax_return)
        expect(summary).to include(headline: "We need one paper from you", line: line, action_needed: true, finished: false), key
        expect(line_of(summary)).to eq(steps(*at_papers)), key
      end
    end

    it "still says we want a signature when nothing is asked for by name" do
      fresh = tax_return!("documents_pending", signature_status: "requested")
      expect(seen(fresh)).to include(headline: "We need papers from you",
        line: "Send what you have here, or bring it to our office. When we need a certain paper, its name shows here. We also need your signature.")
      again = tax_return!("documents_pending", tax_year: 2025, signature_status: "requested")
      ask!(again, status: "received", received_at: 1.hour.ago, received_via: "paper")
      staff do
        again.update!(stage: stages.fetch("in_review"))
        again.update!(stage: stages.fetch("documents_pending"))
      end
      expect(seen(again)).to include(headline: "We need something more from you",
        line: "Not sure what we need? Call our office. We also need your signature.")
      expect(seen(fresh, can_upload: false)).to include(headline: "We’re waiting for papers",
        line: "#{nothing} We’re also waiting for a signature.")
    end

    # The stage itself asks for the signature, whether or not anyone marked it asked for.
    it "still says the return needs a signature in the stage that asks for one" do
      signing = stage!("Come and sign", position: 90, portal_action_kind: "ready_to_sign")
      ready = tax_return!(signing)
      expect(ready.signature_status).to eq("not_needed")
      ask!(ready)
      expect(seen(ready)).to include(headline: "We need one paper from you",
        line: "We still need it for your return. We also need your signature.")
      expect(seen(ready, can_upload: false)).to include(headline: "We’re waiting for one paper",
        line: "We still need it for your return. We’re also waiting for a signature.")
      waived = tax_return!(signing, tax_year: 2025, signature_status: "waived")
      ask!(waived)
      expect(seen(waived)).to include(line: "We still need it for your return.")
    end

    it "says they are in, without claiming more, once every one came" do
      tax_return = tax_return!("documents_pending")
      request = ask!(tax_return, status: "received", received_at: Time.current, received_via: "paper")
      expect(seen(tax_return)).to include(headline: "We have your papers", line: "We’re looking them over. #{nothing}", action_needed: false, papers_needed: nil)
      staff { request.update!(status: "cancelled", cancelled_at: Time.current, received_at: nil, received_via: nil) }
      expect(seen(tax_return)).to include(headline: "We don’t need any papers right now", action_needed: false)
    end

    it "asks again, in other words, for a return moved back to wait for papers" do
      tax_return = tax_return!("documents_pending")
      ask!(tax_return, status: "received", received_at: 1.hour.ago, received_via: "paper")
      staff do
        tax_return.update!(stage: stages.fetch("in_review"))
        tax_return.update!(stage: stages.fetch("documents_pending"))
      end
      expect(seen(tax_return)).to include(headline: "We need something more from you", papers_needed: "any", action_needed: true)
    end

    it "sends them to the office when the return takes no files" do
      expect(seen(tax_return!("documents_pending", documents_enabled: false)))
        .to include(headline: "We need papers from you", line: "Bring them to our office, or call us.")
    end
  end

  describe "signatures and filing" do
    it "says signed only when it is recorded, and never when it was waived" do
      waived = seen(tax_return!("filing", signature_status: "waived"))
      expect(waived).to include(headline: "We’re finishing your return", line: nothing)
      expect(waived.to_json).not_to match(/sign(ed|ature)\b(?!.*not_needed)/)
      expect(line_of(waived)).to eq(steps("complete", "complete", "not_needed", "upcoming"))
      expect(line_of(seen(tax_return!("complete", tax_year: 2025, signature_status: "waived"))))
        .to eq(steps("complete", "complete", "not_needed", "complete"))
    end

    it "stops asking in the signing stage once it is signed" do
      summary = seen(tax_return!("ready_to_sign", signature_status: "signed"))
      expect(summary).to include(headline: "We have your signature", action_needed: false)
      expect(line_of(summary)).to eq(steps(*signed))
    end

    it "asks for a signature that is still missing in any other stage" do
      summary = seen(tax_return!("in_review", signature_status: "requested"))
      expect(summary).to include(headline: "We need your signature", action_needed: true)
      expect(line_of(summary)).to eq(steps(*at_preparing))
    end

    it "goes back to preparing when a signed return is sent back" do
      summary = seen(tax_return!("in_preparation", signature_status: "signed"))
      expect(summary).to include(headline: "We’re preparing your return")
      expect(line_of(summary)).to eq(steps(*at_preparing))
    end

    it "says filed and accepted only when that is recorded" do
      expect(seen(tax_return!("filing", signature_status: "signed", filing_status: "ready_to_file")).to_json).not_to match(/filed|accepted/i)
      expect(seen(tax_return!("filing", tax_year: 2025, signature_status: "signed", filing_status: "filed_drt")))
        .to include(headline: "We filed your return", line: nothing)
      accepted = seen(tax_return!("filing", tax_year: 2024, signature_status: "signed", filing_status: "accepted"))
      expect(accepted).to include(headline: "Your return was accepted")
      expect(line_of(accepted)).to eq(steps(*signed))
    end

    it "never calls a return done, or ready, when its filing was rejected" do
      { "filing" => signed, "ready_for_pickup" => signed, "complete" => signed, "in_preparation" => at_preparing }.each_with_index do |(key, expected), index|
        summary = seen(tax_return!(key, tax_year: 2010 + index, signature_status: "signed", filing_status: "rejected"))
        expect(summary).to include(headline: "We’re working on a filing problem", finished: false,
          line: "We filed your return and it wasn’t accepted. We’re working on it. #{nothing}"), key
        expect(line_of(summary)).to eq(steps(*expected)), key
      end
    end
  end

  describe "a bill the client can see" do
    let(:owing) { { status: "due", balance_cents: 15_000 } }

    it "never says there is nothing to do beside money owed" do
      finished = tax_return!("complete", signature_status: "signed")
      expect(seen(finished, bill: owing)).to include(headline: "Your 2026 return is finished", action_needed: true, finished: false,
        line: "Your bill is below. Nothing else for you to do right now.")
      expect(line_of(seen(finished, bill: owing))).to eq(steps(*all_done))
      expect(seen(finished, bill: { status: "paid", balance_cents: 0 })).to include(line: nothing, finished: true)
      expect(seen(finished, bill: { status: "waived" })).to include(line: nothing, finished: true)
      expect(seen(tax_return!("in_review", tax_year: 2025), bill: owing)).to include(headline: "We’re preparing your return",
        line: "Your bill is below. Nothing else for you to do right now.", action_needed: true)
      expect(seen(tax_return!("documents_pending", tax_year: 2024), can_upload: false, bill: owing))
        .to include(line: "Your bill is below. Nothing else for you to do right now.")
    end

    it "says what the fee is for, and only beside a bill" do
      returns = { "preparing your return" => {}, "your request for more time" => { return_type: "extension", form_type: "4868" },
        "answering your letter" => { return_type: "notice", form_type: "CP2000" } }
      returns.each do |words, attributes|
        tax_return = tax_return!("in_preparation", **attributes)
        expect(seen(tax_return, bill: owing)).to include(fee_for: words)
        expect(seen(tax_return)).to include(fee_for: nil)
      end
    end
  end

  describe "a firm's own stages" do
    it "goes by what a stage is, whatever the firm calls it or its web name" do
      staff do
        stages.each_value { |stage| stage.update!(name: "Box #{stage.id}", slug: "box_#{stage.id}", description: nil) }
      end
      { "intake_received" => at_papers, "in_review" => at_preparing, "ready_to_sign" => at_signing, "filing" => signed, "complete" => all_done }
        .each_with_index do |(key, expected), index|
          signature = %w[filing complete].include?(key) ? "signed" : "not_needed"
          summary = seen(tax_return!(key, tax_year: 2010 + index, signature_status: signature))
          expect(line_of(summary)).to eq(steps(*expected)), key
          expect(summary.to_json).not_to include("Box")
        end
    end

    it "places an extra stage by where it sits" do
      after = stages.transform_values(&:position)
      scanning = stage!("Scanning", position: after["intake_received"] + 1)
      math_check = stage!("Math check", position: after["in_review"] + 1)
      final_look = stage!("Final look", position: after["ready_to_sign"] + 1)
      expect(line_of(seen(tax_return!(scanning)))).to eq(steps(*at_papers))
      expect(line_of(seen(tax_return!(math_check, tax_year: 2025)))).to eq(steps(*at_preparing))
      expect(line_of(seen(tax_return!(final_look, tax_year: 2024, signature_status: "signed")))).to eq(steps(*signed))
      expect(line_of(seen(tax_return!(final_look, tax_year: 2023, signature_status: "requested")))).to eq(steps(*at_signing))
      # Never further than the return is: nobody asked for a signature yet.
      expect(line_of(seen(tax_return!(final_look, tax_year: 2022)))).to eq(steps(*at_preparing))
    end

    it "holds a pickup stage at Signing while the signature is missing" do
      pickup = staff { stages.fetch("ready_for_pickup").tap { |stage| stage.update!(requires_signature_before_entry: false) } }
      summary = seen(tax_return!(pickup, signature_status: "requested"))
      expect(summary).to include(headline: "Your return is ready to pick up", line: "Come by our office to get your copy. We also need your signature.")
      expect(line_of(summary)).to eq(steps(*at_signing))
    end

    it "never says Done beside a closing stage that still asks them to sign or to come and get it" do
      pickup = stage!("Come and get it", position: 90, is_terminal: true, portal_action_kind: "ready_for_pickup")
      signing = stage!("Last signature", position: 91, is_terminal: true, portal_action_kind: "ready_to_sign")
      ready = seen(tax_return!(pickup, signature_status: "signed"))
      expect(ready).to include(headline: "Your return is ready to pick up", action_needed: true, finished: false)
      expect(line_of(ready)).to eq(steps(*signed))
      to_sign = seen(tax_return!(signing, tax_year: 2025))
      expect(to_sign).to include(headline: "Your return is ready to sign", action_needed: true, finished: false)
      expect(line_of(to_sign)).to eq(steps(*at_signing))
      done = seen(tax_return!(signing, tax_year: 2024, signature_status: "signed"))
      expect(done).to include(headline: "Your 2024 return is finished", finished: true)
      expect(line_of(done)).to eq(steps(*all_done))
    end

    it "still tells the truth when stages are turned off" do
      staff { stages.values_at("documents_pending", "ready_to_sign").each { |stage| stage.update!(is_active: false) } }
      expect(line_of(seen(tax_return!("intake_received")))).to eq(steps(*at_papers))
      expect(line_of(seen(tax_return!("in_preparation", tax_year: 2025)))).to eq(steps(*at_preparing))
      expect(line_of(seen(tax_return!("filing", tax_year: 2024, signature_status: "signed")))).to eq(steps(*signed))
    end

    # The client's session can't read the stage, so only the return's own facts count.
    it "goes only as far as what is recorded for a return left in a stage that was turned off" do
      returns = {
        "in_preparation" => [ {}, "Your return is on our list", at_papers ],
        "ready_to_sign" => [ { signature_status: "requested" }, "We need your signature", at_signing ],
        "filing" => [ { signature_status: "signed" }, "We have your signature", signed ],
        "ready_for_pickup" => [ { signature_status: "signed", filing_status: "filed_irs" }, "We filed your return", signed ],
        "complete" => [ { signature_status: "signed" }, "Your 2014 return is finished", all_done ]
      }.each_with_index.to_h { |(key, (attributes, headline, expected)), index| [ tax_return!(key, tax_year: 2010 + index, **attributes), [ headline, expected ] ] }
      staff { stages.each_value { |stage| stage.update!(is_active: false) } }
      returns.each do |tax_return, (headline, expected)|
        summary = seen(tax_return)
        expect(summary).to include(headline: headline)
        expect(line_of(summary)).to eq(steps(*expected)), headline
      end
    end

    it "shows the firm's own words for a stage, and never ones that ask for what is already in" do
      staff do
        stages.fetch("documents_pending").update!(description: "Drop off your papers any weekday.")
        stages.fetch("ready_to_sign").update!(description: "We sign on Fridays.")
      end
      waiting = tax_return!("documents_pending")
      expect(seen(waiting)).to include(office_words: "Drop off your papers any weekday.")
      ask!(waiting, status: "received", received_at: Time.current, received_via: "paper")
      expect(seen(waiting)).to include(office_words: nil)
      expect(seen(tax_return!("ready_to_sign", tax_year: 2025))).to include(office_words: "We sign on Fridays.")
      expect(seen(tax_return!("ready_to_sign", tax_year: 2024, signature_status: "signed"))).to include(office_words: nil)
      expect(seen(tax_return!("ready_to_sign", tax_year: 2023, signature_status: "waived"))).to include(office_words: nil)
    end

    it "keeps the firm's own words off a headline they would contradict" do
      staff { stages.each_value { |stage| stage.update!(description: "Our words for this step.") } }
      filing = { signature_status: "signed" }
      expect(seen(tax_return!("filing", **filing))).to include(headline: "We have your signature", office_words: "Our words for this step.")
      expect(seen(tax_return!("filing", tax_year: 2025, filing_status: "rejected", **filing)))
        .to include(headline: "We’re working on a filing problem", office_words: nil)
      expect(seen(tax_return!("filing", tax_year: 2024, filing_status: "accepted", **filing)))
        .to include(headline: "Your return was accepted", office_words: nil)
      late = tax_return!("ready_for_pickup", tax_year: 2023, **filing)
      expect(seen(late)).to include(office_words: "Our words for this step.")
      ask!(late)
      expect(seen(late)).to include(headline: "We need one paper from you", office_words: nil)
      expect(seen(tax_return!("in_review", tax_year: 2022, signature_status: "requested")))
        .to include(headline: "We need your signature", office_words: nil)
    end
  end

  describe "a letter" do
    it "says we are answering it, in every stage, with no return steps" do
      {
        "intake_received" => "Your letter is on our list to answer", "in_preparation" => "We’re answering your letter",
        "ready_to_sign" => "The answer to your letter is ready to sign", "ready_for_pickup" => "The answer to your letter is ready to pick up",
        "complete" => "We’re finished with your letter"
      }.each_with_index do |(key, headline), index|
        signature = %w[ready_for_pickup complete].include?(key) ? "waived" : "not_needed"
        summary = seen(tax_return!(key, tax_year: 2010 + index, return_type: "notice", form_type: "general", signature_status: signature))
        expect(summary).to include(title: "#{2010 + index} tax letter", letter: true, headline: headline, steps: nil)
        expect(summary.to_json).not_to match(/your (\d+ )?return/i)
      end
      letter = tax_return!("documents_pending", return_type: "notice", form_type: "CP2000")
      ask!(letter)
      expect(seen(letter)).to include(headline: "We need one paper from you", line: "We need it to answer your letter.")
    end
  end

  describe "someone with view-only access" do
    it "gets the same facts with nothing asked of them" do
      waiting = tax_return!("documents_pending")
      expect(seen(waiting, can_upload: false)).to include(headline: "We’re waiting for papers")
      ask!(waiting)
      expect(seen(waiting, can_upload: false)).to include(headline: "We’re waiting for one paper", line: "We can start once it’s here.")
      expect(seen(tax_return!("ready_to_sign", tax_year: 2025), can_upload: false))
        .to include(headline: "Your return is ready to sign", line: "We’re waiting for the taxpayer to sign.")
      expect(seen(tax_return!("in_review", tax_year: 2024, signature_status: "requested"), can_upload: false))
        .to include(headline: "We’re waiting for a signature")
      expect(line_of(seen(waiting, can_upload: false))).to eq(line_of(seen(waiting)))
    end
  end

  it "tells two returns with the same name apart by their form, and only then" do
    returns = [ tax_return!("in_preparation"), tax_return!("in_preparation", form_type: "1040-SR"), tax_return!("in_preparation", return_type: "business", form_type: "1120"),
      tax_return!("in_preparation", return_type: "extension", form_type: "4868"), tax_return!("in_preparation", tax_year: 2025, return_type: "amended", form_type: "1040-X") ]
    presenter = described_class.new(organization_id: org.id, returns: returns, can_upload: true, bills: instance_double(TaxPortal::BillPresenter, bill: nil))
    staff do
      expect(presenter.summaries.pluck(:title)).to eq([ "2026 tax return (Form 1040)", "2026 tax return (Form 1040-SR)", "2026 business tax return",
        "2026 request for more time to file", "2025 corrected tax return" ])
      # On its own page it has the same name, and says there are others.
      alone = described_class.new(organization_id: org.id, returns: [ returns.first ], can_upload: true,
        bills: instance_double(TaxPortal::BillPresenter, bill: nil), visible: TaxReturn.for_organization(org).where(tax_client_id: client.id))
      expect(alone.detail(returns.first)).to include(title: "2026 tax return (Form 1040)", other_returns_count: 4)
    end
  end

  it "tells an ordinary return from a past-year one with the same year and form" do
    returns = [ {}, { return_type: "prior_year" }, { return_type: "other" }, { return_type: "prior_year", form_type: "1040-NR" } ]
      .map { |attributes| tax_return!("in_preparation", tax_year: 2024, **attributes) }
    staff do
      presenter = described_class.new(organization_id: org.id, returns: returns, can_upload: true, bills: instance_double(TaxPortal::BillPresenter, bill: nil))
      expect(presenter.summaries.pluck(:title)).to eq([ "2024 tax return (Form 1040)", "2024 tax return (Form 1040, past-year return)",
        "2024 tax return (Form 1040, other return)", "2024 tax return (Form 1040-NR)" ])
    end
    general = [ {}, { return_type: "prior_year" } ].map { |attributes| tax_return!("in_preparation", form_type: "general", **attributes) }
    staff do
      presenter = described_class.new(organization_id: org.id, returns: general, can_upload: true, bills: instance_double(TaxPortal::BillPresenter, bill: nil))
      expect(presenter.summaries.pluck(:title)).to eq([ "2026 tax return", "2026 tax return (past-year return)" ])
    end
  end

  it "tells alike letters apart by what they are about, never by the code an old one is stored with" do
    code = "0123456789abcdef" * 2
    letters = staff do
      [ { form_type: "CP2000 · #{code}" }, { form_type: "general · #{code}" }, { form_type: "general" }, { letter_subject: "Missing page" } ]
        .map.with_index do |attributes, index|
          letter = TaxReturn.create!(organization: org, tax_client: client, tax_year: 2026, return_type: "notice", form_type: "letter #{index}",
            portal_visible: true, stage: stages.fetch("in_preparation"))
          letter.update_columns(attributes)
          letter
        end
    end
    titles = [ "2026 tax letter (CP2000)", "2026 tax letter", "2026 tax letter", "2026 tax letter (Missing page)" ]
    staff do
      bills = instance_double(TaxPortal::BillPresenter, bill: nil)
      listed = described_class.new(organization_id: org.id, returns: letters, can_upload: true, bills: bills).summaries
      expect(listed.pluck(:title)).to eq(titles)
      pages = letters.map do |letter|
        described_class.new(organization_id: org.id, returns: [ letter ], can_upload: true, bills: bills,
          visible: TaxReturn.for_organization(org).where(tax_client_id: client.id)).detail(letter)
      end
      expect(pages.pluck(:title)).to eq(titles)
      expect(pages.pluck(:letter_about)).to eq([ "CP2000", nil, nil, "Missing page" ])
      expect((listed + pages).to_json).not_to include(code, "general", "Letter to read")
    end
  end

  it "never counts fewer than no other returns" do
    tax_return = tax_return!("in_preparation")
    staff do
      presenter = described_class.new(organization_id: org.id, returns: [ tax_return ], can_upload: true,
        bills: instance_double(TaxPortal::BillPresenter, bill: nil), visible: TaxReturn.none)
      expect(presenter.detail(tax_return)).to include(other_returns_count: 0)
    end
  end
end
