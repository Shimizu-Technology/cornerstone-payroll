# frozen_string_literal: true

module ClientProfitability
  # Which client and staff link a row of hours counts under, shared by the
  # report and the link queue so both always agree (p4.05, #997).
  #
  # With the organization's Tax Practice timekeeping master off (native:
  # false) this is the lookup profitability always made: the link for the
  # row's legacy Tax client or Tax user ID.
  #
  # With it on:
  # - Clients match by native Tax client ID. A row with no native ID (not
  #   mapped yet) matches by its legacy ID, as before. A row with a native ID
  #   no link carries falls back to the link for its legacy ID only when that
  #   link has no native ID of its own or the same one: a link recorded for a
  #   different native client is never used, so legacy and native IDs that
  #   happen to be equal never cross.
  # - Staff keep the link for their own legacy Tax user ID first, so a person
  #   the crosswalk didn't bind (terminated or unlinked, native_user_id nil)
  #   is matched exactly as before. A login with no link of its own matches
  #   the link of the same native user (two legacy logins of one person).
  class LinkResolver
    attr_reader :native

    # client_links and staff_links: the active links profitability may use.
    def initialize(client_links:, staff_links:, native:)
      @native = native
      @client_links = client_links.index_by(&:tax_client_id)
      @staff_links = staff_links.index_by(&:tax_user_id)
      return unless native

      @client_links_by_native = client_links.select(&:native_tax_client_id).group_by(&:native_tax_client_id)
                                            .transform_values { |links| links.min_by(&:tax_client_id) }
      @staff_links_by_native = staff_links.select(&:native_user_id).group_by(&:native_user_id)
                                          .transform_values { |links| links.min_by(&:tax_user_id) }
    end

    def client_link(tax_client_id, native_tax_client_id)
      return @client_links[tax_client_id] unless @native && native_tax_client_id

      @client_links_by_native[native_tax_client_id] || begin
        link = @client_links[tax_client_id]
        link if link && [ nil, native_tax_client_id ].include?(link.native_tax_client_id)
      end
    end

    def staff_link(tax_user_id, native_user_id)
      own = @staff_links[tax_user_id]
      return own if own || !@native || native_user_id.nil?

      @staff_links_by_native[native_user_id]
    end
  end
end
