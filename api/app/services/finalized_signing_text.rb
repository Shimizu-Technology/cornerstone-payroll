# frozen_string_literal: true

# The finalized electronic signing wording for counsel items 12a-12c, as
# published in docs/legal/final/ (the API image doesn't ship docs/). Each entry
# is pinned to the digest its ceremony row stores: a wording edit without a new
# pin fails at lookup, and a published version can never change its words.
#
# The w4_ceremony:approve and w9_ceremony:approve tasks read only from here.
# Having an entry here opens nothing.
module FinalizedSigningText
  class Unknown < StandardError; end
  class PinMismatch < StandardError; end

  POSITION_REFERENCE = "docs/legal/M4_12A_12C_IN_HOUSE_FINALIZATION_2026-12-20.md"

  W4 = Data.define(:version, :kind, :edition_year, :text, :sha256, :source) do
    def digest
      Digest::SHA256.hexdigest(text)
    end
  end

  W9 = Data.define(:version, :form_revision, :certification_text, :program_notice, :sha256, :source) do
    def digest
      W9CeremonyVersion.digest_for(certification_text: certification_text, program_notice: program_notice, form_revision: form_revision)
    end
  end

  W4_JURAT = "Under penalties of perjury, I declare that this certificate, to the best of my knowledge and belief, is true, correct, and complete."

  W4_TEXTS = {
    "self_service" => {
      text: "#{W4_JURAT}\n\nTo submit this Form W-4 you must make the declaration above, and you make it by selecting Sign W-4. Your electronic signature counts the same as signing the paper form. Only you may complete and sign this form. You can give your employer a signed paper Form W-4 instead.",
      sha256: "83e33033bd4497efb103b01896185056a11cd51048971363d8e2f740f5cc927d",
      source: "docs/legal/final/w4-self-service-signing-2026-12-20.md"
    },
    "assisted_in_person" => {
      text: "#{W4_JURAT}\n\nTo submit this Form W-4 you must make the declaration above, and you make it by selecting Sign W-4. Your electronic signature counts the same as signing the paper form. Only you may enter your choices and sign. The person who checked your ID must not enter answers or sign for you. You can give your employer a signed paper Form W-4 instead.",
      sha256: "a63ef4bf06b7b00b6d7d5e5205c3cf11895458ea71f63fa17bf099f083aa9763",
      source: "docs/legal/final/w4-assisted-in-person-signing-2026-12-20.md"
    }
  }.freeze

  # One wording per kind, published under a version for each form year.
  W4_VERSIONS = W4_TEXTS.flat_map do |kind, wording|
    [ 2026, 2027 ].map do |year|
      W4.new(version: "#{kind.tr('_', '-')}-#{year}-final-2026-12-20", kind: kind, edition_year: year, **wording)
    end
  end.index_by(&:version).freeze

  W9_VERSIONS = [
    W9.new(
      version: "2024-03-final-2026-12-20",
      form_revision: "2024-03",
      certification_text: W9FormEdition::CERTIFICATION_TEXT_2024_03,
      program_notice: "When you select Sign Form W-9, you are making the Part II certification above under penalties of perjury. Your electronic signature is the final entry on this form. Only the person named on line 1, or a person authorized to sign for that person or entity, may sign. Your electronic signature counts the same as signing the paper Form W-9 (Rev. March 2024). You do not have to sign online. You may give the requester a signed paper Form W-9 instead. If you were not expecting this form, do not sign it. Close this page and contact the requester.",
      sha256: "edeba931388506582acc79fe740a83e7aa971ceff94770a962071cc83d3f7c75",
      source: "docs/legal/final/w9-electronic-signing-2026-12-20.md"
    )
  ].index_by(&:version).freeze

  module_function

  def w4!(version)
    fetch!(W4_VERSIONS, version)
  end

  def w9!(version)
    fetch!(W9_VERSIONS, version)
  end

  def fetch!(versions, version)
    entry = versions[version.to_s] || raise(Unknown, "Unknown VERSION. Finalized versions: #{versions.keys.join(', ')}.")
    raise PinMismatch, "The wording for #{entry.version} doesn't match its recorded digest." unless entry.digest == entry.sha256

    entry
  end
end
