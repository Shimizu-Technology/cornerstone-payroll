# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    module Converters
      # AIRE schedule_time_presets -> schedule presets.
      class Presets < Base
        def call(record, _children)
          row = data(record)
          name = Parsing.text(row["label"], 120)
          starts = Parsing.minutes_of_day(row["start_time"])
          ends = Parsing.minutes_of_day(row["end_time"])
          raise Unmatched.new("preset_label_missing", "AIRE preset #{record.source_id} has no label.", owner: "source_data") unless name
          unless starts && ends && starts != ends
            raise Unmatched.new("preset_window_invalid", "AIRE preset #{name.inspect} needs two different start and end times.", owner: "source_data")
          end

          active = row["active"] != false
          if active && TimekeepingSchedulePreset.where(company_id: ctx.company.id, status: "active").where("lower(btrim(name)) = ?", name.downcase).exists?
            raise Unmatched.new("native_name_conflict", "An active schedule preset named \"#{name}\" already exists. Rename or archive it, then run the conversion again.")
          end

          preset = TimekeepingSchedulePreset.create!(
            company_id: ctx.company.id, name: name, start_time_minutes: starts, end_time_minutes: ends, crosses_midnight: ends < starts,
            status: active ? "active" : "archived", archived_at: active ? nil : ctx.now, archived_by_user_id: active ? nil : ctx.actor.id,
            created_by_user_id: ctx.actor.id
          )
          result(preset, { "position" => row["position"], "active" => active })
        end
      end
    end
  end
end
