# frozen_string_literal: true

# M4.5 p1.04: staff-only W-2c / W-3c correction batches with per-employee
# correction items, encrypted Previously Reported / Correct SSNs, per-agency
# original linkage, and furnishing tracking, isolated by tenant RLS.
class CreateW2cCorrectionBatches < ActiveRecord::Migration[8.1]
  TABLES = %w[
    w2c_correction_batches
    w2c_correction_items
  ].freeze

  FORBIDDEN_REFERENCE_KEYS_SQL = "ARRAY['document_id', 'client_document_id', 'external_original_document_id']"
  PLAINTEXT_SSN_PATTERN_SQL = "'^[[:space:]]*[0-9]{3}-?[0-9]{2}-?[0-9]{4}[[:space:]]*$'"
  # Mirrors W2c::Fields::FORBIDDEN_KEY_PATTERN, SSN_TEXT_PATTERN, and
  # CANONICAL_MONEY_PATTERN. Checked at every depth of the JSONB columns, so
  # even direct SQL cannot store a nested SSN key or an SSN-shaped string.
  SSN_KEY_REGEX = "^(.*_)?(ssn|tin)(_.*)?$|social_security_number|taxpayer_identification_number"
  SSN_TEXT_REGEX = "(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)"
  CANONICAL_MONEY_REGEX = "^-?[0-9]+[.][0-9]{2}$"
  # W2c::Fields::MONEY_FIELDS: the only keys (with Box 12 codes) whose
  # canonical amounts may look like nine digits.
  MONEY_KEY_REGEX = "^(wages_tips_other_comp|guam_income_tax_withheld|social_security_wages|social_security_tax_withheld|" \
    "medicare_wages_tips|medicare_tax_withheld|social_security_tips|nonqualified_plans)$"
  # An SSN-shaped string, or a JSON number whose whole part has nine digits.
  SSN_VALUE_FILTER = "(@.type() == \"string\" && @ like_regex \"#{SSN_TEXT_REGEX}\" || " \
    "@.type() == \"number\" && @.abs() >= 100000000 && @.abs() < 1000000000)"
  MONEY_STRING_FILTER = %((@.type() == "string" && @ like_regex "#{CANONICAL_MONEY_REGEX}"))
  # W2c::Fields::BOX12_CODE_PATTERN: only a canonical amount under a valid
  # Box 12 code is a box amount.
  BOX12_MONEY_PAIR_FILTER = %((@.key like_regex "^[A-Z]{1,2}$" && @.value.type() == "string" && @.value like_regex "#{CANONICAL_MONEY_REGEX}"))
  # SHA-256 hex digest binding SSA Complete to an external original.
  DIGEST_PAIR_FILTER = %((@.key == "external_reference_fingerprint" && @.value.type() == "string" && @.value like_regex "^[0-9a-f]{64}$"))

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_batches_table
    create_items_table
    install_rls_policies
  end

  def down
    if connection.select_value("SELECT 1 FROM schema_migrations WHERE version = '20261206030100'")
      raise ActiveRecord::IrreversibleMigration,
        "Roll back 20261206030100_protect_w2c_retained_documents before rolling back 20261206030000_create_w2c_correction_batches"
    end

    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration,
        "W-2c correction batches and their retained proof must be kept. Turn off the module switch and roll back application code instead."
    end

    drop_table :w2c_correction_items
    drop_table :w2c_correction_batches
  end

  private

  def no_nested_ssn_keys_sql(column)
    %(NOT jsonb_path_exists(#{column}, 'lax $.** ? (@.type() == "object").keyvalue() ? (@.key like_regex "#{SSN_KEY_REGEX}" flag "i" || @.key like_regex "#{SSN_TEXT_REGEX}")'))
  end

  # Free text: no SSN-shaped string at any depth, with no money exemption.
  def no_nested_ssn_text_sql(column)
    %(NOT jsonb_path_exists(#{column}, 'lax $.** ? #{SSN_VALUE_FILTER}'))
  end

  def no_ssn_text_paths_sql(column, paths)
    paths.map { |path| %(NOT jsonb_path_exists(#{column}, 'strict #{path}')) }.join(" AND ")
  end

  # Strict-mode paths (no array unwrapping) finding SSN-shaped text in W-2c
  # box values reached by +object_path+. A canonical amount is allowed only
  # directly under a money field or a valid Box 12 code; everything else (names,
  # Box 13, Box 14b, changed_fields, nested values) is free text.
  def box_values_ssn_paths(object_path)
    pairs = "#{object_path} ? (@.type() == \"object\").keyvalue()"
    money_key = %(@.key like_regex "#{MONEY_KEY_REGEX}")
    [
      "#{object_path} ? (@.type() != \"object\").** ? #{SSN_VALUE_FILTER}",
      %(#{pairs} ? (!(#{money_key} || @.key == "box12")).value.** ? #{SSN_VALUE_FILTER}),
      "#{pairs} ? (#{money_key}).value ? (!#{MONEY_STRING_FILTER}).** ? #{SSN_VALUE_FILTER}",
      %(#{pairs} ? (@.key == "box12").value ? (@.type() != "object").** ? #{SSN_VALUE_FILTER}),
      %(#{pairs} ? (@.key == "box12").value ? (@.type() == "object").keyvalue() ? (!#{BOX12_MONEY_PAIR_FILTER}).value.** ? #{SSN_VALUE_FILTER})
    ]
  end

  def box_values_no_ssn_text_sql(column)
    no_ssn_text_paths_sql(column, box_values_ssn_paths("$"))
  end

  # Only each adjustment's "values" holds box amounts; its reason, proof
  # reference, and dates are free text.
  def baseline_adjustments_no_ssn_text_sql(column)
    entries = %($ ? (@.type() == "array")[*])
    pairs = %(#{entries} ? (@.type() == "object").keyvalue())
    no_ssn_text_paths_sql(column, [
      %($ ? (@.type() != "array").** ? #{SSN_VALUE_FILTER}),
      %(#{entries} ? (@.type() != "object").** ? #{SSN_VALUE_FILTER}),
      %(#{pairs} ? (@.key != "values").value.** ? #{SSN_VALUE_FILTER}),
      *box_values_ssn_paths(%(#{pairs} ? (@.key == "values").value))
    ])
  end

  # Free text, except the SHA-256 digest of the external original SSA
  # Complete was confirmed against (hex can hold nine digits in a row).
  def ssa_complete_metadata_no_ssn_text_sql(column)
    no_ssn_text_paths_sql(column, [
      %($ ? (@.type() != "object").** ? #{SSN_VALUE_FILTER}),
      %($ ? (@.type() == "object").keyvalue() ? (!#{DIGEST_PAIR_FILTER}).value.** ? #{SSN_VALUE_FILTER})
    ])
  end

  def nullable_sql(column, check)
    "(#{column} IS NULL OR #{check})"
  end

  def no_ssn_text_sql(column)
    "(#{column} IS NULL OR #{column} !~ '#{SSN_TEXT_REGEX}')"
  end

  def create_batches_table
    create_table :w2c_correction_batches do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.integer :tax_year, null: false
      t.integer :sequence_number, null: false
      t.jsonb :target_agencies, null: false, default: %w[ssa drt]
      t.string :status, null: false, default: "draft"
      t.bigint :ssa_original_filing_record_id
      t.bigint :drt_original_filing_record_id
      t.jsonb :ssa_external_original_reference
      t.bigint :ssa_external_original_document_id
      t.jsonb :drt_external_original_reference
      t.bigint :drt_external_original_document_id
      t.boolean :ssa_original_complete_verified, null: false, default: false
      t.jsonb :ssa_original_complete_metadata, null: false, default: {}
      t.string :ssa_submission_channel
      t.boolean :manual_ssa_review_required, null: false, default: false
      t.bigint :ssa_filing_record_id
      t.bigint :drt_filing_record_id
      t.jsonb :drt_sibling_tracking, null: false, default: {}
      t.datetime :baseline_verified_at
      t.references :baseline_verified_by, index: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.jsonb :baseline_adjustments, null: false, default: []
      t.jsonb :shared_baseline_attestation, null: false, default: {}
      t.text :reason_summary
      t.string :inputs_fingerprint
      t.references :prepared_by, index: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.references :reviewed_by, index: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :reviewed_at
      t.integer :lock_version, null: false, default: 0
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_w2c_correction_batches_tenant_key
      t.index %i[company_id tax_year sequence_number], unique: true, name: :idx_w2c_correction_batches_sequence
      t.index %i[company_id status tax_year], name: :idx_w2c_correction_batches_company_status
      t.index %i[company_id ssa_original_filing_record_id],
        where: "ssa_original_filing_record_id IS NOT NULL", name: :idx_w2c_batches_ssa_original
      t.index %i[company_id drt_original_filing_record_id],
        where: "drt_original_filing_record_id IS NOT NULL", name: :idx_w2c_batches_drt_original
      t.index %i[company_id ssa_external_original_document_id],
        where: "ssa_external_original_document_id IS NOT NULL", name: :idx_w2c_batches_ssa_external_document
      t.index %i[company_id drt_external_original_document_id],
        where: "drt_external_original_document_id IS NOT NULL", name: :idx_w2c_batches_drt_external_document
      t.index %i[company_id ssa_filing_record_id],
        where: "ssa_filing_record_id IS NOT NULL", name: :idx_w2c_batches_ssa_filing
      t.index %i[company_id drt_filing_record_id],
        where: "drt_filing_record_id IS NOT NULL", name: :idx_w2c_batches_drt_filing

      t.check_constraint "tax_year >= 2000 AND tax_year <= 2200", name: :w2c_batches_tax_year_check
      t.check_constraint "sequence_number >= 1", name: :w2c_batches_sequence_number_check
      t.check_constraint <<~SQL.squish, name: :w2c_batches_target_agencies_check
        target_agencies IN ('["ssa", "drt"]'::jsonb, '["ssa"]'::jsonb, '["drt"]'::jsonb)
      SQL
      t.check_constraint "status IN ('draft', 'reviewed', 'ready_to_file', 'filed', 'voided')",
        name: :w2c_batches_status_check
      t.check_constraint <<~SQL.squish, name: :w2c_batches_ssa_submission_channel_check
        ssa_submission_channel IS NULL OR ssa_submission_channel IN ('efw2c_upload', 'bso_direct_entry', 'paper_ssa', 'not_applicable_guam_only')
      SQL
      t.check_constraint <<~SQL.squish, name: :w2c_batches_external_reference_shape_check
        (ssa_external_original_reference IS NULL OR (jsonb_typeof(ssa_external_original_reference) = 'object'
          AND NOT (ssa_external_original_reference ?| #{FORBIDDEN_REFERENCE_KEYS_SQL})))
        AND (drt_external_original_reference IS NULL OR (jsonb_typeof(drt_external_original_reference) = 'object'
          AND NOT (drt_external_original_reference ?| #{FORBIDDEN_REFERENCE_KEYS_SQL})))
      SQL
      t.check_constraint <<~SQL.squish, name: :w2c_batches_original_source_exclusive_check
        (ssa_original_filing_record_id IS NULL OR (ssa_external_original_reference IS NULL AND ssa_external_original_document_id IS NULL))
        AND (drt_original_filing_record_id IS NULL OR (drt_external_original_reference IS NULL AND drt_external_original_document_id IS NULL))
      SQL
      t.check_constraint <<~SQL.squish, name: :w2c_batches_jsonb_shape_check
        jsonb_typeof(ssa_original_complete_metadata) = 'object'
        AND jsonb_typeof(drt_sibling_tracking) = 'object'
        AND jsonb_typeof(baseline_adjustments) = 'array'
        AND jsonb_typeof(shared_baseline_attestation) = 'object'
      SQL
      t.check_constraint <<~SQL.squish, name: :w2c_batches_no_ssn_keys_check
        #{no_nested_ssn_keys_sql(:baseline_adjustments)}
        AND #{no_nested_ssn_keys_sql(:drt_sibling_tracking)}
        AND #{no_nested_ssn_keys_sql(:ssa_original_complete_metadata)}
        AND #{no_nested_ssn_keys_sql(:shared_baseline_attestation)}
        AND #{nullable_sql(:ssa_external_original_reference, no_nested_ssn_keys_sql(:ssa_external_original_reference))}
        AND #{nullable_sql(:drt_external_original_reference, no_nested_ssn_keys_sql(:drt_external_original_reference))}
      SQL
      t.check_constraint <<~SQL.squish, name: :w2c_batches_no_ssn_text_check
        #{no_ssn_text_sql(:reason_summary)}
        AND #{baseline_adjustments_no_ssn_text_sql(:baseline_adjustments)}
        AND #{no_nested_ssn_text_sql(:drt_sibling_tracking)}
        AND #{ssa_complete_metadata_no_ssn_text_sql(:ssa_original_complete_metadata)}
        AND #{no_nested_ssn_text_sql(:shared_baseline_attestation)}
        AND #{nullable_sql(:ssa_external_original_reference, no_nested_ssn_text_sql(:ssa_external_original_reference))}
        AND #{nullable_sql(:drt_external_original_reference, no_nested_ssn_text_sql(:drt_external_original_reference))}
      SQL
      t.check_constraint "inputs_fingerprint IS NULL OR inputs_fingerprint ~ '^[0-9a-f]{64}$'",
        name: :w2c_batches_inputs_fingerprint_check
      t.check_constraint <<~SQL.squish, name: :w2c_batches_reviewed_requires_verification_check
        status NOT IN ('reviewed', 'ready_to_file', 'filed')
        OR (baseline_verified_at IS NOT NULL AND reviewed_at IS NOT NULL AND reviewed_by_id IS NOT NULL)
      SQL
      t.check_constraint <<~SQL.squish, name: :w2c_batches_ready_requires_fingerprint_check
        status NOT IN ('ready_to_file', 'filed') OR inputs_fingerprint IS NOT NULL
      SQL
      t.check_constraint <<~SQL.squish, name: :w2c_batches_ready_requires_ssa_complete_check
        status NOT IN ('ready_to_file', 'filed') OR NOT (target_agencies ? 'ssa') OR ssa_original_complete_verified = true
      SQL
      t.check_constraint <<~SQL.squish, name: :w2c_batches_baseline_verifier_check
        (baseline_verified_at IS NULL) = (baseline_verified_by_id IS NULL)
      SQL
    end

    {
      ssa_original_filing_record_id: :payroll_filing_records,
      drt_original_filing_record_id: :payroll_filing_records,
      ssa_filing_record_id: :payroll_filing_records,
      drt_filing_record_id: :payroll_filing_records,
      ssa_external_original_document_id: :client_documents,
      drt_external_original_document_id: :client_documents
    }.each do |column, target|
      add_foreign_key :w2c_correction_batches, target,
        column: [ column, :company_id ],
        primary_key: %i[id company_id],
        name: "fk_w2c_batches_#{column.to_s.delete_suffix('_id')}_tenant",
        on_delete: :restrict
    end
  end

  def create_items_table
    create_table :w2c_correction_items do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :w2c_correction_batch_id, null: false
      t.bigint :employee_id, null: false
      t.text :before_ssn
      t.text :after_ssn
      t.jsonb :before_values, null: false, default: {}
      t.jsonb :after_values, null: false, default: {}
      t.jsonb :delta_values, null: false, default: {}
      t.text :correction_reason
      t.boolean :touches_federal_fica, null: false, default: false
      t.boolean :touches_guam_withholding, null: false, default: false
      t.string :furnishing_method, null: false, default: "pending"
      t.datetime :furnished_at
      t.references :furnished_by, index: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_w2c_correction_items_tenant_key
      t.index %i[w2c_correction_batch_id employee_id], unique: true, name: :idx_w2c_correction_items_batch_employee
      t.index %i[company_id employee_id], name: :idx_w2c_correction_items_company_employee

      t.check_constraint <<~SQL.squish, name: :w2c_items_values_shape_check
        jsonb_typeof(before_values) = 'object'
        AND jsonb_typeof(after_values) = 'object'
        AND jsonb_typeof(delta_values) = 'object'
      SQL
      t.check_constraint <<~SQL.squish, name: :w2c_items_values_no_ssn_keys_check
        #{no_nested_ssn_keys_sql(:before_values)}
        AND #{no_nested_ssn_keys_sql(:after_values)}
        AND #{no_nested_ssn_keys_sql(:delta_values)}
      SQL
      t.check_constraint <<~SQL.squish, name: :w2c_items_values_no_ssn_text_check
        #{no_ssn_text_sql(:correction_reason)}
        AND #{box_values_no_ssn_text_sql(:before_values)}
        AND #{box_values_no_ssn_text_sql(:after_values)}
        AND #{box_values_no_ssn_text_sql(:delta_values)}
      SQL
      t.check_constraint <<~SQL.squish, name: :w2c_items_ssn_ciphertext_check
        (before_ssn IS NULL OR before_ssn !~ #{PLAINTEXT_SSN_PATTERN_SQL})
        AND (after_ssn IS NULL OR after_ssn !~ #{PLAINTEXT_SSN_PATTERN_SQL})
      SQL
      t.check_constraint "furnishing_method IN ('pending', 'paper_handed', 'paper_mailed', 'portal')",
        name: :w2c_items_furnishing_method_check
      t.check_constraint <<~SQL.squish, name: :w2c_items_furnishing_actor_check
        (furnishing_method = 'pending' AND furnished_at IS NULL AND furnished_by_id IS NULL)
        OR (furnishing_method <> 'pending' AND furnished_at IS NOT NULL AND furnished_by_id IS NOT NULL)
      SQL
    end

    add_foreign_key :w2c_correction_items, :w2c_correction_batches,
      column: %i[w2c_correction_batch_id company_id],
      primary_key: %i[id company_id],
      name: :fk_w2c_items_batch_tenant,
      on_delete: :restrict
    add_foreign_key :w2c_correction_items, :employees,
      column: %i[employee_id company_id],
      primary_key: %i[id company_id],
      name: :fk_w2c_items_employee_tenant,
      on_delete: :restrict
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")

    TABLES.each do |table_name|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table_name}', NULL, NULL, false)"
      next unless rls_enforced

      execute "ALTER TABLE #{table_name} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table_name} FORCE ROW LEVEL SECURITY"
    end
  end
end
