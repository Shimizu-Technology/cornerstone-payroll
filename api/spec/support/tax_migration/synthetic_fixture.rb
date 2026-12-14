# frozen_string_literal: true

# A synthetic cornerstone-tax snapshot for the Phase 4 migration specs (#994):
# all 23 migrated tables plus the timekeeping rows their history points at,
# shaped like the legacy schema (backend/db/schema.rb at 9b7d0b3+). Every
# name, email, address, routing and account number is invented.
#
# It covers spec Testing #5: active grant-linked staff, a payroll_only_*
# placeholder, terminated/unlinked staff, staff pointing at an unlinked grant,
# portal clients with and without a client; documents over 25 MB and at the
# 50 MB limit (generated in 64 KB chunks, never held in memory); staff drafts
# and client-visible files; encrypted and plaintext legacy bank rows (under a
# synthetic legacy keyset); template-task ID arrays with a forward
# reference; a payroll template, assignment and cycle; audit logs mixing Tax
# and timekeeping events (one carrying bank numbers); timekeeping and
# unmapped settings; legacy intake submissions; Payroll work_hour_*
# rows whose legacy IDs overlap native IDs; and messy legacy text (dashed bank
# numbers, doubled spaces, a fee label over 120 characters, a padded document
# type) that must import the same way twice. Enum values are the ones the
# legacy forms stored: intake filing statuses (married, married_separate,
# hoh, other, a padded mixed-case one), mixed-case statuses and stage
# slugs, and template task offsets from cycle_start or cycle_end, in days
# or hours.
module TaxMigrationFixture
  LEGACY_PRIMARY_KEY = "synthetic-legacy-primary-key-for-specs-only-0001"
  LEGACY_SALT = "synthetic-legacy-derivation-salt-for-specs-0001"
  # Checksum-valid routing numbers with prefixes no Federal Reserve district
  # uses (95, 98), so neither can be a real bank's.
  ENCRYPTED_ROUTING = "954321877"
  ENCRYPTED_ACCOUNT = "7319024568"
  PLAINTEXT_ROUTING = "987654320"
  PLAINTEXT_ACCOUNT = "5550001234567"
  BANK_VALUES = [ ENCRYPTED_ROUTING, ENCRYPTED_ACCOUNT, PLAINTEXT_ROUTING, PLAINTEXT_ACCOUNT ].freeze
  # A legacy fee label longer than Payroll's 120 characters.
  LONG_FEE_LABEL = "Amended schedule review #{'and supporting statements ' * 5}".strip
  LARGE_DOCUMENT_BYTES = 26.megabytes + 4_321
  MAX_DOCUMENT_BYTES = TaxReturnDocument::MAX_BYTES
  T0 = Time.utc(2026, 1, 15, 9, 0, 0)

  Snapshot = Data.define(:source, :objects, :decryptor)

  # A file streamed from a seed in 64 KB chunks, so a 50 MB document costs
  # one chunk of memory however often it's read.
  class GeneratedObject
    CHUNK_BYTES = 64.kilobytes
    attr_reader :byte_size

    def initialize(seed:, byte_size:)
      @seed = seed
      @byte_size = byte_size
    end

    def each_chunk
      random = Random.new(@seed)
      remaining = @byte_size
      while remaining.positive?
        size = [ CHUNK_BYTES, remaining ].min
        yield random.bytes(size)
        remaining -= size
      end
    end
  end

  module_function

  def decryptor
    TaxMigration::LegacyBankDecryptor.new(primary_keys: [ LEGACY_PRIMARY_KEY ], key_derivation_salt: LEGACY_SALT)
  end

  # payroll_user_ids: { admin:, employee:, placeholder:, stale: } Payroll
  # users the grant-linked legacy staff point at, and payroll_grant_ids the
  # same keys' Payroll grants. large_documents: false swaps the 26 MB and
  # 50 MB files for small ones where a spec doesn't need them.
  def build(payroll_user_ids: {}, payroll_grant_ids: {}, large_documents: true)
    legacy = decryptor
    tables = {
      "users" => users(payroll_user_ids, payroll_grant_ids), "clients" => clients(legacy), "client_contacts" => client_contacts,
      "dependents" => dependents, "service_types" => service_types, "service_tasks" => service_tasks,
      "client_service_types" => client_service_types, "workflow_stages" => workflow_stages, "tax_returns" => tax_returns,
      "income_sources" => income_sources, "workflow_events" => workflow_events, "documents" => documents,
      "intake_submissions" => intake_submissions, "operation_templates" => operation_templates,
      "operation_template_tasks" => operation_template_tasks, "client_operation_assignments" => client_operation_assignments,
      "operation_cycles" => operation_cycles, "operation_tasks" => operation_tasks, "daily_tasks" => daily_tasks,
      "transmittals" => transmittals, "notifications" => notifications, "settings" => settings, "audit_logs" => audit_logs,
      "time_categories" => time_categories, "time_entries" => time_entries, "time_period_locks" => time_period_locks
    }
    Snapshot.new(TaxMigration::MemorySource.new(tables), TaxMigration::MemoryObjectSource.new(objects(large_documents)), legacy)
  end

  def at(days, hours = 0)
    T0 + days.days + hours.hours
  end

  def stamps(days)
    { "created_at" => at(days), "updated_at" => at(days, 1) }
  end

  # grants[:stale] is one the former reviewer (user 4) was unlinked from;
  # the other is past every grant the spec supplied, so it never names one.
  def users(ids, grants = {})
    grants = { admin: 101, employee: 102, placeholder: 103, stale: 104 }.merge(grants)
    unused_grant_id = (grants.values.compact.map(&:to_i).max || 100) + 50
    staff = { "phone" => nil, "flexible_hours" => false, "shared_staff_login_migrated_at" => nil, "client_id" => nil,
              "terminated_at" => nil, "terminated_by_id" => nil, "termination_effective_on" => nil,
              "termination_reason" => nil, "last_unlinked_payroll_user_id" => nil, "unlinked_payroll_grant_ids" => [] }
    [
      staff.merge("id" => 1, "clerk_id" => "user_fixture_admin", "email" => "preparer.alpha@example.test", "first_name" => "Preparer",
        "last_name" => "Alpha", "role" => "admin", "employment_status" => "active", "payroll_user_id" => ids[:admin],
        "payroll_grant_id" => grants[:admin], "payroll_clerk_id" => "user_fixture_payroll_admin", "payroll_issuer" => "https://clerk.example.test",
        **stamps(-300)),
      staff.merge("id" => 2, "clerk_id" => "user_fixture_employee", "email" => "preparer.bravo@example.test", "first_name" => "Preparer",
        "last_name" => "Bravo", "role" => "employee", "employment_status" => "active", "payroll_user_id" => ids[:employee],
        "payroll_grant_id" => grants[:employee], "payroll_clerk_id" => "user_fixture_payroll_employee",
        "payroll_issuer" => "https://clerk.example.test", **stamps(-290)),
      # A Payroll-only placeholder login (cornerstone-tax PR #80).
      staff.merge("id" => 3, "clerk_id" => "payroll_only_fixture_3", "email" => "placeholder.staff@example.test",
        "first_name" => "Placeholder", "last_name" => "Staff", "role" => "employee", "employment_status" => "active",
        "payroll_user_id" => ids[:placeholder], "payroll_grant_id" => grants[:placeholder], "payroll_clerk_id" => nil, "payroll_issuer" => nil,
        **stamps(-200)),
      # Terminated and unlinked: kept only as a historical name.
      staff.merge("id" => 4, "clerk_id" => "user_fixture_former", "email" => "former.reviewer@example.test", "first_name" => "Former",
        "last_name" => "Reviewer", "role" => "employee", "employment_status" => "terminated", "payroll_user_id" => nil,
        "payroll_grant_id" => nil, "payroll_clerk_id" => nil, "payroll_issuer" => nil, "terminated_at" => at(-30),
        "terminated_by_id" => 1, "termination_effective_on" => at(-30).to_date, "termination_reason" => "Fixture separation",
        "last_unlinked_payroll_user_id" => 9_004, "unlinked_payroll_grant_ids" => [ grants[:stale], unused_grant_id ].uniq, **stamps(-280)),
      staff.merge("id" => 5, "clerk_id" => "user_fixture_client", "email" => "Taxpayer.One@Example.test", "first_name" => "Taxpayer",
        "last_name" => "One", "role" => "client", "employment_status" => "active", "payroll_user_id" => nil,
        "payroll_grant_id" => nil, "payroll_clerk_id" => nil, "payroll_issuer" => nil, "client_id" => 1, **stamps(-100)),
      # Active, but linked to a grant user 4 was unlinked from: never re-bound.
      staff.merge("id" => 6, "clerk_id" => "user_fixture_stale", "email" => "stale.link@example.test", "first_name" => "Stale",
        "last_name" => "Link", "role" => "employee", "employment_status" => "active", "payroll_user_id" => ids[:stale],
        "payroll_grant_id" => grants[:stale], "payroll_clerk_id" => nil, "payroll_issuer" => nil, **stamps(-150)),
      # A pending portal invite that never reached a client.
      staff.merge("id" => 7, "clerk_id" => "pending_fixture_7", "email" => "pending.client@example.test", "first_name" => nil,
        "last_name" => nil, "role" => "client", "employment_status" => "active", "payroll_user_id" => nil,
        "payroll_grant_id" => nil, "payroll_clerk_id" => nil, "payroll_issuer" => nil, "client_id" => nil, **stamps(-90))
    ]
  end

  def client(id, **values)
    {
      "id" => id, "client_type" => "individual", "first_name" => nil, "last_name" => nil, "business_name" => nil, "email" => nil,
      "phone" => nil, "mailing_address" => nil, "filing_status" => nil, "date_of_birth" => nil, "spouse_name" => nil,
      "spouse_dob" => nil, "notification_preference" => "email", "has_tax_returns" => true, "is_new_client" => false,
      "has_prior_year_return" => false, "changes_from_prior_year" => nil, "denied_eic_actc" => false,
      "denied_eic_actc_year" => nil, "has_crypto_transactions" => false, "other_income" => nil, "comments" => nil,
      "wants_direct_deposit" => false, "bank_account_type" => nil, "bank_routing_number_encrypted" => nil,
      "bank_account_number_encrypted" => nil, "system_kind" => nil, "archived_at" => nil, **stamps(-250 + id)
    }.merge(values.transform_keys(&:to_s))
  end

  def clients(legacy)
    [
      # Encrypted legacy refund bank row.
      client(1, first_name: "Taxpayer", last_name: "One", email: "taxpayer.one@example.test", phone: "671-555-0101",
        mailing_address: "100 Fixture Lane, Sampletown", filing_status: " Married ",
        date_of_birth: Date.new(1980, 4, 2), spouse_name: "Spouse One", spouse_dob: Date.new(1981, 6, 3),
        wants_direct_deposit: true, bank_account_type: "Checking",
        bank_routing_number_encrypted: legacy.legacy_ciphertext(ENCRYPTED_ROUTING),
        bank_account_number_encrypted: legacy.legacy_ciphertext(ENCRYPTED_ACCOUNT)),
      # Plaintext legacy bank row (written while the legacy keys were unset).
      client(2, first_name: "Taxpayer", last_name: "Two", email: "taxpayer.two@example.test", filing_status: "qualifying_widow",
        date_of_birth: Date.new(1975, 9, 9), wants_direct_deposit: true, bank_account_type: "savings",
        bank_routing_number_encrypted: PLAINTEXT_ROUTING.scan(/.{3}/).join("-"),
        bank_account_number_encrypted: " #{PLAINTEXT_ACCOUNT[0, 4]} #{PLAINTEXT_ACCOUNT[4..]} "),
      client(3, client_type: " Business", first_name: "Owner", last_name: "Three", business_name: "Fixture Business Co",
        email: "books@fixture-business.example.test", filing_status: "married_separate"),
      client(4, first_name: "Archived", last_name: "Client", archived_at: at(-20), filing_status: "other"),
      client(5, first_name: "Firm", last_name: "Internal", notification_preference: "none", system_kind: "internal"),
      # Created by a public intake whose email matched client 1 (needs_review).
      client(6, first_name: "Taxpayer", last_name: "One", email: "taxpayer.one@example.test", is_new_client: true,
        filing_status: "married"),
      client(7, first_name: "Intake", last_name: "Filer", email: "intake.filer@example.test", is_new_client: true,
        filing_status: "hoh", notification_preference: nil)
    ]
  end

  def client_contacts
    [
      { "id" => 1, "client_id" => 3, "first_name" => "Owner", "last_name" => "Three", "email" => "owner@fixture-business.example.test",
        "phone" => "671-555-0103", "role" => "Owner", "is_primary" => true, **stamps(-240) },
      { "id" => 2, "client_id" => 3, "first_name" => "Clerk", "last_name" => "Three", "email" => nil, "phone" => nil,
        "role" => "Bookkeeper", "is_primary" => false, **stamps(-239) }
    ]
  end

  def dependents
    [
      { "id" => 1, "client_id" => 1, "name" => "Child One", "date_of_birth" => Date.new(2015, 1, 1), "relationship" => "Son",
        "months_lived_with_client" => 12, "is_student" => true, "is_disabled" => false, "can_be_claimed_by_other" => false,
        **stamps(-230) },
      { "id" => 2, "client_id" => 1, "name" => nil, "date_of_birth" => nil, "relationship" => "Daughter",
        "months_lived_with_client" => nil, "is_student" => nil, "is_disabled" => nil, "can_be_claimed_by_other" => nil,
        **stamps(-229) }
    ]
  end

  def service_types
    [
      { "id" => 1, "name" => "  Individual   Return ", "description" => "Personal returns", "color" => "#3B82F6", "position" => 1,
        "is_active" => true, "internal" => false, "system_key" => nil, **stamps(-260) },
      { "id" => 2, "name" => "Bookkeeping", "description" => nil, "color" => "not-a-color", "position" => 2,
        "is_active" => false, "internal" => false, "system_key" => nil, **stamps(-260) },
      { "id" => 3, "name" => "Internal Admin", "description" => nil, "color" => nil, "position" => 3, "is_active" => true,
        "internal" => true, "system_key" => "internal_admin", **stamps(-260) }
    ]
  end

  def service_tasks
    [
      { "id" => 1, "service_type_id" => 1, "name" => "Prepare  return", "description" => nil, "position" => 1, "is_active" => true,
        **stamps(-259) },
      { "id" => 2, "service_type_id" => 1, "name" => "Review return", "description" => nil, "position" => 2, "is_active" => true,
        **stamps(-259) },
      { "id" => 3, "service_type_id" => 2, "name" => "Monthly close", "description" => "Close the books", "position" => 1,
        "is_active" => true, **stamps(-259) }
    ]
  end

  def client_service_types
    [ [ 1, 1, 1 ], [ 2, 3, 2 ], [ 3, 2, 1 ] ].map do |id, client_id, type_id|
      { "id" => id, "client_id" => client_id, "service_type_id" => type_id, **stamps(-220) }
    end
  end

  def workflow_stages
    defaults = %w[documents_pending in_preparation in_review ready_to_sign filing ready_for_pickup complete]
    stages = defaults.each_with_index.map do |slug, index|
      { "id" => index + 1, "slug" => index == 3 ? "Ready_To_Sign" : slug, "name" => slug.titleize, "description" => nil, "color" => "#64748B",
        "position" => index + 1, "is_active" => true, "notify_client" => %w[documents_pending ready_to_sign].include?(slug),
        **stamps(-300) }
    end
    stages << { "id" => 8, "slug" => " Waiting_On_IRS ", "name" => " Waiting  on   IRS", "description" => "Custom stage",
                "color" => "#F97316", "position" => 8, "is_active" => true, "notify_client" => false, **stamps(-150) }
  end

  def tax_return(id, client_id, **values)
    {
      "id" => id, "client_id" => client_id, "tax_year" => 2025, "return_type" => "individual", "form_type" => "general",
      "jurisdiction" => "both", "source" => "admin_created", "priority" => "normal", "due_on" => Date.new(2026, 4, 15),
      "workflow_stage_id" => nil, "assigned_to_id" => nil, "reviewed_by_id" => nil, "filing_status" => "not_filed",
      "filed_at" => nil, "drt_confirmation" => nil, "irs_confirmation" => nil, "signature_status" => "not_needed",
      "signature_requested_at" => nil, "signed_at" => nil, "tax_outcome_status" => "unknown", "tax_outcome_amount_cents" => 0,
      "tax_outcome_notes" => nil, "base_fee_cents" => 0, "fee_line_items" => [], "discount_amount_cents" => 0,
      "discount_reason" => nil, "amount_paid_cents" => 0, "payment_status" => "unpaid", "paid_at" => nil,
      "payment_notes" => nil, "portal_visible" => false, "documents_enabled" => true, "notes" => nil,
      "received_at" => at(-60), "completed_at" => nil, **stamps(-60 + id)
    }.merge(values.transform_keys(&:to_s))
  end

  def tax_returns
    [
      tax_return(1, 1, workflow_stage_id: 2, assigned_to_id: 2, reviewed_by_id: 4, base_fee_cents: 25_000,
        fee_line_items: [ { "label" => "Schedule C", "amount_cents" => 7_500 }, { "label" => LONG_FEE_LABEL } ],
        discount_amount_cents: 2_500,
        discount_reason: "Returning client", amount_paid_cents: 10_000, payment_status: "Partially_Paid",
        tax_outcome_status: "refund", tax_outcome_amount_cents: 123_456, portal_visible: true),
      # Filed before signatures were tracked: imported waived.
      tax_return(2, 2, workflow_stage_id: 7, assigned_to_id: 1, filing_status: " filed_irs", filed_at: at(-10),
        irs_confirmation: "FIXTURE-IRS-0002", completed_at: at(-9), base_fee_cents: 30_000, amount_paid_cents: 30_000,
        payment_status: "paid", paid_at: at(-12), tax_outcome_status: "tax_due", tax_outcome_amount_cents: 5_050),
      tax_return(3, 3, return_type: "business", form_type: "1120S", workflow_stage_id: 4, signature_status: "requested",
        signature_requested_at: at(-5), fee_line_items: [ { "description" => "Payroll filings", "amount_cents" => 12_345 } ],
        discount_amount_cents: 1_000, discount_reason: nil),
      tax_return(4, 6, source: "public_intake", workflow_stage_id: 1),
      tax_return(5, 7, source: "public_intake", workflow_stage_id: 8),
      tax_return(6, 1, tax_year: 2024, return_type: "prior_year", form_type: "1040", tax_outcome_status: "no_balance")
    ]
  end

  def income_sources
    [
      { "id" => 1, "tax_return_id" => 1, "source_type" => " W2", "payer_name" => "Employer   Sample", "notes" => nil,
        **stamps(-55) },
      { "id" => 2, "tax_return_id" => 1, "source_type" => "1099_int", "payer_name" => nil, "notes" => "Interest", **stamps(-55) },
      { "id" => 3, "tax_return_id" => 3, "source_type" => "business", "payer_name" => "Fixture Business Co", "notes" => nil,
        **stamps(-54) }
    ]
  end

  def workflow_events
    [
      [ 1, 1, "return_created", 1, "Return created", nil, nil ],
      [ 2, 1, "assigned", 1, "Assigned to Preparer Bravo", nil, "Preparer Bravo" ],
      [ 3, 1, "document_uploaded", 2, "Document uploaded: draft_return.pdf", nil, "draft_return.pdf" ],
      [ 4, 2, "status_changed", 4, "Status changed", "Filing", "Complete" ],
      [ 5, 2, "filing_updated", nil, nil, "not_filed", "filed_irs" ],
      [ 6, 1, "note_added", 3, "Note added", nil, nil ],
      [ 7, 4, "client_notified", nil, "Client notified", nil, nil ]
    ].map do |id, return_id, type, user_id, description, old_value, new_value|
      { "id" => id, "tax_return_id" => return_id, "event_type" => type, "user_id" => user_id, "description" => description,
        "old_value" => old_value, "new_value" => new_value, **stamps(-50 + id) }
    end
  end

  DOCUMENTS = [
    [ 1, 1, "w2_2025.pdf", " W2 ", "application/pdf", 5, "client", 2_048 ],
    [ 2, 1, "draft_return.pdf", "draft_return", "application/pdf", 2, "staff", 4_096 ],
    [ 3, 4, "id card.jpg", "id", "image/jpeg", nil, "intake", 3_000 ],
    [ 4, 2, "prior_return_scan.pdf", "prior_return", "application/pdf", 1, "staff", :large ],
    [ 5, 2, "final_return.pdf", "final_return", "application/pdf", 1, "staff", :max ],
    [ 6, 1, "notes.txt", nil, nil, 2, nil, 512 ]
  ].freeze

  def documents
    DOCUMENTS.map do |id, return_id, filename, type, content_type, uploader, source, size|
      bytes = { large: LARGE_DOCUMENT_BYTES, max: MAX_DOCUMENT_BYTES }.fetch(size, size)
      { "id" => id, "tax_return_id" => return_id, "filename" => filename, "document_type" => type,
        "content_type" => content_type, "file_size" => bytes, "s3_key" => document_key(id, filename),
        "uploaded_by_id" => uploader, "upload_source" => source, **stamps(-40 + id) }
    end
  end

  def document_key(id, filename)
    "uploads/fixture/#{id}/#{filename}"
  end

  def objects(large_documents)
    DOCUMENTS.to_h do |id, _return_id, filename, *, size|
      bytes = { large: LARGE_DOCUMENT_BYTES, max: MAX_DOCUMENT_BYTES }.fetch(size, size)
      bytes = 8_192 + id unless large_documents || size.is_a?(Integer)
      [ document_key(id, filename), GeneratedObject.new(seed: 1_000 + id, byte_size: bytes) ]
    end
  end

  def intake_submissions
    payload = { "first_name" => "Taxpayer", "last_name" => "One", "email" => "taxpayer.one@example.test", "tax_year" => 2025,
                "filing_status" => "married_filing_jointly", "wants_direct_deposit" => true, "bank_account_type" => "checking",
                "dependents" => [ { "name" => "Child One" } ], "income_sources" => [ { "source_type" => "w2" } ] }
    [
      # An older payload that carried plaintext bank numbers: scrubbed on import.
      { "id" => 1, "client_id" => 6, "tax_return_id" => 4, "matched_client_id" => 1, "status" => "needs_review",
        "source" => "public_intake", "payload" => payload.merge("bank_routing_number" => PLAINTEXT_ROUTING,
          "bank_account_number" => PLAINTEXT_ACCOUNT),
        "submitted_at" => at(-45), "reviewed_at" => nil, "reviewed_by_id" => nil, **stamps(-45) },
      { "id" => 2, "client_id" => 7, "tax_return_id" => 5, "matched_client_id" => nil, "status" => "received",
        "source" => "public_intake", "payload" => payload.merge("first_name" => "Intake", "last_name" => "Filer"),
        "submitted_at" => at(-44), "reviewed_at" => nil, "reviewed_by_id" => nil, **stamps(-44) },
      { "id" => 3, "client_id" => 1, "tax_return_id" => 1, "matched_client_id" => 1, "status" => "linked",
        "source" => "admin_entry", "payload" => payload, "submitted_at" => at(-70), "reviewed_at" => at(-69),
        "reviewed_by_id" => 1, **stamps(-70) }
    ]
  end

  def operation_templates
    [
      { "id" => 1, "name" => "Monthly bookkeeping", "category" => "general", "description" => nil, "is_active" => true,
        "auto_generate" => true, "recurrence_type" => "monthly", "recurrence_interval" => 1,
        "recurrence_anchor" => Date.new(2026, 1, 1), "created_by_id" => 1, **stamps(-180) },
      { "id" => 2, "name" => "Payroll processing", "category" => "payroll", "description" => nil, "is_active" => true,
        "auto_generate" => true, "recurrence_type" => "biweekly", "recurrence_interval" => 1,
        "recurrence_anchor" => Date.new(2026, 1, 2), "created_by_id" => 1, **stamps(-180) }
    ]
  end

  # Task 1 depends on task 2, which comes after it (a forward reference).
  def operation_template_tasks
    [
      [ 1, 1, "Close books", [ 2 ], 2 ], [ 2, 1, "Reconcile bank", [], 4 ], [ 3, 2, "Run payroll", [], 2 ],
      [ 4, 2, "File returns", [ 3 ], 1 ], [ 5, 1, "Send statements", [ 1, 2 ], nil ]
    ].map do |id, template_id, title, dependencies, assignee|
      { "id" => id, "operation_template_id" => template_id, "title" => title, "description" => nil, "position" => id,
        "is_active" => true, "evidence_required" => id == 4, "default_assignee_id" => assignee,
        "dependency_template_task_ids" => dependencies, "due_offset_from" => id == 2 ? "cycle_start" : "cycle_end",
        "due_offset_unit" => id == 2 ? "hours" : "days", "due_offset_value" => { 2 => 60, 5 => nil }.fetch(id, id), **stamps(-179) }
    end
  end

  def client_operation_assignments
    [
      { "id" => 1, "client_id" => 3, "operation_template_id" => 1, "assignment_status" => "active", "auto_generate" => true,
        "cadence_type" => "monthly", "cadence_interval" => 1, "cadence_anchor" => Date.new(2026, 1, 1), "starts_on" => Date.new(2026, 1, 1),
        "ends_on" => nil, "excluded_template_task_ids" => [ 5, 1 ], "created_by_id" => 1, **stamps(-170) },
      { "id" => 2, "client_id" => 3, "operation_template_id" => 2, "assignment_status" => "active", "auto_generate" => true,
        "cadence_type" => "biweekly", "cadence_interval" => 1, "cadence_anchor" => Date.new(2026, 1, 2),
        "starts_on" => Date.new(2026, 1, 2), "ends_on" => nil, "excluded_template_task_ids" => [], "created_by_id" => 1,
        **stamps(-170) }
    ]
  end

  def operation_cycles
    [ [ 1, 1, 1, "January 2026" ], [ 2, 2, 2, "Payroll Jan 2-15" ] ].map do |id, assignment_id, template_id, label|
      { "id" => id, "client_id" => 3, "client_operation_assignment_id" => assignment_id, "operation_template_id" => template_id,
        "cycle_label" => label, "period_start" => Date.new(2026, 1, 1), "period_end" => Date.new(2026, 1, 31),
        "pay_date" => nil, "status" => "active", "generation_mode" => "auto", "generated_at" => at(-20),
        "generated_by_id" => nil, **stamps(-20) }
    end
  end

  def operation_tasks
    [
      { "id" => 1, "operation_cycle_id" => 1, "operation_template_task_id" => 2, "client_id" => 3, "title" => "Reconcile bank",
        "status" => "done", "position" => 1, "assigned_to_id" => 2, "completed_by_id" => 2, "completed_at" => at(-15),
        "started_at" => at(-16), "due_at" => at(-14), "evidence_required" => false, "evidence_note" => nil, "proof_url" => nil,
        "linked_time_entry_id" => 1, "description" => nil, "notes" => nil, **stamps(-20) },
      { "id" => 2, "operation_cycle_id" => 2, "operation_template_task_id" => 3, "client_id" => 3, "title" => "Run payroll",
        "status" => "not_started", "position" => 1, "assigned_to_id" => 4, "completed_by_id" => nil, "completed_at" => nil,
        "started_at" => nil, "due_at" => at(-1), "evidence_required" => false, "evidence_note" => nil, "proof_url" => nil,
        "linked_time_entry_id" => nil, "description" => nil, "notes" => nil, **stamps(-20) },
      # Done before completion was stamped, with a plain-http proof link.
      { "id" => 3, "operation_cycle_id" => 1, "operation_template_task_id" => 1, "client_id" => 3, "title" => "Close books",
        "status" => "done", "position" => 2, "assigned_to_id" => 1, "completed_by_id" => 1, "completed_at" => nil,
        "started_at" => nil, "due_at" => at(-13), "evidence_required" => true, "evidence_note" => nil,
        "proof_url" => "http://files.example.test/close", "linked_time_entry_id" => nil, "description" => nil,
        "notes" => "Closed", **stamps(-19) }
    ]
  end

  def daily_tasks
    [
      { "id" => 1, "task_date" => Date.new(2026, 1, 10), "title" => "Call about W-2", "client_id" => 1, "tax_return_id" => 1,
        "service_type_id" => 1, "form_service" => "1040", "status" => "in_progress", "priority" => "high", "position" => 1,
        "assigned_to_id" => 2, "created_by_id" => 1, "reviewed_by_id" => nil, "completed_by_id" => nil, "completed_at" => nil,
        "status_changed_at" => at(-5), "status_changed_by_id" => 2, "due_date" => Date.new(2026, 1, 12), "comments" => nil,
        **stamps(-6) },
      { "id" => 2, "task_date" => Date.new(2026, 1, 11), "title" => "Office supplies", "client_id" => nil, "tax_return_id" => nil,
        "service_type_id" => 3, "form_service" => nil, "status" => "done", "priority" => "normal", "position" => 2,
        "assigned_to_id" => 4, "created_by_id" => 1, "reviewed_by_id" => 1, "completed_by_id" => 4, "completed_at" => at(-4),
        "status_changed_at" => at(-4), "status_changed_by_id" => 4, "due_date" => nil, "comments" => nil, **stamps(-6) },
      { "id" => 3, "task_date" => Date.new(2026, 1, 12), "title" => "Review  extension", "client_id" => nil, "tax_return_id" => 3,
        "service_type_id" => nil, "form_service" => "7004", "status" => "partner_reviewing", "priority" => "urgent",
        "position" => 3, "assigned_to_id" => 3, "created_by_id" => 2, "reviewed_by_id" => nil, "completed_by_id" => nil,
        "completed_at" => nil, "status_changed_at" => nil, "status_changed_by_id" => nil, "due_date" => nil,
        "comments" => "Waiting on books", **stamps(-5) }
    ]
  end

  def transmittals
    [
      { "id" => 1, "client_id" => 1, "tax_return_id" => 1, "transmittal_number" => "TR-2026-0001", "date" => Date.new(2026, 1, 20),
        "status" => "sent", "items" => [ { "description" => "Signed 1040", "quantity" => 1 } ], "notes" => nil,
        "created_by_id" => 1, **stamps(-8) },
      { "id" => 2, "client_id" => 3, "tax_return_id" => nil, "transmittal_number" => "TR-2026-0002", "date" => Date.new(2026, 1, 21),
        "status" => "draft", "items" => [], "notes" => "Draft", "created_by_id" => 4, **stamps(-7) }
    ]
  end

  def notifications
    [
      { "id" => 1, "client_id" => 1, "tax_return_id" => 1, "notification_type" => "email", "template" => "documents_needed",
        "recipient" => "taxpayer.one@example.test", "content" => "Documents needed", "status" => "sent", "sent_at" => at(-3),
        "error_message" => nil, **stamps(-3) },
      { "id" => 2, "client_id" => 2, "tax_return_id" => 2, "notification_type" => "email", "template" => "ready_for_pickup",
        "recipient" => "taxpayer.two@example.test", "content" => "Ready", "status" => "failed", "sent_at" => nil,
        "error_message" => "Fixture bounce", **stamps(-2) }
    ]
  end

  def settings
    [
      { "id" => 1, "key" => "firm_name", "value" => "Fixture Tax Practice", "description" => "Firm name", **stamps(-300) },
      { "id" => 2, "key" => "firm_phone", "value" => "671-555-0100", "description" => "Firm phone", **stamps(-300) },
      { "id" => 3, "key" => "time_rounding_minutes", "value" => "15", "description" => "Timekeeping rounding", **stamps(-300) },
      { "id" => 4, "key" => "report_email", "value" => " Office@Fixture-Practice.example.test ", "description" => nil,
        **stamps(-300) },
      { "id" => 5, "key" => "notification_email", "value" => "alerts@fixture-practice.example.test", "description" => nil,
        **stamps(-300) }
    ]
  end

  # Tax events mixed with timekeeping-only ones p4.03 must filter out
  # (3, 4, 5, 7 and 8), and one carrying bank numbers (10).
  def audit_logs
    rows = [
      [ 1, "Client", 1, "updated", 1 ], [ 2, "TaxReturn", 1, "created", 1 ], [ 3, "TimeEntry", 1, "created", 2 ],
      [ 4, "TimePeriodLock", 1, "locked", 1 ], [ 5, "User", 2, "schedule_updated", 1 ], [ 6, "Document", 2, "created", 2 ],
      [ 7, "TimeEntry", 2, "approved", 4 ], [ 8, "User", 2, "updated", 1 ], [ 9, "User", 4, "updated", 1 ],
      [ 10, "Client", 2, "updated", 5 ]
    ].map do |id, type, auditable_id, action, user_id|
      { "id" => id, "auditable_type" => type, "auditable_id" => auditable_id, "action" => action, "user_id" => user_id,
        "changes_made" => { "status" => [ "a", "b" ] }, "metadata" => "Fixture #{action}", **stamps(-10 + id) }
    end
    rows[7]["changes_made"] = { "flexible_hours" => { "from" => false, "to" => true } }
    rows[8]["changes_made"] = { "employment_status" => { "from" => "active", "to" => "terminated" } }
    rows[9]["changes_made"] = { "bank_account_number_encrypted" => [ nil, "ciphertext" ],
      "notes" => [ nil, "Refund to #{PLAINTEXT_ROUTING.scan(/.{3}/).join('-')} / #{PLAINTEXT_ACCOUNT}" ],
      "due_on" => [ "2026-04-15", "2026-10-15" ] }
    rows[9]["metadata"] = "Bank details updated: #{ENCRYPTED_ACCOUNT}"
    rows
  end

  def time_categories
    [ { "id" => 1, "name" => "Admin", "description" => nil, "is_active" => true, **stamps(-300) } ]
  end

  def time_entries
    [ [ 1, 2, 3, 1.5 ], [ 2, 4, 3, 2.25 ] ].map do |id, user_id, client_id, hours|
      { "id" => id, "user_id" => user_id, "client_id" => client_id, "work_date" => Date.new(2026, 1, 9 + id), "hours" => hours,
        "service_type_id" => 2, "service_task_id" => 3, "time_category_id" => 1, "tax_return_id" => nil,
        "status" => "completed", "entry_method" => "manual", "approval_status" => "approved", **stamps(-15) }
    end
  end

  def time_period_locks
    [ { "id" => 1, "start_date" => Date.new(2026, 1, 1), "end_date" => Date.new(2026, 1, 15), "locked_at" => at(-1),
        "locked_by_id" => 1, "reason" => "Period closed", **stamps(-1) } ]
  end

  # Payroll work_hour_* rows that already hold legacy cornerstone-tax client,
  # user, category and task IDs (as the legacy work-hour import writes them).
  # p4.04 remaps them; p4.02 must leave them exactly as they are.
  def seed_overlapping_work_hours!(organization)
    import = WorkHourImport.create!(organization: organization, status: "succeeded", trigger: "manual",
      range_start: Date.new(2026, 1, 1), range_end: Date.new(2026, 1, 31))
    links = [ 1, 3, 5 ].map do |legacy_client_id|
      WorkHourClientLink.create!(organization: organization, tax_client_id: legacy_client_id, disposition: "internal",
        tax_client_name: "Legacy client #{legacy_client_id}")
    end
    staff = [ 2, 4 ].map do |legacy_user_id|
      WorkHourStaffLink.create!(organization: organization, tax_user_id: legacy_user_id, disposition: "no_payroll",
        email: "legacy#{legacy_user_id}@example.test")
    end
    rows = [ [ 2, 3, 1 ], [ 4, 3, 2 ] ].map do |legacy_user_id, legacy_client_id, entry_id|
      WorkHourRow.create!(organization: organization, work_hour_import: import, tax_user_id: legacy_user_id,
        tax_client_id: legacy_client_id, category_id: 2, task_id: 3, client_name: "Legacy client #{legacy_client_id}",
        approval_state: "approved", hours: 1.5, work_date: Date.new(2026, 1, 10), entry_ids: [ entry_id ])
    end
    { links: links, staff: staff, rows: rows }
  end
end
