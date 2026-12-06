# frozen_string_literal: true

module ClientOperatingProfiles
  # Starting values for a version split from a version 1 workbook backfill
  # baseline. EffectiveSettings skips that baseline (legacy_workbook_baseline?)
  # and resolves the workbook from the company's intake settings, pay schedule
  # and adapter defaults, but it reads the split version. So the split version
  # stores the tip treatment the workbook resolved, not the baseline's stored
  # option, and leaves required sources unset so the company's own (or the
  # adapter's default) roles keep applying. Overtime and workweek keep
  # following the schedule through the workbook defaults marker. Payroll
  # resolves the same before and after the split; each writer audits any
  # difference from the baseline's stored options in changed_fields, so
  # operating_profiles:parity still explains the new version. An edit that
  # differs only from the resolved values (setting the stored tip treatment
  # back) records them as baseline_split resolved values instead.
  #
  # Shared by every writer that splits a version from a baseline
  # (UpdateService and EmployeeAppSwitch::ProfileWriter). Call before the
  # baseline's dates change.
  module BaselineSplit
    SOURCE_TYPE = "cornerstone_workbook"

    def self.values(company:, baseline:, values:, on:)
      return values unless baseline.legacy_workbook_baseline?

      settings = PayrollIntake::EffectiveSettings.for(company: company, source_type: SOURCE_TYPE, on: on,
        preloaded_profile: baseline)
      values.merge("tips.default" => settings.tips_default, "intake.required_sources" => nil)
    end
  end
end
