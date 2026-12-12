# frozen_string_literal: true

module Timekeeping
  module PracticeChoices
    # The organization's own Tax Practice clients, service types and tasks in
    # the shape of Cornerstone Tax's Work Choices v1 feed, so Sync mirrors
    # them (source NATIVE_SOURCE) exactly as it mirrors that feed (p4.05).
    #
    # - clients: every TaxClient, archived ones as "archived" (so work already
    #   recorded keeps its choice and nothing new goes to them), named as Tax
    #   Practice shows them. Tax Practice has no client merge, so none is
    #   "merged".
    # - categories: every PracticeServiceType, active while it is active.
    # - tasks: every PracticeServiceTask, active while it and its type are.
    #
    # The catalog revision is a digest of the lists, so an unchanged catalog
    # only records the check.
    #
    # Reads in an audited Tax system scope, which must not be entered inside
    # another scope: callers read first, then enter the practice company's
    # scope to run Sync with the payload.
    class NativeFeed
      REASON = "Mirror Tax Practice clients and services as practice timekeeping choices"
      ACTION = "timekeeping_native_practice_choices_read"

      def initialize(organization:, actor: self.class.name)
        @organization = organization
        @actor = actor
      end

      # Same as TaxWorkHours::ChoicesClient#fetch, for Sync's client:.
      def fetch
        RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
        TenantScope.as_tax_system(reason: REASON, actor: @actor, organization_id: @organization.id, action: ACTION) { payload }
      end

      private

      def payload
        lists = { "clients" => clients, "categories" => categories, "tasks" => tasks }
        {
          "schema_version" => "1.0",
          "source" => NATIVE_SOURCE,
          "generated_at" => Time.current.utc.iso8601,
          "catalog_revision" => "native-#{Digest::SHA256.hexdigest(JSON.generate(lists)).first(32)}",
          **lists
        }
      end

      def clients
        TaxClient.for_organization(@organization).order(:id).map do |client|
          {
            "id" => client.id, "name" => client.display_name.to_s.strip.first(TaxWorkHours::ChoicesClient::NAME_MAX).strip,
            "system_kind" => client.system_kind, "status" => client.archived? ? "archived" : "active",
            "status_effective_at" => client.archived_at&.utc&.iso8601, "merged_into_client_id" => nil, "current_client_id" => client.id
          }
        end
      end

      def categories
        service_types.map do |type|
          { "id" => type.id, "name" => type.name, "internal" => false, "is_active" => type.is_active, "position" => type.position }
        end
      end

      def tasks
        active_types = service_types.select(&:is_active).to_set(&:id)
        PracticeServiceTask.for_organization(@organization).order(:practice_service_type_id, :position, :id).map do |task|
          { "id" => task.id, "category_id" => task.practice_service_type_id, "name" => task.name,
            "is_active" => task.is_active && active_types.include?(task.practice_service_type_id), "position" => task.position }
        end
      end

      def service_types
        @service_types ||= PracticeServiceType.for_organization(@organization).order(:position, :id).to_a
      end
    end
  end
end
