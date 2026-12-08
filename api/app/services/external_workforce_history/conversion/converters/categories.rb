# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    module Converters
      # AIRE time_categories -> work categories (name, key as code, active flag).
      class Categories < Base
        def call(record, _children)
          row = data(record)
          name = Parsing.text(row["name"], 120)
          raise Unmatched.new("category_name_missing", "AIRE category #{record.source_id} has no name.", owner: "source_data") unless name

          code = Parsing.text(row["key"], 40)
          active = row["is_active"] != false
          if active
            scope = TimekeepingWorkCategory.where(company_id: ctx.company.id, status: "active")
            conflict = scope.where("lower(btrim(name)) = ?", name.downcase).exists? ||
              (code && scope.where("lower(btrim(code)) = ?", code.downcase).exists?)
            if conflict
              raise Unmatched.new("native_name_conflict", "An active work category named \"#{name}\" (or with key #{code.inspect}) already exists. Rename or archive it, then run the conversion again.")
            end
          end

          category = TimekeepingWorkCategory.create!(
            company_id: ctx.company.id, name: name, code: code, status: active ? "active" : "archived",
            archived_at: active ? nil : ctx.now, archived_by_user_id: active ? nil : ctx.actor.id, created_by_user_id: ctx.actor.id
          )
          result(category, { "source_key" => code, "is_active" => active, "description" => Parsing.text(row["description"], 500) })
        end
      end
    end
  end
end
