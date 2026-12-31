# frozen_string_literal: true

# The standard order of a return's documents in its Preparer packet
# (TaxReturns::PreparerPacket): ID documents, wage statements, 1099s by type,
# 1098s, 1095s, the prior-year return, then everything else. Within a group,
# oldest upload first.
#
# The vault's categories are coarse (w2, 1099, id, prior_return, ...), so a
# document's file name and description refine them: a "1099" upload named
# "1099-INT First Bank" sorts with the INTs, and an "other" upload named
# "1098 mortgage" joins the 1098s. Text only ever moves a document from a loose
# category (other, supporting_statement, organizer, 1099) into a form group;
# it never moves an ID, W-2 or prior-year return elsewhere. The firm's own
# draft and final returns are work product, not client source documents, and
# stay out of the packet.
module TaxReturns
  module PreparerPacketOrder
    Group = Data.define(:key, :label, :position)

    GROUPS = [
      Group.new(key: "id", label: "ID documents", position: 0),
      Group.new(key: "wages", label: "Wage statements (W-2, W-2GU)", position: 1),
      Group.new(key: "1099", label: "1099s", position: 2),
      Group.new(key: "1098", label: "1098s", position: 3),
      Group.new(key: "1095", label: "1095s", position: 4),
      Group.new(key: "prior_return", label: "Prior-year return", position: 5),
      Group.new(key: "other", label: "Other documents", position: 6)
    ].index_by(&:key).freeze

    # Categories that place a document by themselves.
    CATEGORY_GROUPS = { "id" => "id", "w2" => "wages", "1099" => "1099", "1099_int" => "1099", "1099_div" => "1099",
                        "prior_return" => "prior_return" }.freeze
    # Categories that name the 1099 type by themselves.
    CATEGORY_1099_TYPES = { "1099_int" => "INT", "1099_div" => "DIV" }.freeze
    # Categories whose file name or description may move a document into a
    # form group.
    LOOSE_CATEGORIES = %w[1099 other supporting_statement organizer].freeze
    # The firm's own work, never part of a client-source packet.
    EXCLUDED_CATEGORIES = %w[draft_return final_return].freeze
    # 1099 types in the order preparers enter them; anything else follows.
    FORM_1099_TYPES = %w[NEC MISC K INT DIV B R SSA G OID S Q SA C].freeze

    FORM_1099 = /(?:\bSSA[\s_-]*1099\b|\b1099[\s_-]*(SSA|NEC|MISC|INT|DIV|OID|SA|B|R|G|K|S|Q|C)?(?![a-z]))/i
    FORM_1098 = /\b1098(?:[\s_-]*(?:T|E|C|MA|Q))?\b/i
    FORM_1095 = /\b1095[\s_-]*[ABC]?\b/i
    FORM_W2 = /\bW[\s_-]*2(?:[\s_-]*GU)?(?![0-9])/i

    module_function

    def group(key)
      GROUPS.fetch(key)
    end

    def excluded?(document)
      EXCLUDED_CATEGORIES.include?(document.category)
    end

    # The group key for a document: one of GROUPS' keys.
    def group_key(document)
      category = document.category.to_s
      text = search_text(document)
      if LOOSE_CATEGORIES.include?(category)
        return "1099" if category == "1099" || text.match?(FORM_1099)
        return "1098" if text.match?(FORM_1098)
        return "1095" if text.match?(FORM_1095)
        return "wages" if text.match?(FORM_W2)
      end
      CATEGORY_GROUPS.fetch(category, "other")
    end

    # "INT", "SSA", ... for a 1099 document when its name or description says,
    # otherwise nil. A 1099-INT or 1099-DIV category settles it. Every mention counts, so a file named "1099.pdf"
    # described as "1099-INT Sample Bank" is an INT.
    def form_1099_type(document)
      named = CATEGORY_1099_TYPES[document.category.to_s]
      return named if named

      text = search_text(document)
      return "SSA" if text.match?(/\bSSA[\s_-]*1099\b/i)

      text.scan(FORM_1099).flatten.compact.first&.upcase
    end

    def sort_key(document)
      group = group(group_key(document))
      subtype = if group.key == "1099"
        type = form_1099_type(document)
        type ? (FORM_1099_TYPES.index(type) || FORM_1099_TYPES.size) : FORM_1099_TYPES.size + 1
      else
        0
      end
      [ group.position, subtype, document.created_at.to_f, document.id ]
    end

    # The documents in packet order, draft and final returns left out.
    def sort(documents)
      documents.reject { |document| excluded?(document) }.sort_by { |document| sort_key(document) }
    end

    def search_text(document)
      [ document.filename, document.description ].compact.join(" ").tr("_", " ")
    end
  end
end
