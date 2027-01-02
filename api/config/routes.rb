Rails.application.routes.draw do
  role = ProcessRole.current
  payroll_routes = role != ProcessRole::EMPLOYEE_WEB
  employee_routes = role != ProcessRole::PAYROLL_WEB

  mount ActionCable.server => "/cable" if payroll_routes

  # Define your application routes per the DSL in https://guides.rubyonrails.org/routing.html

  # Reveal health status on /up that returns 200 if the app boots with no exceptions, otherwise 500.
  # Can be used by load balancers and uptime monitors to verify that the app is live.
  get "up" => "rails/health#show", as: :rails_health_check
  get "health/dependencies" => "health/dependencies#show", as: :dependency_health_check

  # API v1 routes
  namespace :api do
    namespace :v1 do
      namespace :public do
        get :employee_terms, to: "employee_terms#show", format: false if employee_routes
        get "employee_terms/:kind/:version_number", to: "employee_terms#document", format: false,
            constraints: { kind: /terms|privacy/, version_number: /[1-9]\d{0,5}/ } if employee_routes
        # An emailed pay stub link's page (#880): the token is in the body.
        post "statement_links/lookup", to: "statement_links#lookup", format: false if employee_routes
        post "statement_links/download", to: "statement_links#download", format: false if employee_routes
        get :tenant_branding, to: "tenant_branding#show", format: false
        get "tenant_branding/logo/:slug/:file", to: "tenant_branding#logo", format: false,
            constraints: { slug: /[a-z0-9-]+/, file: /[0-9a-f]{16}\.(?:png|webp)/ }
        get "tenant_branding/icons/:slug/:file", to: "tenant_branding#icon", format: false,
            constraints: {
              slug: /[a-z0-9-]+/,
              file: /v\d+-[0-9a-f]{16}(?:-[0-9a-f]{6})?-(?:apple-touch-180|icon-192|icon-512|maskable-512|favicon-32|favicon-48)\.png/
            }
        get "tenant_branding/manifest", to: "tenant_branding#manifest", format: false
        # Staged Public Personal Tax Intake (#987): anonymous, host-resolved,
        # non-credentialed CORS, never Clerk.
        if payroll_routes
          post "tax_intake/submissions", to: "tax_intake#create", format: false
          post "tax_intake/submissions/:submission_id/documents", to: "tax_intake#upload", format: false,
              constraints: { submission_id: /\h{8}-\h{4}-\h{4}-\h{4}-\h{12}/ }
        end
        get "tenant_branding/manifest/:file", to: "tenant_branding#manifest", format: false,
            constraints: { file: /[a-z0-9-]+\.webmanifest/ }
        post :website_forms, to: "website_forms#create", format: false if payroll_routes
        # Firm name for a branded Tax Client Portal host, before sign-in (#990).
        get :tax_portal_branding, to: "tax_portal_branding#show", format: false if payroll_routes
        # Legacy cornerstone-tax URLs from a migrated firm's static site (p4.06).
        get :legacy_tax_redirect, to: "legacy_tax_redirects#show", format: false if payroll_routes
        scope "w9_invites", controller: :w9_invites, format: false do
          post :exchange
          post :send_otp
          post :verify_otp
          post :not_meant_for_me
          post :step, action: :record_step
          post :preview
          post :sign
        end if payroll_routes
        # A W-2 employee's emailed W-4 link (docs/design/LOGIN_FREE_W4_LINK_2026-12-22.md).
        scope "w4_invites", controller: :w4_invites, format: false do
          post :exchange
          post :send_otp
          post :verify_otp
          post :not_meant_for_me
          post :draft
          post :save_step
          post :confirm
          post :sign
        end if payroll_routes
      end

      namespace :assisted_w4, format: false do
        post "sessions/redeem", to: "sessions#redeem"
        post "sessions/ack", to: "sessions#ack"
        post "sessions/abort", to: "sessions#abort"
        patch "sessions/step", to: "sessions#step"
        post "sessions/sign", to: "sessions#sign"
        post "sessions/cancel", to: "sessions#cancel"
      end if payroll_routes

      namespace :finance do
        get :context, to: "access#context"
        get :overview, to: "access#overview"
        get :invoices, to: "access#invoices"
        post :invoices, to: "access#create_invoice"
        get "invoices/:id", to: "access#invoice"
        patch "invoices/:id", to: "access#update_invoice"
        get :recipients, to: "access#recipients"
        get :billing_profiles, to: "access#billing_profiles"
        get :expenses, to: "access#expenses"
        get "expenses/:id", to: "access#expense"
      end if payroll_routes

      namespace :integrations do
        post "time_payroll/events", to: "aire/events#create"
        post "time_payroll/calendar_periods/:external_pay_period_id/cutoff_change",
             to: "aire/cutoff_changes#create", format: false
        scope "time_payroll/workers/:source_user_uuid", controller: "aire/worker_statements", format: false do
          get "statements", action: :index
          get "statements/:id", action: :show, constraints: { id: /\d+/ }
          get "statements/:id/pdf", action: :pdf, constraints: { id: /\d+/ }
        end
        namespace :aire do
          post :events, to: "events#create"
        end
        # Resend delivery and bounce events for employee document notices (M4-5).
        post :email_events, to: "email_events#create", format: false
      end if payroll_routes

      namespace :internal, format: false do
        post "tax_staff_access/verify", to: "tax_staff_access#verify"
      end if payroll_routes

      # Auth - current user info (Clerk JWT verified in ApplicationController)
      get "auth/me", to: "auth#me"
      get "auth/view_as", to: "view_as_grants#show", format: false
      delete "auth/view_as", to: "view_as_grants#destroy", format: false
      post "auth/view_as", to: "view_as_grants#create", format: false if payroll_routes
      get "auth/view_as/targets", to: "view_as_grants#targets", format: false if payroll_routes
      get "auth/practice_session", to: "practice_sessions#show", format: false
      delete "auth/practice_session", to: "practice_sessions#destroy", format: false
      post "auth/practice_session", to: "practice_sessions#create", format: false if payroll_routes
      get "auth/practice_session/targets", to: "practice_sessions#targets", format: false if payroll_routes
      post "cable_ticket", to: "cable_tickets#create" if payroll_routes
      post "activity/heartbeat", to: "activity_heartbeats#create" if payroll_routes
      resource :notification_settings, only: [ :show, :update ] if payroll_routes
      resources :release_notes, only: [ :index ], format: false do
        collection do
          get :unread_count
          post :mark_read
        end
        member do
          get "screenshots/:screenshot_id", action: :screenshot
        end
      end if payroll_routes
      get "companies", to: "companies#index" if payroll_routes
      # Tax Practice staff APIs (#970): isolated, grant-gated, never a Payroll company scope.
      namespace :tax_practice, format: false do
        get :context, to: "context#show"
        get :admin_context, to: "context#admin"
        # Tax Home: counts, the person's next return and their tasks (p2.85).
        get :home, to: "home#show"
        # Active Tax staff directory for preparer and reviewer pickers, every Tax staff role.
        resources :staff_members, only: :index
        # Tax Client Master and service catalog (#971).
        resources :clients, only: %i[index show create update] do
          collection { post :ensure_internal }
          member do
            post :archive
            post :unarchive
            post :reveal_sensitive
          end
          resources :contacts, controller: "client_contacts", only: %i[index create update destroy]
          resources :dependents, controller: "client_dependents", only: %i[index create update destroy]
          resources :service_types, controller: "client_service_types", only: %i[index create destroy]
          # IRS §7216 consents and the consented Payroll company link (#974).
          resources :consents, controller: "tax_return_consents", only: %i[index show create] do
            member { post :revoke }
          end
          resource :payroll_link, only: %i[show update destroy]
          # Staff Portal Access: Tax admins invite and revoke Tax Client Portal links (#985).
          get :portal_access, to: "portal_access#index"
          post "portal_access/invitations", to: "portal_access#invitations"
          post "portal_access/:id/revoke", to: "portal_access#revoke", as: :revoke_portal_access
        end
        # People clients asked to share their portal with, waiting for an invitation (p2.57).
        resources :portal_share_requests, only: :index do
          member { post :dismiss }
        end
        # Bills made from Tax returns, for the person who can bill (p2.57).
        resources :bills, only: :index
        # Portal invites at scale: bulk invites, their progress and results.
        resources :portal_invite_batches, only: %i[create show] do
          collection do
            post :preview
            get :latest
          end
        end
        resources :service_types, only: %i[index create update] do
          resources :tasks, controller: "service_tasks", only: %i[index create update destroy]
        end
        resources :client_imports, only: :create do
          collection { post :preview }
        end
        resources :letters, only: :index
        # Workflow stages, returns, Notice Responses and income sources (#972).
        resources :workflow_stages, only: %i[index create update] do
          collection do
            post :seed_defaults
            post :reorder
          end
          member do
            post :activate
            post :deactivate
          end
        end
        resources :returns, controller: "tax_returns", only: %i[index show create update] do
          collection do
            get :options
            get :summary
            get :board
            post :bulk
            # A client, their return, its fee and the papers to ask for, in one save.
            post :start, to: "tax_return_starts#create"
            get "bulk/:token", action: :bulk_status, as: :bulk_status
          end
          member do
            post :transition
            post :approve
            post :send_back
            get :events
          end
          # Payments on the return, and what was paid before they were listed (p2.57).
          resources :payments, controller: "tax_return_payments", only: %i[index create] do
            collection { patch :paid_before }
            member { post :remove }
          end
          resources :income_sources, controller: "tax_return_income_sources", only: %i[index create update destroy]
          # Private Tax Documents Vault (#973).
          resources :documents, controller: "tax_return_documents", only: %i[index show create update destroy] do
            # One PDF of the return's documents for the preparer's tax software.
            get :preparer_packet, on: :collection
            member do
              post :download_url
              post :rescan
            end
          end
          # Documents staff ask the client for (p2.56).
          resources :document_requests, controller: "tax_document_requests", only: %i[index create] do
            member do
              post :receive
              post :cancel
              post :ask_again
            end
          end
          resource :bill, controller: "tax_return_bills", only: %i[show create] do
            get :pdf
          end
          # §7216-safe Invoice Center link and one-click payment sync (#976).
          resource :invoice_link, controller: "tax_return_invoice_links", only: %i[show create destroy] do
            post :sync_payment
          end
          # Automatic client status emails (TaxReturns::StageNotice).
          resources :client_emails, controller: "tax_return_client_emails", only: :index do
            collection do
              get :preview
              patch :settings
            end
            member { post :skip }
          end
        end
        # The Tax audit log viewer and export, Tax admins only (#981).
        resources :audit_logs, only: :index do
          collection { get :export }
        end
        # Non-payroll Operations Boards and the Daily Task Board (#977).
        resources :operation_templates, only: %i[index show create update] do
          resources :tasks, controller: "operation_template_tasks", only: %i[create update destroy] do
            collection { post :reorder }
          end
        end
        resources :operation_assignments, only: %i[index create update destroy]
        resources :operation_cycles, only: %i[index show create]
        resources :operation_tasks, only: %i[index update] do
          member do
            post :complete
            post :reopen
          end
        end
        resources :daily_tasks, only: %i[index show create update destroy] do
          collection do
            post :reorder
            post :bulk_create
            post :copy_to_date
          end
        end
        resources :daily_task_imports, only: :create do
          collection { post :preview }
        end
        # Transmittals, Tax Practice settings and notifications (#978).
        resources :transmittals, controller: "tax_transmittals", only: %i[index show create update destroy] do
          member do
            post :transition
            get :pdf
          end
        end
        resource :settings, controller: "practice_settings", only: %i[show update]
        # A front-desk tablet code for the public intake page (#1531).
        post "settings/front_desk_code", to: "practice_settings#front_desk_code"
        # The Intake Match Review queue for staged public intake (#987).
        resources :intake_submissions, only: %i[index show] do
          member do
            post :approve_new
            post :merge
            post :keep_separate
            post :reject
          end
        end
        resources :compliance_templates, only: %i[index show create update destroy] do
          member { post :publish }
        end
        resources :notifications, controller: "practice_notifications", only: %i[index show create update] do
          member do
            post :mark_read
            post :dismiss
          end
        end
      end if payroll_routes

      # Tax Client Portal APIs (#983): independent of CompanyRlsScoped and Payroll
      # home-org access, with fail-closed Tax isolation, mandatory MFA, and
      # cross-org multi-account links.
      namespace :tax_portal, format: false do
        get :context, to: "context#show"
        get :profiles, to: "profiles#index"
        post "invitations/redeem", to: "invitations#redeem"
        # Published returns, stage progress, documents and preferences (#984).
        resources :returns, only: %i[index show] do
          resources :documents, only: %i[index create] do
            get :download, on: :member
          end
        end
        resource :preferences, only: %i[show update]
        # §7216 consents and account links under acting-link authority (#985).
        resources :consents, only: %i[index show] do
          member do
            get :download
            post :sign
            post :revoke
          end
        end
        resources :account_links, only: :index do
          member { post :revoke }
        end
      end if payroll_routes

      resources :form_500s, only: [] do
        collection do
          get :defaults
          post :save
          post :preview
          post :download
        end
      end if payroll_routes

      namespace :employee, module: :employee_portal do
        get :context, to: "context#show"
        get :profile, to: "profile#show", format: false
        patch "profile/phone", to: "profile#update_phone", format: false
        post "profile/email", to: "profile#start_email", format: false
        post "profile/email/confirm", to: "profile#confirm_email", format: false
        resources :emergency_contacts, only: %i[create update destroy], format: false
        resources :address_requests, only: %i[create update destroy], format: false
        post :terms_acceptance, to: "terms_acceptances#create", format: false
        get :delivery_consents, to: "delivery_consents#show", format: false
        post :delivery_consents, to: "delivery_consents#create", format: false
        post "delivery_consents/withdraw", to: "delivery_consents#withdraw", format: false
        post "delivery_consents/keep_paper", to: "delivery_consents#keep_paper", format: false
        post "delivery_consents/w2gu_access_proof/pdf", to: "delivery_consents#w2gu_access_proof", format: false
        get :help, to: "help#show", format: false
        get :job, to: "job#show", format: false
        get :clock, to: "clock#show", format: false
        get "clock/cutoff_notice", to: "cutoff_notices#show", format: false
        post "clock/cutoff_notice/acknowledge", to: "cutoff_notices#acknowledge", format: false
        post "clock/in", to: "clock#clock_in", format: false
        post "clock/out", to: "clock#clock_out", format: false
        post "clock/category_switches", to: "clock#switch_category", format: false
        post "clock/breaks/start", to: "clock#start_break", format: false
        post "clock/breaks/end", to: "clock#end_break", format: false
        post "clock/breaks/worked_lunch_reports", to: "clock#report_worked_lunch", format: false
        post "clock/exceptions", to: "clock#record_exception", format: false
        post "clock/recoveries", to: "clock#recover", format: false
        get "clock/entry_changes", to: "entry_changes#show", format: false
        post "clock/entry_changes/withdrawals", to: "entry_changes#withdraw", format: false
        post "clock/entry_changes/change_requests", to: "entry_changes#request_change", format: false
        get :workspaces, to: "workspaces#show", format: false
        get :time_only, to: "time_only#show", format: false
        post "time_only/entries", to: "time_only#create_entry", format: false
        get "time_only/summary", to: "time_only#summary", format: false
        get "time_only/summary/csv", to: "time_only#summary_csv", format: false
        get "time_only/summary/pdf", to: "time_only#summary_pdf", format: false
        get :work_lines, to: "work_lines#show", format: false
        post "work_lines/day_logs", to: "work_lines#create_day_log", format: false
        post "work_lines/splits", to: "work_lines#split_shift", format: false
        get :work_summary, to: "work_summary#show", format: false
        get "work_summary/csv", to: "work_summary#csv", format: false
        get "work_summary/pdf", to: "work_summary#pdf", format: false
        get :schedule, to: "schedule#show", format: false
        get :leave_requests, to: "leave_requests#index", format: false
        post :leave_requests, to: "leave_requests#create", format: false
        post "leave_requests/cancel", to: "leave_requests#cancel", format: false
        post "leave_requests/undo_cancel", to: "leave_requests#undo_cancel", format: false
        get :kiosk_pin, to: "kiosk_pin#show", format: false
        patch :kiosk_pin, to: "kiosk_pin#update", format: false
        post "kiosk_pin/generate", to: "kiosk_pin#generate", format: false
        post :statement_email, to: "statement_emails#create", format: false
        resources :statements, only: [ :index, :show ], format: false do
          get :pdf, on: :member
        end
        resources :tax_forms, only: [ :index, :show ], format: false do
          get :pdf, on: :member
        end
        get :w4, to: "w4#show", format: false
        get "w4/draft", to: "w4#draft", format: false
        patch "w4/draft", to: "w4#save_step", format: false
        delete "w4/draft", to: "w4#discard", format: false
        post "w4/confirm", to: "w4#confirm", format: false
        post "w4/sign", to: "w4#sign", format: false
        get "w4/:id/pdf", to: "w4#pdf", format: false
        resources :w4_uploads, only: [ :index ], format: false do
          get :download, on: :member
        end
        resource :w9, only: [ :show ], controller: :w9, format: false do
          post :check_tin
          post :preview
          post :sign
        end
        post :activation, to: "activations#create", format: false
        get :phone_sign_in, to: "phone_sign_ins#show", format: false
        post :phone_sign_in, to: "phone_sign_ins#create", format: false
        get :links, to: "account#links", format: false
        post "links/claim", to: "account#claim", format: false
        post "links/reactivate", to: "reactivations#create", format: false
      end if employee_routes

      # Mount kiosk routes under this same employee_routes guard (employee_web / all; refused in payroll_web).
      namespace :kiosk, format: false do
        post :pair, to: "kiosks#pair"
        get :status, to: "kiosks#status"
        post :sessions, to: "kiosks#create_session"
        post "sessions/end", to: "kiosks#end_session"
        post "sessions/extend", to: "kiosks#extend_session"
        post "clock/in", to: "kiosks#clock_in"
        post "clock/out", to: "kiosks#clock_out"
        post "breaks/start", to: "kiosks#start_break"
        post "breaks/end", to: "kiosks#end_break"
        post "breaks/worked_lunch_reports", to: "kiosks#report_worked_lunch"
        post "shifts/:shift_id/category_switches", to: "kiosks#switch_work_category", constraints: { shift_id: /\d+/ }
        post "shifts/:shift_id/stopped_earlier", to: "kiosks#stopped_earlier", constraints: { shift_id: /\d+/ }
        post "sessions/leaving_report", to: "kiosks#report_leaving"
        post "actions/intent", to: "kiosks#record_intent"
        post "actions/:action_key/cancel", to: "kiosks#cancel_intent", constraints: { action_key: /[A-Za-z0-9._:-]+/ }
        post "actions/:action_key/failed", to: "kiosks#report_failed", constraints: { action_key: /[A-Za-z0-9._:-]+/ }
        post "actions/:action_key/undo", to: "kiosks#undo_action", constraints: { action_key: /[A-Za-z0-9._:-]+/ }
        post "cutoff_notice/acknowledge", to: "cutoff_notices#acknowledge"
        post :statement_requests, to: "kiosks#request_statement"
      end if employee_routes

      # Company-scoped time supervisor workspace (#874): team review, the
      # Roles & access guide, team hours exports and activity (#883), kiosk
      # PIN help for their review groups (#877), and team leave requests (#878).
      namespace :supervisor, format: false do
        get :context, to: "context#show"
        get :today, to: "timekeeping_today#show"
        get :whos_working, to: "timekeeping_today#whos_working"
        get :roles_access, to: "roles_access#show"
        get :location_rules, to: "location_rules#show"
        get "timekeeping_reviews", to: "timekeeping_reviews#index"
        get "timekeeping_reviews/shifts/:shift_id", to: "timekeeping_reviews#show_shift"
        get "timekeeping_reviews/batches", to: "timekeeping_reviews#batches"
        post "timekeeping_reviews/bulk_decisions", to: "timekeeping_reviews#bulk_decisions"
        post "timekeeping_reviews/batches/:batch_id/undo", to: "timekeeping_reviews#undo_batch"
        post "timekeeping_reviews/shifts/:shift_id/decisions", to: "timekeeping_reviews#create_decision"
        post "timekeeping_reviews/shifts/:shift_id/corrections", to: "timekeeping_reviews#create_correction"
        post "timekeeping_reviews/shifts/:shift_id/lunch_paid", to: "timekeeping_reviews#mark_lunch_paid"
        post "timekeeping_reviews/shifts/:shift_id/clock_out", to: "clock_outs#create", constraints: { shift_id: /\d+/ }
        get "timekeeping_shift_change_requests", to: "timekeeping_shift_change_requests#index"
        post "timekeeping_shift_change_requests/:id/approve", to: "timekeeping_shift_change_requests#approve"
        post "timekeeping_shift_change_requests/:id/reject", to: "timekeeping_shift_change_requests#reject"
        get "timekeeping_leave_requests", to: "timekeeping_leave_requests#index"
        post "timekeeping_leave_requests/:id/approve", to: "timekeeping_leave_requests#approve"
        post "timekeeping_leave_requests/:id/decline", to: "timekeeping_leave_requests#decline"
        post "timekeeping_leave_requests/:id/undo_decision", to: "timekeeping_leave_requests#undo_decision"
        post "timekeeping_leave_requests/:id/change_decision", to: "timekeeping_leave_requests#change_decision"
        get "timekeeping_activity_history", to: "timekeeping_activity_history#index"
        get "timekeeping_activity_history/export", to: "timekeeping_activity_history#export"
        get "timekeeping_workforce_exports", to: "timekeeping_workforce_exports#show"
        get "timekeeping_workforce_exports/download", to: "timekeeping_workforce_exports#download"
        get :kiosk_pins, to: "kiosk_pins#index"
        post "kiosk_pins/workers/:employee_id/unlock", to: "kiosk_pins#unlock"
        post "kiosk_pins/workers/:employee_id/reset", to: "kiosk_pins#reset"
        get :statements, to: "statements#index"
        get "statements/workers/:employee_id", to: "statements#worker"
        post "statements/workers/:employee_id/deliver", to: "statements#deliver"
        post "statements/requests/:request_id/dismiss", to: "statements#dismiss"
        post "statements/links/:link_id/revoke", to: "statements#revoke_link"
        get "timekeeping_cutoff", to: "timekeeping_cutoffs#show"
        post "timekeeping_cutoff/acknowledge", to: "timekeeping_cutoffs#acknowledge"
      end if payroll_routes

      # Company operations only. Reviewer grants and practice tools stay in admin.
      concern :company_timekeeping do
        get "timekeeping_assignments", to: "timekeeping_assignments#index"
        get "timekeeping_assignments/workers/:employee_id", to: "timekeeping_assignments#show_worker"
        put "timekeeping_assignments/workers/:employee_id", to: "timekeeping_assignments#assign_worker"
        post "timekeeping_assignments/sites", to: "timekeeping_assignments#create_site"
        patch "timekeeping_assignments/sites/:id", to: "timekeeping_assignments#update_site"
        post "timekeeping_assignments/sites/:id/archive", to: "timekeeping_assignments#archive_site"
        post "timekeeping_assignments/sites/:id/unarchive", to: "timekeeping_assignments#unarchive_site"
        post "timekeeping_assignments/review_groups", to: "timekeeping_assignments#create_review_group"
        post "timekeeping_assignments/review_groups/:id/archive", to: "timekeeping_assignments#archive_review_group"
        post "timekeeping_assignments/work_categories", to: "timekeeping_assignments#create_work_category"
        post "timekeeping_assignments/work_categories/:id/archive", to: "timekeeping_assignments#archive_work_category"
        post "timekeeping_assignments/schedules", to: "timekeeping_assignments#create_schedule"
        post "timekeeping_assignments/schedules/:id/archive", to: "timekeeping_assignments#archive_schedule"
        get  "timekeeping_schedule_board", to: "timekeeping_schedule_boards#show"
        post "timekeeping_schedule_board/presets", to: "timekeeping_schedule_boards#create_preset"
        patch "timekeeping_schedule_board/presets/:id", to: "timekeeping_schedule_boards#update_preset"
        post "timekeeping_schedule_board/presets/:id/archive", to: "timekeeping_schedule_boards#archive_preset"
        post "timekeeping_schedule_board/shifts", to: "timekeeping_schedule_boards#create_shifts"
        post "timekeeping_schedule_board/shifts/:id/clear", to: "timekeeping_schedule_boards#clear_shift"
        post "timekeeping_schedule_board/clear_week", to: "timekeeping_schedule_boards#clear_week"
        post "timekeeping_schedule_board/copy_week", to: "timekeeping_schedule_boards#copy_week"
        post "timekeeping_schedule_board/shifts/:id/replace", to: "timekeeping_schedule_boards#replace_shift"
        post "timekeeping_schedule_board/presets/suggested", to: "timekeeping_schedule_boards#add_suggested_presets"
        get  "timekeeping_team/whos_working", to: "timekeeping_team_views#whos_working"
        get  "timekeeping_team/activity", to: "timekeeping_team_views#activity_summary"
        post "timekeeping_team/staff_assisted_entries", to: "timekeeping_team_views#create_staff_assisted_entry"
        post "timekeeping_team/staff_assisted_clock_ins", to: "timekeeping_team_views#create_staff_assisted_clock_in"
        post "timekeeping_team/staff_assisted_clock_outs", to: "timekeeping_team_views#create_staff_assisted_clock_out"
        post "timekeeping_team/staff_assisted_break_starts", to: "timekeeping_team_views#create_staff_assisted_break_start"
        post "timekeeping_team/staff_assisted_break_ends", to: "timekeeping_team_views#create_staff_assisted_break_end"
        post "timekeeping_team/staff_assisted_category_switches", to: "timekeeping_team_views#create_staff_assisted_category_switch"
        get  "timekeeping_period_locks", to: "timekeeping_period_locks#index"
        post "timekeeping_period_locks", to: "timekeeping_period_locks#create"
        post "timekeeping_period_locks/:id/unlock", to: "timekeeping_period_locks#unlock"
        get "timekeeping_cutoff", to: "timekeeping_cutoffs#show"
        post "timekeeping_cutoff/changes", to: "timekeeping_cutoffs#change"
        post "timekeeping_cutoff/acknowledge", to: "timekeeping_cutoffs#acknowledge"
        get "timekeeping_kiosks", to: "timekeeping_kiosks#index"
        post "timekeeping_kiosks", to: "timekeeping_kiosks#create"
        post "timekeeping_kiosks/:id/revoke", to: "timekeeping_kiosks#revoke"
        post "timekeeping_kiosks/:id/unlock", to: "timekeeping_kiosks#unlock"
        post "timekeeping_kiosks/:id/renew", to: "timekeeping_kiosks#renew"
        patch "timekeeping_kiosks/devices/:id/site", to: "timekeeping_kiosks#change_site"
        post "timekeeping_kiosks/unlock_all", to: "timekeeping_kiosks#unlock_all"
        post "timekeeping_kiosks/lock_all", to: "timekeeping_kiosks#lock_all"
        get "timekeeping_kiosks/unsaved_actions", to: "timekeeping_kiosks#unsaved_actions"
        post "timekeeping_kiosks/unsaved_actions/:id/handle", to: "timekeeping_kiosks#handle_unsaved_action"
        put "timekeeping_kiosks/settings", to: "timekeeping_kiosks#update_settings"
        post "timekeeping_kiosks/workers/pins/assign_all", to: "timekeeping_kiosks#assign_all_worker_pins"
        post "timekeeping_kiosks/workers/:employee_id/pin", to: "timekeeping_kiosks#assign_worker_pin"
        post "timekeeping_kiosks/workers/:employee_id/pin/check", to: "timekeeping_kiosks#check_worker_pin"
        put "timekeeping_kiosks/workers/:employee_id/credential", to: "timekeeping_kiosks#configure_worker_credential"
        post "timekeeping_kiosks/workers/:employee_id/credential/disable", to: "timekeeping_kiosks#disable_worker_credential"
        post "timekeeping_kiosks/workers/:employee_id/credential/unlock", to: "timekeeping_kiosks#unlock_worker_credential"
        get "timekeeping_kiosk_pins", to: "timekeeping_kiosk_pins#index"
        post "timekeeping_kiosk_pins/workers/:employee_id/unlock", to: "timekeeping_kiosk_pins#unlock"
        post "timekeeping_kiosk_pins/workers/:employee_id/reset", to: "timekeeping_kiosk_pins#reset"
        get "timekeeping_location_rules", to: "timekeeping_location_rules#show"
        put "timekeeping_location_rules/policy", to: "timekeeping_location_rules#update_policy"
        get "timekeeping_location_rules/place_search", to: "timekeeping_location_rules#place_search", format: false
        put "timekeeping_location_rules/sites/:id/pin", to: "timekeeping_location_rules#update_site"
        delete "timekeeping_location_rules/sites/:id/pin", to: "timekeeping_location_rules#clear_site"
        get  "timekeeping_reviews", to: "timekeeping_reviews#index"
        get  "timekeeping_reviews/shifts/:shift_id", to: "timekeeping_reviews#show_shift"
        get  "timekeeping_reviews/batches", to: "timekeeping_reviews#batches"
        post "timekeeping_reviews/bulk_decisions", to: "timekeeping_reviews#bulk_decisions"
        post "timekeeping_reviews/batches/:batch_id/undo", to: "timekeeping_reviews#undo_batch"
        post "timekeeping_reviews/shifts/:shift_id/decisions", to: "timekeeping_reviews#create_decision"
        post "timekeeping_reviews/shifts/:shift_id/corrections", to: "timekeeping_reviews#create_correction"
        post "timekeeping_reviews/shifts/:shift_id/lunch_paid", to: "timekeeping_reviews#mark_lunch_paid"
        get "timekeeping_shift_change_requests", to: "timekeeping_shift_change_requests#index"
        post "timekeeping_shift_change_requests/:id/approve", to: "timekeeping_shift_change_requests#approve"
        post "timekeeping_shift_change_requests/:id/reject", to: "timekeeping_shift_change_requests#reject"
        post "timekeeping_reviews/shifts/:shift_id/exceptions/attest", to: "timekeeping_reviews#attest_exception", format: false
        get  "timekeeping_activity_history", to: "timekeeping_activity_history#index", format: false
        get  "timekeeping_activity_history/export", to: "timekeeping_activity_history#export", format: false
        get  "timekeeping_workforce_exports", to: "timekeeping_workforce_exports#show", format: false
        get  "timekeeping_workforce_exports/download", to: "timekeeping_workforce_exports#download", format: false
      end

      namespace :client do
        get "timekeeping_break_settings", to: "timekeeping_break_settings#show"
        patch "timekeeping_break_settings", to: "timekeeping_break_settings#update"
        put "timekeeping_break_settings/break_types", to: "timekeeping_break_settings#break_types"
        concerns :company_timekeeping
        get "dashboard_summary", to: "dashboard_summaries#show"
        resources :support_access_logs, only: :index
        resource :firm_contact, only: :show
        resource :team_access, only: [ :show ], controller: :team_access do
          post :change_requests, action: :create_change_request
        end
        resource :employee_intake_settings, only: :show
        resource :intake_profile, only: :show, controller: :intake_profiles
        # Onboarding slice 2 (spec v5 §3.1, §8.2): pre-engagement contractors
        # and W-9 requests. 404 while the company's hr.form_requests gate is off.
        resources :w9_intake_contractors, only: :create
        get "onboarding_permissions", to: "w9_intake_contractors#permissions"
        get "employees/:employee_id/w9_intake", to: "w9_intake_contractors#show"
        post "employees/:employee_id/w9_intake/engage", to: "w9_intake_contractors#engage"
        post "employees/:employee_id/w9_intake/close", to: "w9_intake_contractors#close"
        post "employees/:employee_id/request_w9_first", to: "w9_intake_contractors#request_w9_first"
        get "employees/:employee_id/onboarding_form_requests", to: "w9_intake_contractors#requests"
        post "onboarding_form_requests/:id/cancel", to: "w9_intake_contractors#cancel_request"
        # Client manager form reviews (onboarding spec v5 §4): 404 while the
        # company's hr.form_requests gate is off.
        resources :w4_reviews, only: %i[index show] do
          member do
            post :apply
            post :invalid
            get :masked_copy
            post :agency_copy
          end
        end
        resources :w9_reviews, only: %i[index show] do
          member do
            post :apply
            post :invalid
            get :masked_copy
            post :agency_copy
            post :quarantine
          end
        end
        get "employee_app_rollout/:company_id", to: "employee_app_rollouts#show"
        get "employee_app_status/:company_id", to: "employee_app_statuses#show"
        get "employee_app_status/:company_id/csv", to: "employee_app_statuses#csv"
        get "employee_app_status/:company_id/xlsx", to: "employee_app_statuses#xlsx"
        post "employee_app_rollout/:company_id/invite", to: "employee_app_rollouts#bulk_invite"
        post "employee_app_rollout/:company_id/resend", to: "employee_app_rollouts#bulk_resend"
        get "employee_app_rollout/:company_id/batches/:batch_id", to: "employee_app_rollouts#invite_batch"
        # No format suffix: "/batches.foo-bar" is not a second path to these
        # actions, so the send throttle (config/initializers/rack_attack.rb) sees one.
        scope format: false do
          get "forms_tracker/:company_id", to: "onboarding_forms#show"
          post "forms_tracker/:company_id/preview", to: "onboarding_forms#preview"
          post "forms_tracker/:company_id/batches", to: "onboarding_forms#start_batch"
          get "forms_tracker/:company_id/batches/:batch_id", to: "onboarding_forms#batch"
          post "forms_tracker/:company_id/batches/:batch_id/cancel", to: "onboarding_forms#cancel_batch"
          post "forms_tracker/:company_id/employees/:employee_id/w4_invite", to: "onboarding_forms#w4_invite"
          post "forms_tracker/:company_id/employees/:employee_id/paper_search", to: "onboarding_forms#paper_search"
          put "forms_tracker/:company_id/settings", to: "onboarding_forms#update_settings"
          get "forms_tracker/:company_id/blank_forms", to: "onboarding_forms#blank_forms"
        end
        get "employees/:employee_id/employee_app", to: "employee_app_rollouts#employee"
        post "employees/:employee_id/employee_app/:operation", to: "employee_app_rollouts#change",
          constraints: { operation: /invite|resend|unlock|revoke|reset_sign_up|replace_phone_login/ }
        resource :employee_app_settings, only: [ :show ] do
          patch :branding, action: :update_branding
          put :help_contacts, action: :update_help_contacts
          get :logo
          post :logo, action: :upload_logo
          delete :logo, action: :remove_logo
        end
        resources :employees, only: [ :index, :show, :create, :update ] do
          member do
            post :terminate
            post :rehire
          end
          resource :withholding_status, only: :show, controller: :employee_withholding_status
          resource :w4_summary, only: :show, controller: :employee_w4_summaries
          resource :w4_paper_entry, only: :create, controller: :employee_w4_paper_entries do
            get :timing
          end
          resources :w4_assisted_sessions, only: :create, controller: :employee_w4_assisted_sessions do
            collection do
              get :eligibility
              get :copies
              post :in_person_copy
            end
          end
          resources :signed_form_uploads, only: %i[index create], controller: :employee_signed_form_uploads do
            get :download, on: :member
            # A full copy's reason goes in the POST body, never a query string.
            post :download, on: :member
          end
          resource :w9, only: :show, controller: :employee_w9 do
            post :invites, action: :create_invite
            post :paper_upload
          end
          resources :document_requirements, only: :index, controller: :employee_document_requirements
          resources :hr_tasks, only: [ :index, :update ], controller: :employee_hr_tasks
          resources :policies, only: [ :index ], controller: :employee_policies
          post :policy_acknowledgments, to: "employee_policies#create_acknowledgment"
          resources :credentials, only: [ :index, :create, :update ], controller: :employee_credentials
        end
        get "w4_paper_entry/timing", to: "employee_w4_paper_entries#timing"
        resources :w4_exempt_renewals, only: :index
        resources :employee_loans, only: :index
        resources :policies, only: [ :index, :show ], controller: :company_policies
        resources :credential_types, only: [ :index ], controller: :company_credential_types
        resources :verification_items, only: [ :index ], controller: :verification_items do
          post :respond, on: :member
        end
        resources :departments, only: [ :index, :create, :update ]
        resource :employee_organization, only: [ :show, :update ], controller: :employee_organization do
          post :save_role
        end
        resources :documents, only: [ :index, :create, :destroy ] do
          member do
            get :download
            get :preview
            post :opened
            get :activity
          end
        end
        resources :portal_threads, only: [ :index, :show, :create, :update ] do
          get :unread_count, on: :collection
          member do
            post :mark_read
            get :activity
          end
          resources :messages, only: [ :create ], controller: :portal_messages
        end
        resources :portal_file_requests, only: [] do
          post :respond, on: :member
          post :mark_wrong_file, on: :member
        end
        resources :employee_change_requests, only: [ :index, :show, :create ] do
          get :contact_changes, on: :collection
          patch :approve, on: :member
          patch :reject, on: :member
        end
        resources :pay_periods, only: [ :index, :show ] do
          post :approve_review, on: :member
          post :request_changes, on: :member
          post :take_back_change_request, on: :member
          get :preview_pdf, on: :member
          get :receipt, on: :member, to: "payroll_run_receipts#show"
          get "receipt/pdf", on: :member, to: "payroll_run_receipts#pdf"
        end
        resources :payroll_submission_periods, only: [ :index, :show ], param: :ref do
          member do
            get :template
            post :submissions
            post :answer_later
            post :check_hours_report
            post :decision
            post :messages
            get :activity
          end
        end
        resources :imported_pay_periods, only: [ :show ]

        get "pay_stubs/employee/:employee_id", to: "pay_stubs#index"
        get "pay_stubs/:id/download", to: "pay_stubs#download"

        namespace :reports do
          get :payroll_summary_by_employee_pdf
          get :payroll_summary_by_employee_xlsx
          get :tax_summary
          get :tax_summary_csv
          get :tax_summary_pdf
          get :tax_summary_xlsx
          get :employer_liability
          get :employer_liability_csv
          get :employer_liability_pdf
          get :employer_liability_xlsx
          get :form_941_gu
          get :form_941_gu_pdf
          get :form_941_gu_xlsx
          get :quarterly_compliance_packet
          get :quarterly_compliance_packet_pdf
          get :quarterly_compliance_packet_xlsx
          get :quarterly_compliance_packet_form_941_pdf
          get :quarterly_compliance_packet_schedule_b_pdf
          get :quarterly_compliance_packet_w1_pdf
          get :quarterly_compliance_packet_swica_pdf
          get :employee_pay_history
          get :employee_pay_history_csv
          get :employee_pay_history_pdf
          get :employee_pay_history_xlsx
          get :paycheck_history_pdf
          get :paycheck_history_xlsx
          get :deductions_contributions_pdf
          get :deductions_contributions_xlsx
          get :retirement_plans_pdf
          get :retirement_plans_xlsx
          get :installment_loans_pdf
          get :installment_loans_xlsx
          get :dashboard
          get :payroll_register
          get :payroll_register_csv
          get :payroll_register_pdf
          get :payroll_register_xlsx
          get :ytd_summary
          get :ytd_summary_csv
          get :ytd_summary_pdf
          get :ytd_summary_xlsx
          get :annual_payroll_summary
          get :annual_payroll_summary_csv
          get :annual_payroll_summary_pdf
          get :annual_payroll_summary_xlsx
        end
      end if payroll_routes

      namespace :admin do
        resource :filing_submitter, only: [ :show, :update ]
        resources :release_notes, only: %i[index show create update destroy], format: false do
          collection do
            post :import_drafts
          end
          member do
            post :approve
            post :publish
            post :unpublish
            post :screenshots, action: :create_screenshot
            get "screenshots/:screenshot_id", action: :screenshot
            delete "screenshots/:screenshot_id", action: :destroy_screenshot
          end
        end
        get "client_inbox", to: "client_inbox#index"
        get "client_inbox/counts", to: "client_inbox#counts"
        get "client_inbox/hr_tasks", to: "client_inbox#hr_tasks"
        get "client_inbox/run_board", to: "client_inbox#run_board"
        get "client_inbox/pay_period_readiness", to: "client_inbox#pay_period_readiness"
        resources :accounting_handoff_measurements, only: %i[index create destroy] do
          get :availability, on: :collection
        end
        resources :agency_notices, only: %i[index show create update] do
          collection do
            get :assignees
            get :linkable_documents
            get :filing_records
            get :linkable_amendments
          end
          member do
            post :notes, action: :create_note
            post :documents, action: :attach_document
            delete "documents/:document_id", action: :unlink_document, as: :document
            get "documents/:document_id/download", action: :download_document, as: :download_document
          end
        end
        resources :form_941x_corrections, only: %i[index show create update] do
          collection do
            post :preview
            get :suggest_corrected
            post :create_paired_group
          end
          member do
            post :verify_baseline
            post :review
            post :mark_ready
            post :reopen_after_rejection
            post :void
            post :record_disposition
            post :split_into_paired_group
            post :external_original_evidence
            post :statute_extension_evidence
            get "documents/:document_id/download", action: :download_document, as: :download_document
            get :worksheet_pdf
          end
        end
        resources :w2c_correction_batches, only: %i[index show create update] do
          collection do
            get :original_filing_records
            get :employee_options
            get :linkable_documents
          end
          member do
            get :suggestions
            get :employee_baseline
            post :items, action: :upsert_item
            delete "items/:item_id", action: :destroy_item, as: :item
            patch "items/:item_id/furnishing", action: :update_furnishing, as: :item_furnishing
            post :baseline_adjustments, action: :add_baseline_adjustment
            post :verify_baseline
            post :review
            post :ssa_complete, action: :confirm_ssa_complete
            post :form_8508_waiver, action: :record_form_8508_waiver
            post :manual_ssa_review, action: :attest_manual_ssa_review
            get :efw2c_download
            post :shared_baseline_attestation, action: :attest_shared_baseline
            post :ready, action: :mark_ready
            post :void
            patch :drt_sibling_tracking, action: :update_drt_sibling_tracking
            post :external_original_evidence, action: :attach_external_evidence
            get "evidence/:document_id/download", action: :download_evidence, as: :download_evidence
            get :summary_pdf
          end
        end
        patch "employees/:id/intake_exception", to: "employees#review_intake_exception"
        resource :employee_intake_settings, only: [ :show, :update ]
        patch "payroll_standing_changes/rule", to: "payroll_standing_changes#rule"
        post "pay_periods/:pay_period_id/entry_resolutions", to: "payroll_entry_resolutions#create"
        delete "pay_periods/:pay_period_id/entry_resolutions", to: "payroll_entry_resolutions#destroy"
        resources :payroll_standing_changes, only: [ :index, :create, :update ]
        resource :pay_schedule_settings, only: [ :show, :update ] do
          get :payday_calendar
          get :payday_proposal
          get :upcoming_paydays
          get :payday_preview
        end
        resource :fulfillment_step_defaults, only: [ :show, :update ]
        resource :payroll_go_live, only: [ :show ], controller: :payroll_go_live do
          post :preview_setup
          post :apply_setup
          post :record_parallel_run
          post :review_company_setup
          patch :update_review
          post :sign_technical
          post :sign_operations
        end
        resources :payroll_history, only: [ :index ]
        resources :payroll_history_review_items, only: [ :index, :show ] do
          member do
            post :resolve
            post :reopen
          end
        end
        resources :imported_pay_periods, only: [ :show ]

        # CPR-66: Company check settings
        # These must appear before `resources :companies` so paths like
        # `/admin/companies/check_settings` do not get swallowed by `:id`.
        get   "companies/check_settings",     to: "checks#check_settings"
        patch "companies/check_settings",     to: "checks#update_check_settings"
        get   "companies/check_layout",       to: "checks#check_layout"
        post  "companies/test_check_pdf",     to: "checks#test_check_pdf"
        patch "companies/next_check_number",  to: "checks#update_next_check_number"
        match "companies/alignment_test_pdf", to: "checks#alignment_test_pdf", via: [ :get, :post ]

        # Printer Profiles (saved check alignment presets per printer)
        resources :printer_profiles, only: [ :index, :show, :create, :update, :destroy ] do
          collection do
            post :clear_active
          end
          member do
            post :apply
            post :clone
            post :apply_to_all_companies
          end
        end
        put "printer_profile_selections/:check_stock_type", to: "printer_profile_selections#update"
        delete "printer_profile_selections/:check_stock_type", to: "printer_profile_selections#destroy"

        resources :companies, only: [ :index, :show, :create, :update ] do
          collection do
            get :new_client
            post :payday_preview
          end
          resource :hr_offboarding_options, only: [ :show, :update ]
          resource :module_switches, only: [ :show, :update ], controller: :company_module_switches
          resource :entitlements, only: [ :show, :update ], controller: "companies/entitlements"
          resource :website, only: %i[show], controller: "companies/website", format: false do
            match "/", action: :upsert, via: %i[put patch]
            get :media, action: :media_index
            post :media, action: :create_media
            patch "media/:id", action: :update_media
            delete "media/:id", action: :destroy_media
            get "media/:id/content", action: :media_content
            get :pages, action: :pages_index
            match "pages/:page_key", action: :upsert_page, via: %i[put patch]
            get :domains, action: :domains_index
            post :domains, action: :create_domain
            get "domains/:id", action: :show_domain
            post "domains/:id/verify", action: :verify_domain
            delete "domains/:id", action: :destroy_domain
            get :releases, action: :releases_index
            post "releases/:id/rollback", action: :rollback_release
            get :publishing, action: :publishing_status
            post :publish, action: :publish
            get :submissions, action: :submissions_index
            patch "submissions/:id", action: :update_submission
            post "submissions/:id/purge", action: :purge_submission
          end
          resource :checklist_items, only: [ :show, :update ], controller: "companies/checklist_items"
          resource :operating_profile, only: [ :show ], controller: :client_operating_profiles do
            patch :update, on: :member, path: ""
            post :activate_lifecycle_mode, on: :member
          end
          member do
            get :intake_profile
            get :migration_rehearsal_preview
            post :migration_rehearsal, action: :create_migration_rehearsal
            post :retry_migration_rehearsal
            get :training_replay_preview
            post :training_replay, action: :create_training_replay
            post :retry_training_replay
            get :test_workspace_preview
            post :test_workspace, action: :create_test_workspace
            post :retry_test_workspace
            post :archive_test_workspace
            post :restore_test_workspace
            get :migration_promotion_preview
            post :migration_promotion_backup, action: :create_migration_promotion_backup
            post :migration_promotion, action: :apply_migration_promotion
          end
        end
        resources :organizations, only: [ :index, :show, :create, :update ] do
          collection do
            get :company_transfer_preview
            post :transfer_company
          end
          member do
            post "admin_users", to: "organizations#create_admin_user"
            patch "admin_users/:user_id", to: "organizations#update_admin_user"
            post "admin_users/:user_id/resend_invitation", to: "organizations#resend_admin_invitation"
            delete "admin_users/:user_id", to: "organizations#destroy_admin_user"
          end
          resource :entitlements, only: [ :show, :update ], controller: "organizations/entitlements"
          resource :config_defaults, only: [ :show, :update ], controller: "organizations/config_defaults"
          resource :checklist_defaults, only: [ :show, :update ], controller: "organizations/checklist_defaults"
          resource :portal_host, only: [ :show, :update ], controller: "organizations/portal_host"
          resource :support_contact, only: [ :show, :update ], controller: "organizations/support_contact"
          resource :website, only: %i[show], controller: "organizations/website", format: false do
            match "/", action: :upsert, via: %i[put patch]
            get :media, action: :media_index
            post :media, action: :create_media
            patch "media/:id", action: :update_media
            delete "media/:id", action: :destroy_media
            get "media/:id/content", action: :media_content
            get :pages, action: :pages_index
            match "pages/:page_key", action: :upsert_page, via: %i[put patch]
            get :domains, action: :domains_index
            post :domains, action: :create_domain
            get "domains/:id", action: :show_domain
            post "domains/:id/verify", action: :verify_domain
            delete "domains/:id", action: :destroy_domain
            get :releases, action: :releases_index
            post "releases/:id/rollback", action: :rollback_release
            get :publishing, action: :publishing_status
            post :publish, action: :publish
            get :submissions, action: :submissions_index
            patch "submissions/:id", action: :update_submission
            post "submissions/:id/purge", action: :purge_submission
          end
          resources :module_switches, only: [ :index, :update ], param: :key,
            constraints: { key: /[^\/]+/ }, format: false, controller: "organizations/module_switches"
          resources :compliance_clearances, only: [ :index, :create ], controller: "organizations/compliance_clearances" do
            member do
              post :revoke
            end
          end
        end
        get "platform/catalog", to: "platform/catalog#show"
        resources :company_assignments, only: [ :index, :create, :update, :destroy ] do
          collection do
            put :bulk_update
          end
        end
        # Settings → Demo access: each demo company's approved addresses.
        get "demo_access", to: "demo_access#index"
        get "demo_access/:company_id", to: "demo_access#show", constraints: { company_id: /\d+/ }
        patch "demo_access/:company_id", to: "demo_access#update", constraints: { company_id: /\d+/ }
        post "demo_access/:company_id/emails", to: "demo_access#create_email", constraints: { company_id: /\d+/ }
        delete "demo_access/:company_id/emails/:id", to: "demo_access#destroy_email", constraints: { company_id: /\d+/, id: /\d+/ }
        resources :users, only: [ :index, :show, :create, :update, :destroy ] do
          collection do
            post :lookup_phone_number
          end
          member do
            post :activate
            post :deactivate
            post :resend_invitation
            post :lookup_clerk_id
            post :bind_clerk_id
            post :move_practice_copy
            get :two_step_setup
            post :reset_two_step
            post :sign_out_everywhere
          end
        end
        # "Invite someone" on a client's overview page: a client login for the selected client.
        post "client_invites", to: "users#create_client_invite"
        resources :tax_staff_access_grants, only: [ :index, :create, :update ] do
          collection do
            post :invite
            patch :settings, action: :update_settings
          end
          member do
            post :revoke
          end
        end
        resources :audit_logs, only: [ :index ] do
          collection do
            get :export
            get :workers
          end
        end
        get "activity", to: "activity#show"
        get "activity/deploy_readiness", to: "activity#deploy_readiness"
        resources :annual_retirement_limits, only: [ :index, :create, :update ]
        resources :employee_legal_texts, only: %i[index create update destroy], format: false do
          post :publish, on: :member
        end
        get "record_activities/:record_type/:record_id", to: "record_activities#index"
        resources :prior_provider_histories, only: %i[index create] do
          post :preview, on: :collection
          put :draft, on: :collection, action: :save_draft
          post "draft/confirm_registers", on: :collection, action: :confirm_registers
          post "draft/resolve_unmatched", on: :collection, action: :resolve_unmatched
          get :register_template, on: :collection
          post :import_register, on: :collection
          delete :draft, on: :collection, action: :discard_draft
          member do
            post :activate
            post :reverse
            get "source_files/:source_file_id", action: :source_file
          end
        end
        resource :quickbooks_stub_upload, only: [] do
          post :preview
          post :view_page
          post :confirm
        end
        resources :historical_imports, only: %i[index show] do
          collection do
            post :preview
          end
          member do
            post :apply
            post :lock
            post :verify_source_files
            get :download_evidence_manifest
            get "source_files/:source_file_id/download", action: :download_source_file, as: :source_file_download
            post :verify_cutover
            patch :update_cutover_review
            post :approve_cutover
            get :download_cutover_evidence
            post :archive_unlinked_workers
            post :preview_client_bootstrap
            post :apply_client_bootstrap
            post :preview_ytd_bridge
            post :apply_ytd_bridge
            patch "workers/:worker_id", action: :update_worker, as: :worker
          end
        end
        resources :historical_paychecks, only: [] do
          resources :adjustments, controller: "historical_paycheck_adjustments", only: %i[index create] do
            post :preview, on: :collection
          end
        end
        resources :historical_paycheck_adjustments, only: [] do
          member do
            post :reverse
            post :event
          end
        end
        resources :historical_reports, param: :report_type, only: [ :show ] do
          member do
            get :csv
            get :xlsx
            get :pdf
          end
        end
        resources :employee_contact_changes_to_confirm, only: :index do
          patch :confirm, on: :member
          patch :confirm_all, on: :collection
        end
        resources :employee_change_requests, only: [ :index, :show ] do
          member do
            patch :approve
            patch :reject
          end
        end
        resources :employee_verification_items, only: %i[index show] do
          post :search, action: :index, on: :collection
          post :verify, on: :member
          post :return_to_client, on: :member
        end
        resources :client_documents, only: [ :index, :show, :create, :destroy ] do
          member do
            post :review
            get :download
            get :preview
            post :opened
            get :activity
            post :unarchive
          end
        end
        resource :portal_notification_recipients, only: [ :show, :update ]
        get "employee_app_rollout/:company_id", to: "employee_app_rollouts#show"
        get "employee_app_status/:company_id", to: "employee_app_statuses#show"
        get "employee_app_status/:company_id/csv", to: "employee_app_statuses#csv"
        get "employee_app_status/:company_id/xlsx", to: "employee_app_statuses#xlsx"
        post "employee_app_rollout/:company_id/invite", to: "employee_app_rollouts#bulk_invite"
        post "employee_app_rollout/:company_id/resend", to: "employee_app_rollouts#bulk_resend"
        get "employee_app_rollout/:company_id/batches/:batch_id", to: "employee_app_rollouts#invite_batch"
        # No format suffix: "/batches.foo-bar" is not a second path to these
        # actions, so the send throttle (config/initializers/rack_attack.rb) sees one.
        scope format: false do
          get "forms_tracker/:company_id", to: "onboarding_forms#show"
          post "forms_tracker/:company_id/preview", to: "onboarding_forms#preview"
          post "forms_tracker/:company_id/batches", to: "onboarding_forms#start_batch"
          get "forms_tracker/:company_id/batches/:batch_id", to: "onboarding_forms#batch"
          post "forms_tracker/:company_id/batches/:batch_id/cancel", to: "onboarding_forms#cancel_batch"
          post "forms_tracker/:company_id/employees/:employee_id/w4_invite", to: "onboarding_forms#w4_invite"
          post "forms_tracker/:company_id/employees/:employee_id/paper_search", to: "onboarding_forms#paper_search"
          put "forms_tracker/:company_id/settings", to: "onboarding_forms#update_settings"
          get "forms_tracker/:company_id/blank_forms", to: "onboarding_forms#blank_forms"
        end
        get "employees/:employee_id/employee_app", to: "employee_app_rollouts#employee"
        post "employees/:employee_id/employee_app/:operation", to: "employee_app_rollouts#change",
          constraints: { operation: /invite|resend|unlock|revoke|reset_sign_up|replace_phone_login/ }
        # M4-9d: lift the Milestone 4 lock for the selected company (org admins).
        resource :employee_app_switch, only: [ :show, :update ], format: false do
          put :early_access, action: :set_early_access
          delete :early_access, action: :end_early_access
          post :demo_stop
        end
        resource :employee_app_settings, only: [ :show ] do
          patch :branding, action: :update_branding
          put :help_contacts, action: :update_help_contacts
          patch :w2_delivery, action: :update_w2_delivery
          get :logo
          post :logo, action: :upload_logo
          delete :logo, action: :remove_logo
        end
        resources :employee_tax_forms, only: [ :index ], format: false do
          post :post_copies, on: :collection
          post :withdraw, on: :member
          post :mark_paper_mailed, on: :member
        end
        resources :payroll_submission_periods, only: [ :index, :show ], param: :ref do
          member do
            post :acknowledge
            post :start_review
            post :mark_paid
            post :drafts
            post "drafts/:draft_id/post", action: :post_draft, as: :post_draft
            post :messages
            post :seen
            post :start_payroll
            post :mark_change
            get :raises
            post :approve_raises
            post :decline_raise
            post :set_up_raise
            patch :firm_deadlines
            get :activity
          end
        end
        resources :portal_threads, only: [ :index, :show, :create, :update ] do
          get :unread_count, on: :collection
          member do
            post :mark_read
            get :activity
          end
          resources :messages, only: [ :create ], controller: :portal_messages
        end
        resources :portal_file_requests, only: [ :index, :create ] do
          member do
            post :accept
            post :ask_again
            post :withdraw
          end
        end
        resources :user_invitations, only: [ :create ]


        resources :payroll_fields, except: [ :new, :edit ], controller: :payroll_fields
        resources :pay_component_tax_rules, only: [ :index, :create, :update ]
        get "w4_paper_entry/timing", to: "employee_w4_paper_entries#timing"
        resources :w4_reviews, only: %i[index show] do
          member do
            post :apply
            post :invalid
            get :masked_copy
            post :agency_copy
          end
        end
        resources :w9_reviews, only: %i[index show] do
          post :incidents, on: :collection
          member do
            post :apply
            post :invalid
            get :masked_copy
            post :agency_copy
            post :quarantine
            post :release_quarantine
          end
        end
        resources :w4_exempt_renewals, only: :index, controller: :w4_exempt_renewals
        # Onboarding slice 2 (spec v5 §3.1, §8.2): pre-engagement contractors
        # and W-9 requests. 404 while the company's hr.form_requests gate is off.
        resources :w9_intake_contractors, only: :create
        get "onboarding_permissions", to: "w9_intake_contractors#permissions"
        get "employees/:employee_id/w9_intake", to: "w9_intake_contractors#show"
        post "employees/:employee_id/w9_intake/engage", to: "w9_intake_contractors#engage"
        post "employees/:employee_id/w9_intake/close", to: "w9_intake_contractors#close"
        post "employees/:employee_id/request_w9_first", to: "w9_intake_contractors#request_w9_first"
        get "employees/:employee_id/onboarding_form_requests", to: "w9_intake_contractors#requests"
        post "onboarding_form_requests/:id/cancel", to: "w9_intake_contractors#cancel_request"
        get "employees/:employee_id/tin_match_results", to: "employee_tin_match_results#index"
        post "employees/:employee_id/tin_match_results", to: "employee_tin_match_results#create"

        resources :employees, only: [ :index, :show, :create, :update, :destroy ] do
          get :readiness_override, to: "employee_readiness_overrides#show", on: :member
          post :readiness_override, to: "employee_readiness_overrides#create", on: :member
          delete "readiness_override/:override_id", to: "employee_readiness_overrides#destroy", on: :member
          post :clear_readiness_gate, to: "employee_readiness_overrides#clear_readiness_gate", on: :member
          member do
            post :deactivate
            post :cancel_scheduled_compensation
            post :terminate
            post :reactivate
            post :transition_tax_classification
            post :resolve_configuration_review_item
            post :reveal_tax_id
          end
          resource :hours_evidence, only: :show, controller: :employee_hours_evidence
          resource :separation_preview, only: :show, controller: :employee_separation_previews
          resources :final_pay_rehearsals, only: %i[index show create], controller: :employee_final_pay_rehearsals do
            member do
              post :delivery
              post :dispute
              post :notices
              post :conceded_payment
              post :resolution
            end
          end
          resources :withholding_letters, only: %i[index create], controller: :employee_withholding_letters do
            get :rehire_status, on: :collection
          end
          resource :w4_summary, only: :show, controller: :employee_w4_summaries
          resources :signed_forms, only: :index, controller: :employee_signed_forms
          resource :w4_paper_entry, only: :create, controller: :employee_w4_paper_entries do
            get :timing
          end
          resources :w4_assisted_sessions, only: :create, controller: :employee_w4_assisted_sessions do
            collection do
              get :eligibility
              get :copies
              post :in_person_copy
            end
          end
          resources :signed_form_uploads, only: %i[index create], controller: :employee_signed_form_uploads do
            get :download, on: :member
          end
          resource :w9, only: :show, controller: :employee_w9 do
            post :invites, action: :create_invite
            post :paper_upload
          end
          resources :work_profiles, only: [ :index, :create ], controller: :employee_work_profiles do
            post :confirm, on: :member
          end
          resources :tipped_occupations, only: %i[index create update destroy], controller: :employee_tipped_occupations
          resources :retirement_elections, only: [ :index, :create ], controller: :employee_retirement_elections
          resources :retirement_year_inputs, only: [ :index, :create ], controller: :employee_retirement_year_inputs
          resources :document_requirements, only: [ :index, :update ], controller: :employee_document_requirements
          resources :hr_tasks, only: [ :index, :update ], controller: :employee_hr_tasks
          resources :policies, only: [ :index ], controller: :employee_policies
          post :policy_acknowledgments, to: "employee_policies#create_acknowledgment"
          resources :credentials, only: [ :index, :create, :update ], controller: :employee_credentials
          resources :notes, only: [ :index, :create ], controller: :employee_notes do
            member do
              patch :hide
              get :original
            end
          end
          resources :time_records, only: [ :index, :create, :update ], controller: :employee_time_records
          resources :payroll_fields, only: [ :index, :create, :update, :destroy ], controller: :employee_payroll_fields do
            collection do
              post :bulk_update
              post :create_and_assign
              post :create_personal
              post :convert_legacy
            end
            member do
              patch :pay_item
            end
          end
        end

        # Employee Bulk Import
        resources :policies, only: [ :index, :show, :create, :update ], controller: :company_policies do
          post :versions, action: :publish_version, on: :member
        end
        resources :credential_types, only: [ :index, :create, :update ], controller: :company_credential_types
        # Payroll accounting entries; every endpoint answers 403 module_off while the switch is off.
        namespace :books do
          resources :accounts, only: [ :index, :create, :update ]
          resources :choices, only: [ :index, :create ] do
            get :history, on: :collection
            post :bulk, on: :collection
          end
          resources :entries, only: [ :index, :show ] do
            get :unsigned, on: :collection
            post :sign, on: :member
          end
          post "signed_entries/:id/withdraw", to: "signed_entries#withdraw", as: :withdraw_signed_entry
          resources :exports, only: [ :index, :create ] do
            patch :settings, on: :collection, action: :update_settings
            post :import_status, on: :member, action: :update_import_status
          end
        end
        # Certified payroll setup (CP-0.3); every endpoint but hours recovery answers 403 module_off while the switch is off.
        namespace :certified_payroll do
          resources :projects, only: [ :index, :show, :create, :update ] do
            resources :regimes, only: [ :create, :update, :destroy ]
            # Portal export settings: codes, code maps, rows per file, personal-details opt-in (CP-2.2).
            resources :portal_mappings, only: [ :index, :create, :update ]
            # Wage determination revisions with their trade rates and PDF (CP-0.4).
            resources :wage_determinations, only: [ :index, :create, :update ] do
              member do
                post :document, action: :upload_document
                get :document, action: :download_document
              end
              resources :rates, only: [ :create, :update, :destroy ], controller: :wd_rates do
                post :import, on: :collection
              end
            end
          end
          resources :classifications, only: [ :index, :create, :update ]
          # Copeland Act classification of deduction types and workers' written authorizations (CP-1.4b).
          resources :deductions, only: [ :index, :update ]
          patch "deduction_authorizations/:id", to: "deductions#authorization", as: :deduction_authorization
          # Certified hours entry (CP-1.1): the weekly grid saves one employee's lines; the CSV import previews, then saves all or none.
          resources :time_entries, only: [ :index ] do
            collection do
              put :replace
              post :import
              get :recovery
            end
          end
          # Weekly certified payroll reports (CP-1.5): build, rebuild a draft, mark ready, reopen, Final box, revise;
          # the WH-347 PDF download (CP-1.6); signing (CP-1.7); the portal export (CP-2.2).
          resources :reports, only: [ :index, :show, :create, :update ] do
            member do
              get :pdf
              get :export
              post :rebuild
              post :ready
              post :reopen
              post :revise
              # Statement of Compliance signature (CP-1.7): the ceremony text, sign electronically, or print and record an ink signature.
              get :ceremony
              post :sign
              get :wet_signature_pdf
              post :wet_signature
              # The stored signed original, also after a revision supersedes the report.
              get :signed_pdf
            end
          end
          # Certifying officials (CP-1.7): who may sign the company's certified payrolls.
          resources :certifying_officials, only: [ :index, :create, :destroy ]
        end
        get    "employee_bulk_imports/template", to: "employee_bulk_imports#template"
        post   "employee_bulk_imports/preview",  to: "employee_bulk_imports#preview"
        delete "employee_bulk_imports/preview/:preview_id", to: "employee_bulk_imports#cancel_preview"
        post   "employee_bulk_imports/apply_json", to: "employee_bulk_imports#apply_json"

        # Review and confirm many workers' work profiles at once
        get  "employee_work_profile_reviews", to: "employee_work_profile_reviews#index"
        post "employee_work_profile_reviews/confirm", to: "employee_work_profile_reviews#confirm"

        # Employee Contact Hygiene (shared & placeholder email cleanup)
        get    "employee_contact_hygiene/shared_emails", to: "employee_contact_hygiene#shared_emails"
        post   "employee_contact_hygiene/placeholder_emails", to: "employee_contact_hygiene#mark_placeholder_email"
        delete "employee_contact_hygiene/placeholder_emails", to: "employee_contact_hygiene#unmark_placeholder_email"
        post   "employee_contact_hygiene/clear_shared_emails", to: "employee_contact_hygiene#clear_shared_emails"
        resources :departments, only: [ :index, :create, :update ]
        resource :employee_organization, only: [ :show, :update ], controller: :employee_organization do
          post :save_role
        end
        get "timekeeping_practice_choices", to: "timekeeping_practice_choices#index"
        post "timekeeping_practice_choices/refresh", to: "timekeeping_practice_choices#refresh"
        get "timekeeping_staff_time_history", to: "timekeeping_staff_time_history#show"
        get "timekeeping_staff_time_history/entries/:source_entry_id", to: "timekeeping_staff_time_history#entry"
        post "timekeeping_staff_time_history/imports", to: "timekeeping_staff_time_history#create_import"
        post "timekeeping_staff_time_history/imports/:import_id/chunks", to: "timekeeping_staff_time_history#apply_chunk"
        post "timekeeping_staff_time_history/imports/:import_id/stop", to: "timekeeping_staff_time_history#stop_import"
        post "timekeeping_staff_time_history/items/:item_id/disposition", to: "timekeeping_staff_time_history#dispose_item"
        post "timekeeping_staff_time_history/items/bulk_accept_unassigned", to: "timekeeping_staff_time_history#bulk_accept_unassigned"
        concerns :company_timekeeping
        # Staff only: deletes a company's stored AIRE kiosk PINs (never on /client).
        post "timekeeping_kiosks/legacy_pins/expire", to: "timekeeping_kiosks#expire_legacy_pins"
        post "timekeeping_assignments/review_groups/:id/reviewers", to: "timekeeping_assignments#assign_reviewer"
        post "timekeeping_assignments/review_groups/:id/reviewers/:user_id/revoke", to: "timekeeping_assignments#revoke_reviewer"
        get "timekeeping_policy_settings", to: "timekeeping_policy_settings#show"
        put "timekeeping_policy_settings", to: "timekeeping_policy_settings#update"
        put "timekeeping_policy_settings/break_types", to: "timekeeping_policy_settings#break_types"
        post "timekeeping_policy_settings/wording_approval", to: "timekeeping_policy_settings#wording_approval"
        get "timekeeping_time_only_grants", to: "timekeeping_time_only_grants#index"
        post "timekeeping_time_only_grants", to: "timekeeping_time_only_grants#create"
        post "timekeeping_time_only_grants/:id/revoke", to: "timekeeping_time_only_grants#revoke"
        get "external_workforce_history", to: "external_workforce_history#index"
        get "external_workforce_history/snapshots/:id", to: "external_workforce_history#show_snapshot"
        post "external_workforce_history/snapshots/:id/verify", to: "external_workforce_history#verify_snapshot"
        post "external_workforce_history/snapshots/:id/convert_statements_obligations/preview",
          to: "external_workforce_history#preview_statement_obligation_conversion"
        post "external_workforce_history/snapshots/:id/convert_statements_obligations",
          to: "external_workforce_history#convert_statements_obligations"
        get "external_workforce_history/snapshots/:id/records", to: "external_workforce_history#records"
        get "external_workforce_history/records/:id", to: "external_workforce_history#show_record"
        get "external_workforce_history/identity_mappings", to: "external_workforce_history#identity_mappings"
        post "external_workforce_history/identity_mappings/:id/disposition", to: "external_workforce_history#record_disposition"
        post "external_workforce_history/identity_mappings/:id/login_link", to: "external_workforce_history#record_login_link"
        get "external_workforce_history/statements_obligations", to: "external_workforce_history#statements_obligations"
        get "external_workforce_history/employees/:employee_id/period_evidence",
          to: "external_workforce_history#employee_period_evidence"
        get "external_workforce_history/cutoff_carry", to: "external_workforce_cutoff_carries#index"
        post "external_workforce_history/snapshots/:id/cutoff_carry/preview", to: "external_workforce_cutoff_carries#preview"
        post "external_workforce_history/snapshots/:id/cutoff_carry", to: "external_workforce_cutoff_carries#create"
        get "external_workforce_conversions", to: "external_workforce_conversions#index"
        post "external_workforce_conversions/snapshots/:snapshot_id/convert", to: "external_workforce_conversions#convert"
        get "external_workforce_conversions/snapshots/:snapshot_id/reconciliation", to: "external_workforce_conversions#reconciliation"
        get "external_workforce_conversions/runs/:id", to: "external_workforce_conversions#show_run"
        get "external_workforce_conversions/runs/:id/items", to: "external_workforce_conversions#items"
        get "external_workforce_conversions/runs/:id/role_mappings", to: "external_workforce_conversions#role_mappings"
        get "external_workforce_conversions/runs/:id/leave_requests", to: "external_workforce_conversions#leave_requests"
        get "external_workforce_conversions/runs/:id/leave_requests/:source_id/trace", to: "external_workforce_conversions#leave_trace"
        get "workforce_evidence/search", to: "workforce_evidence#search"
        get "workforce_evidence/records/:id", to: "workforce_evidence#show_record"
        get "workforce_evidence/snapshots/:id/restore", to: "workforce_evidence#restore"
        get "workforce_evidence/snapshots/:id/retention", to: "workforce_evidence#retention_status"
        post "workforce_evidence/snapshots/:id/expire", to: "workforce_evidence#expire"
        get "workforce_evidence/holds", to: "workforce_evidence#holds"
        post "workforce_evidence/holds", to: "workforce_evidence#create_hold"
        post "workforce_evidence/holds/:id/release", to: "workforce_evidence#release_hold"
        get "timekeeping_statements", to: "timekeeping_statements#index"
        get "timekeeping_statements/workers/:employee_id", to: "timekeeping_statements#worker"
        post "timekeeping_statements/workers/:employee_id/deliver", to: "timekeeping_statements#deliver"
        post "timekeeping_statements/requests/:request_id/dismiss", to: "timekeeping_statements#dismiss"
        post "timekeeping_statements/links/:link_id/revoke", to: "timekeeping_statements#revoke_link"
        get  "timekeeping_leave_requests", to: "timekeeping_leave_requests#index"
        post "timekeeping_leave_requests/:id/approve", to: "timekeeping_leave_requests#approve"
        post "timekeeping_leave_requests/:id/decline", to: "timekeeping_leave_requests#decline"
        post "timekeeping_leave_requests/:id/undo_decision", to: "timekeeping_leave_requests#undo_decision"
        post "timekeeping_leave_requests/:id/change_decision", to: "timekeeping_leave_requests#change_decision"
        get  "timekeeping_today", to: "timekeeping_today#show"
        get  "timekeeping_today/whos_working", to: "timekeeping_today#whos_working"

        get "timekeeping_roles_access", to: "timekeeping_roles_access#show"
        get "timekeeping_period_ownership_fence", to: "timekeeping_period_ownership_fences#show", format: false
        get "timekeeping_period_ownership_fence/inventory", to: "timekeeping_period_ownership_fences#inventory", format: false
        post "timekeeping_period_ownership_fence/begin_activation", to: "timekeeping_period_ownership_fences#begin_activation", format: false
        post "timekeeping_period_ownership_fence/complete_activation", to: "timekeeping_period_ownership_fences#complete_activation", format: false
        post "timekeeping_period_ownership_fence/begin_rollback", to: "timekeeping_period_ownership_fences#begin_rollback", format: false
        post "timekeeping_period_ownership_fence/complete_rollback", to: "timekeeping_period_ownership_fences#complete_rollback", format: false
        get  "timekeeping_handoff_rehearsals", to: "timekeeping_handoff_rehearsals#index", format: false
        get  "timekeeping_handoff_rehearsals/readiness", to: "timekeeping_handoff_rehearsals#readiness", format: false
        get  "timekeeping_handoff_rehearsals/:id", to: "timekeeping_handoff_rehearsals#show", format: false
        post "timekeeping_handoff_rehearsals/evaluate", to: "timekeeping_handoff_rehearsals#evaluate", format: false
        post "timekeeping_handoff_rehearsals/rehearse", to: "timekeeping_handoff_rehearsals#rehearse", format: false
        post "timekeeping_handoff_rehearsals/pin_drafts", to: "timekeeping_handoff_rehearsals#pin_drafts", format: false
        get  "timekeeping_lock_grants", to: "timekeeping_lock_grants#index", format: false
        post "timekeeping_lock_grants", to: "timekeeping_lock_grants#create", format: false
        post "timekeeping_lock_grants/:id/revoke", to: "timekeeping_lock_grants#revoke", format: false
        get  "timekeeping_self_approval_grants", to: "timekeeping_self_approval_grants#index", format: false
        post "timekeeping_self_approval_grants", to: "timekeeping_self_approval_grants#create", format: false
        post "timekeeping_self_approval_grants/:id/revoke", to: "timekeeping_self_approval_grants#revoke", format: false
        get "timekeeping_cutoff", to: "timekeeping_cutoffs#show"
        post "timekeeping_cutoff/changes", to: "timekeeping_cutoffs#change", format: false
        get "timekeeping_cutoff_mode", to: "timekeeping_cutoff_modes#show", format: false
        post "timekeeping_cutoff_mode", to: "timekeeping_cutoff_modes#update", format: false
        post "timekeeping_cutoff/acknowledge", to: "timekeeping_cutoffs#acknowledge", format: false
        get  "timekeeping_clock_rules", to: "timekeeping_clock_rules#show"
        put  "timekeeping_clock_rules", to: "timekeeping_clock_rules#update"
        get  "timekeeping_work_details", to: "timekeeping_work_details#index"
        put  "timekeeping_work_details/settings", to: "timekeeping_work_details#update_settings"
        post "timekeeping_work_details/shifts/:shift_id/lines", to: "timekeeping_work_details#correct_shift"
        post "timekeeping_work_details/day_logs/:id/lines", to: "timekeeping_work_details#correct_day_log"
        post "timekeeping_work_details/day_logs/:id/approve", to: "timekeeping_work_details#approve_day_log"
        get  "timekeeping_hours_report", to: "timekeeping_hours_reports#show"
        get  "timekeeping_hours_report/exports", to: "timekeeping_hours_reports#exports"
        post "timekeeping_hours_report/exports", to: "timekeeping_hours_reports#create_export"
        get  "timekeeping_hours_report/exports/:id/download", to: "timekeeping_hours_reports#download_export", format: false
        post "timekeeping_hours_report/corrections", to: "timekeeping_hours_reports#correct"
        get  "pay_periods/:pay_period_id/native_hours_preview", to: "timekeeping_native_hours_previews#show"
        post "pay_periods/:pay_period_id/native_hours_preview", to: "timekeeping_native_hours_previews#create"
        get  "pay_periods/:pay_period_id/native_time_pay", to: "native_time_pay_applications#show"
        post "pay_periods/:pay_period_id/native_time_pay", to: "native_time_pay_applications#create"
        get  "pay_periods/:pay_period_id/source_freshness", to: "payroll_source_freshness#show"
        post "pay_periods/:pay_period_id/source_freshness/dispositions", to: "payroll_source_freshness#create_disposition"
        post "pay_periods/:pay_period_id/source_freshness/confirmation", to: "payroll_source_freshness#create_confirmation"
        post "pay_periods/:pay_period_id/source_freshness/dispositions/:disposition_id/deliveries",
             to: "payroll_source_freshness#create_delivery"

        post "timekeeping/shifts/:shift_id/exceptions/attest",
             to: "timekeeping_exception_attestations#create",
             format: false
        get "time_tracking_sources/:source_id/health", to: "time_tracking_source_health#show"
        resources :time_tracking_sources, except: [ :new, :edit ] do
          resource :history_approval, only: [], controller: :aire_history_approvals do
            post :preview
            post :approve
            get "operations/:operation_id", action: :operation
          end
          member do
            post :test_connection
            put :delegation, action: :save_delegation
            delete :delegation, action: :destroy_delegation
            get :account_link, action: :show_aire_account_link
            post :account_link, action: :create_aire_account_link
            delete :account_link, action: :destroy_aire_account_link
            get :aire_account_link, action: :show_aire_account_link
            post :aire_account_link, action: :create_aire_account_link
            delete :aire_account_link, action: :destroy_aire_account_link
          end
        end

        delete "pay_periods/:pay_period_id/excluded_employees/:employee_id", to: "pay_period_excluded_employees#destroy"

        post "payroll_job_retry", to: "pay_periods#retry_stuck_job"
        resources :pay_periods do
          post :review_wage_warning, on: :member
          patch :supplemental_withholding_method, on: :member
          patch :worksheet_draft, on: :member, action: :save_worksheet_draft
          delete :worksheet_draft, on: :member, action: :discard_worksheet_draft

          resource :aire_payroll_calendar, only: [ :show ], controller: :aire_payroll_calendars do
            post :publish
            post :retry_delivery
            post :refresh
            post :change_cutoff
            post :reopen_lock
          end
          resource :time_tracking_calendar, only: [ :show ], controller: :aire_payroll_calendars do
            post :publish
            post :retry_delivery
            post :refresh
            post :change_cutoff
            post :reopen_lock
          end
          resource :aire_payroll_cockpit, only: [ :show ], controller: :aire_payroll_cockpits do
            get :manual_review
            get :payment_evidence
            post :payment_attestations, action: :create_payment_attestation
            post "payment_attestations/:payment_attestation_id/retract", action: :retract_payment_attestation
            post "payment_attestations/:payment_attestation_id/resolve", action: :resolve_payment_attestation
            post "payment_resolutions/:manual_allocation_id/retry", action: :retry_payment_resolution
            post :manual_allocations, action: :create_manual_allocation
            post "manual_allocations/:manual_allocation_id/retry", action: :retry_manual_allocation, as: :retry_manual_allocation
            get :time_entries
            get :exceptions
            get :late_hours
            post :late_hours, action: :pay_late_hours
            post "late_hours/:late_hours_run_id/retry", action: :retry_late_hours
            post "late_hours/:late_hours_run_id/cancel", action: :cancel_late_hours
            get :settlement_cases
            post :employee_mapping, action: :confirm_employee_mapping
            post :finalize
            post "time_entries/:time_entry_id/approval", action: :approve_time_entry, as: :time_entry_approval
            post "time_entries/:time_entry_id/overtime_approval", action: :approve_time_entry_overtime, as: :time_entry_overtime_approval
            post "time_entries/:time_entry_id/correction", action: :correct_time_entry, as: :time_entry_correction
            post "settlement_cases/:settlement_case_id/route", action: :route_settlement_case, as: :settlement_case_route
          end
          resource :time_tracking_cockpit, only: [ :show ], controller: :aire_payroll_cockpits do
            get :manual_review
            get :payment_evidence
            post :payment_attestations, action: :create_payment_attestation
            post "payment_attestations/:payment_attestation_id/retract", action: :retract_payment_attestation
            post "payment_attestations/:payment_attestation_id/resolve", action: :resolve_payment_attestation
            post "payment_resolutions/:manual_allocation_id/retry", action: :retry_payment_resolution
            post :manual_allocations, action: :create_manual_allocation
            post "manual_allocations/:manual_allocation_id/retry", action: :retry_manual_allocation, as: :retry_manual_allocation
            get :time_entries
            get :exceptions
            get :late_hours
            post :late_hours, action: :pay_late_hours
            post "late_hours/:late_hours_run_id/retry", action: :retry_late_hours
            post "late_hours/:late_hours_run_id/cancel", action: :cancel_late_hours
            get :settlement_cases
            post :employee_mapping, action: :confirm_employee_mapping
            post :finalize
            post "time_entries/:time_entry_id/approval", action: :approve_time_entry, as: :time_entry_approval
            post "time_entries/:time_entry_id/overtime_approval", action: :approve_time_entry_overtime, as: :time_entry_overtime_approval
            post "time_entries/:time_entry_id/correction", action: :correct_time_entry, as: :time_entry_correction
            post "settlement_cases/:settlement_case_id/route", action: :route_settlement_case, as: :settlement_case_route
          end
          resources :payroll_liabilities, only: [ :index ]
          resources :custom_checklist_items, only: [ :index, :update ], controller: "pay_periods/custom_checklist_items"
          post "fulfillment_steps/initialize", to: "pay_periods/fulfillment_steps#create", as: :initialize_fulfillment_steps
          resource :loan_schedule, only: [ :show ], controller: "pay_periods/loan_schedules" do
            post :decisions, action: :create_decision
            post "decisions/:decision_id/revoke", action: :revoke_decision, as: :revoke_decision
          end
          resources :fulfillment_steps, only: [ :index, :update ], controller: "pay_periods/fulfillment_steps" do
            get :linkable_documents, on: :collection
            member do
              post :proof, action: :attach_proof
              get "proof_documents/:document_id", action: :download_proof, as: :proof_document
            end
          end
          member do
            get :client_review
            post :record_client_approval
            post :override_client_approval
            post :run_payroll
            post :discard_certified_hours
            post :refresh_setup
            post :add_usual_pay
            get :correction_preflight
            post :reopen_unpaid
            post :complete_rollback_review
            post :adopt_confirmed_workweek
            get :payroll_field_inputs
            get :comparison
            post :approve
            post :unapprove
            post :commit
            get :promoted_payment_preview
            post :prepare_promoted_payment
            patch :correct_pay_date
            post :generate_fit_check
            # CPR-71: Payroll correction workflow
            post :void
            post :create_correction_run
            get  :correction_history
            get :corrected_hours
            post :connect_corrected_hours
            # Per-employee corrective paycheck (off-cycle supplemental period)
            post :corrective_paycheck_preview
            post :corrective_paychecks
            get  :supplemental_pay_periods
            # Payroll import (MoSa Revel PDF + Excel)
            get :supplemental_template, to: "payroll_imports#supplemental_template"
            get :current_import, to: "payroll_imports#current"
            post :resolve_portal_source, to: "payroll_imports#resolve_portal_source"
            post :preview_import, to: "payroll_imports#preview"
            post :rematch_import, to: "payroll_imports#rematch"
            post :remove_import_source, to: "payroll_imports#remove_source"
            post :import_tip_treatment, to: "payroll_imports#tip_treatment"
            post :import_installment_loan, to: "payroll_imports#installment_loan"
            post :apply_import, to: "payroll_imports#apply"
            # Timecard OCR CSV import
            post :preview_timecard_import, to: "timecard_imports#preview"
            post :apply_timecard_import, to: "timecard_imports#apply"
            post :preview_time_tracking_import, to: "time_tracking_imports#preview"
            post :preview_time_tracking_correction, to: "time_tracking_imports#correction_preview"
            post :confirm_time_tracking_correction, to: "time_tracking_imports#correction_confirm"
            get :time_tracking_correction_delivery, to: "time_tracking_imports#correction_delivery"
            post :retry_time_tracking_correction_delivery, to: "time_tracking_imports#correction_delivery_retry"
            post :apply_time_tracking_import, to: "time_tracking_imports#apply"
            post :reconcile_time_tracking_import, to: "time_tracking_imports#reconcile"
          end

          resources :payroll_intake_imports, only: [ :index, :show ] do
            collection do
              get :template
              post :preview
            end
            member do
              post :apply
              get "documents/:document_id/download", action: :download_source_document, as: :source_document_download
              get "documents/:document_id/preview", action: :preview_source_document, as: :source_document_preview
            end
          end

          resources :payroll_items, only: [ :index, :show, :create, :update, :destroy ] do
            member do
              post :recalculate
              post :reset_certified_pay
              patch :payment_method, action: :update_payment_method
            end
          end

          # CPR-66: Check printing (pay-period scoped)
          get  "checks",                    to: "checks#index"
          get  "checks/preview_pdf", to: "checks#preview_pdf"
          get  "checks/rehearsal_preview_pdf", to: "checks#rehearsal_preview_pdf"
          post "checks/batch_pdf",          to: "checks#batch_pdf"
          post "checks/mark_all_printed",   to: "checks#mark_all_printed"
          post "checks/mark_all_delivered", to: "checks#mark_all_delivered"
          get  "checks/issue_review",       to: "checks#issue_review"
          get  "check_print_queue",          to: "check_print_runs#queue"
          get  "check_print_runs",           to: "check_print_runs#index"
          get  "print_history",              to: "print_history#index"
          get  "check_print_generations/active", to: "check_print_generations#active"
          post "check_print_generations",     to: "check_print_generations#create"
          get  "check_print_generations/:id", to: "check_print_generations#show"
          patch "check_numbers",              to: "check_numbers#update"
          post "check_print_runs",           to: "check_print_runs#create"
        end

        post "print_history", to: "print_history#create"
        resources :check_print_runs, only: [] do
          member do
            get :pdf
          end
        end

        get "check_register", to: "check_register#index"
        get "check_register/export", to: "check_register#export"
        post "check_register/events", to: "check_register#create_event"

        get "pay_periods/:pay_period_id/final_record.xlsx", to: "payroll_final_records#xlsx"
        get "pay_periods/:pay_period_id/final_record.pdf", to: "payroll_final_records#pdf"
        get "pay_periods/:pay_period_id/final_record", to: "payroll_final_records#show"
        get "pay_periods/:id/receipt", to: "payroll_run_receipts#show"
        get "pay_periods/:id/receipt/pdf", to: "payroll_run_receipts#pdf"

        # CPR-66: Per-item check actions (payroll_item_id param)
        get  "payroll_items/:payroll_item_id/check",             to: "checks#show",           as: :payroll_item_check
        post "payroll_items/:payroll_item_id/check/release_number", to: "checks#release_check_number"
        post "payroll_items/:payroll_item_id/check/mark_printed", to: "checks#mark_printed",  as: :payroll_item_check_mark_printed
        post "payroll_items/:payroll_item_id/check/mark_delivered", to: "checks#mark_delivered", as: :payroll_item_check_mark_delivered
        patch "payroll_items/:payroll_item_id/check_number",      to: "checks#update_check_number", as: :payroll_item_check_number
        post "payroll_items/:payroll_item_id/direct_deposit/confirm_payment", to: "checks#confirm_direct_deposit_payment"
        post "payroll_items/:payroll_item_id/reverse_paycheck", to: "checks#reverse_paycheck"
        post "payroll_items/:payroll_item_id/void",              to: "checks#void",           as: :payroll_item_void
        post "payroll_items/:payroll_item_id/reprint",           to: "checks#reprint",        as: :payroll_item_reprint
        # Replace (uncashed) — void + cut a corrected check on the same item.
        # Used when the original check is in your possession (never given out
        # or returned by the employee uncashed) and the financial values need
        # to change (otherwise use reprint).
        post "payroll_items/:payroll_item_id/replace_check_preview", to: "checks#replace_preview", as: :payroll_item_replace_check_preview
        post "payroll_items/:payroll_item_id/replace_check",         to: "checks#replace_check",   as: :payroll_item_replace_check
        # p5.04 (#901): dark detached AIRE check corrections with bank non-clearing proof.
        post "payroll_items/:payroll_item_id/detached_check_corrections/reissue", to: "detached_check_corrections#reissue"
        post "payroll_items/:payroll_item_id/detached_check_corrections/whole_payroll_void_proof",
          to: "detached_check_corrections#whole_payroll_void_proof"
        post "payroll_items/:payroll_item_id/detached_check_corrections/stop_payment_renewal",
          to: "detached_check_corrections#stop_payment_renewal"

        # Reports
        get "reports/dashboard", to: "reports#dashboard"
        get "reports/payroll_register", to: "reports#payroll_register"
        get "reports/payroll_register_csv", to: "reports#payroll_register_csv"
        get "reports/payroll_register_pdf", to: "reports#payroll_register_pdf"
        get "reports/payroll_register_xlsx", to: "reports#payroll_register_xlsx"
        get "reports/employee_pay_history", to: "reports#employee_pay_history"
        get "reports/employee_pay_history_csv", to: "reports#employee_pay_history_csv"
        get "reports/employee_pay_history_pdf", to: "reports#employee_pay_history_pdf"
        get "reports/employee_pay_history_xlsx", to: "reports#employee_pay_history_xlsx"
        get "reports/tax_summary", to: "reports#tax_summary"
        get "reports/tax_summary_csv", to: "reports#tax_summary_csv"
        get "reports/tax_summary_pdf", to: "reports#tax_summary_pdf"
        get "reports/tax_summary_xlsx", to: "reports#tax_summary_xlsx"
        get "reports/employer_liability", to: "reports#employer_liability"
        get "reports/employer_liability_csv", to: "reports#employer_liability_csv"
        get "reports/employer_liability_pdf", to: "reports#employer_liability_pdf"
        get "reports/employer_liability_xlsx", to: "reports#employer_liability_xlsx"
        get "reports/ytd_summary", to: "reports#ytd_summary"
        get "reports/ytd_summary_csv", to: "reports#ytd_summary_csv"
        get "reports/ytd_summary_pdf", to: "reports#ytd_summary_pdf"
        get "reports/ytd_summary_xlsx", to: "reports#ytd_summary_xlsx"
        get "reports/annual_payroll_summary", to: "reports#annual_payroll_summary"
        get "reports/annual_payroll_summary_csv", to: "reports#annual_payroll_summary_csv"
        get "reports/annual_payroll_summary_pdf", to: "reports#annual_payroll_summary_pdf"
        get "reports/annual_payroll_summary_xlsx", to: "reports#annual_payroll_summary_xlsx"
        get "reports/federal_deposit_schedule_determination", to: "reports#federal_deposit_schedule_determination"
        put "reports/federal_deposit_schedule_determination", to: "reports#update_federal_deposit_schedule_determination"
        post "reports/federal_deposit_schedule_determination/confirm", to: "reports#confirm_federal_deposit_schedule_determination"
        post "reports/federal_deposit_schedule_determination/second_review", to: "reports#second_review_federal_deposit_schedule_determination"
        get "reports/overrides.csv", to: "overrides_report#export"
        get "reports/overrides", to: "overrides_report#index"
        get "reports/quarterly_compliance_packet", to: "reports#quarterly_compliance_packet"
        post "reports/quarterly_compliance_packet_workflow", to: "reports#start_quarterly_compliance_packet_workflow"
        get "reports/quarterly_compliance_packet_pdf", to: "reports#quarterly_compliance_packet_pdf"
        get "reports/quarterly_compliance_packet_xlsx", to: "reports#quarterly_compliance_packet_xlsx"
        get "reports/quarterly_compliance_packet_form_941_pdf", to: "reports#quarterly_compliance_packet_form_941_pdf"
        get "reports/quarterly_compliance_packet_schedule_b_pdf", to: "reports#quarterly_compliance_packet_schedule_b_pdf"
        get "reports/quarterly_compliance_packet_w1_pdf", to: "reports#quarterly_compliance_packet_w1_pdf"
        get "reports/quarterly_compliance_packet_swica_pdf", to: "reports#quarterly_compliance_packet_swica_pdf"
        get "reports/quarterly_compliance_packet_swica_ascii", to: "reports#quarterly_compliance_packet_swica_ascii"
        patch "reports/quarterly_compliance_packet_task/:id", to: "reports#update_quarterly_compliance_packet_task"
        get "reports/quarterly_compliance_packet_official_form_defaults", to: "reports#quarterly_compliance_packet_official_form_defaults"
        post "reports/quarterly_compliance_packet_official_form_preview", to: "reports#quarterly_compliance_packet_official_form_preview"
        post "reports/quarterly_compliance_packet_official_form_download", to: "reports#quarterly_compliance_packet_official_form_download"
        get "reports/form_941_gu", to: "reports#form_941_gu"
        get "reports/form_941_gu_pdf", to: "reports#form_941_gu_pdf"
        get "reports/form_941_gu_xlsx", to: "reports#form_941_gu_xlsx"
        get "reports/w2_gu_efw2", to: "reports#w2_gu_efw2"
        get "reports/form_1099_pub1220", to: "reports#form_1099_pub1220"
        get "reports/form_1096_totals", to: "reports#form_1096_totals"
        get "reports/w3ss_pdf", to: "reports#w3ss_pdf"
        get "reports/w2_gu", to: "reports#w2_gu"
        post "reports/w2_gu_preflight", to: "reports#w2_gu_preflight"
        get "reports/w2_gu_filing_readiness", to: "reports#w2_gu_filing_readiness"
        post "reports/w2_gu_mark_ready", to: "reports#w2_gu_mark_ready"
        get "reports/w2_gu_csv", to: "reports#w2_gu_csv"
        get "reports/w2_gu_pdf", to: "reports#w2_gu_pdf"
        get "reports/w2_gu_xlsx", to: "reports#w2_gu_xlsx"
        get "reports/w2_gu_employee_copies", to: "reports#w2_gu_employee_copies"
        get "reports/w2_gu_copy_1_drt", to: "reports#w2_gu_copy_1_drt"
        get "reports/form_1099_nec", to: "reports#form_1099_nec"
        get "reports/form_1099_nec_csv", to: "reports#form_1099_nec_csv"
        get "reports/form_1099_nec_pdf", to: "reports#form_1099_nec_pdf"
        get "reports/form_1099_nec_xlsx", to: "reports#form_1099_nec_xlsx"
        get "reports/form_1099_nec_recipient_copies", to: "reports#form_1099_nec_recipient_copies"
        get "reports/form_1099_nec_payer_record", to: "reports#form_1099_nec_payer_record"

        get "payroll_filing_responsibilities", to: "payroll_filing_responsibilities#index"
        put "payroll_filing_responsibilities", to: "payroll_filing_responsibilities#upsert"
        get "tipped_occupation_codes", to: "employee_tipped_occupations#catalog"
        post "year_end/tipped_occupations", to: "employee_tipped_occupations#bulk_set"
        get "year_end/clients", to: "year_end#clients"
        get "year_end/checklist", to: "year_end#checklist"
        post "year_end/bridge_overlap_decisions", to: "year_end#create_bridge_overlap_decision"
        post "year_end/acknowledgements", to: "year_end#create_acknowledgement"
        get "year_end/box12_classifications", to: "year_end_box12_classifications#index"
        post "year_end/box12_classifications", to: "year_end_box12_classifications#upsert"
        delete "year_end/box12_classifications/:id", to: "year_end_box12_classifications#destroy"
        get "year_end/box12_classifications/csv_preview", to: "year_end_box12_classifications#csv_preview"
        post "year_end/one_off_payees/link", to: "year_end#link_one_off_payee"
        post "year_end/one_off_payees/contractor", to: "year_end#create_one_off_payee_contractor"
        post "year_end/one_off_payees/unlink", to: "year_end#unlink_one_off_payee"
        post "year_end/form_1099_mark_ready", to: "year_end#form_1099_mark_ready"
        get "payroll_filing_records", to: "payroll_filing_records#index"
        post "payroll_filing_records/events", to: "payroll_filing_records#create_event"

        # New payroll parity reports
        get "reports/payroll_summary_by_employee_pdf", to: "reports#payroll_summary_by_employee_pdf"
        get "reports/payroll_summary_by_employee_xlsx", to: "reports#payroll_summary_by_employee_xlsx"
        get "reports/deductions_contributions_pdf", to: "reports#deductions_contributions_pdf"
        get "reports/deductions_contributions_xlsx", to: "reports#deductions_contributions_xlsx"
        get "reports/paycheck_history_pdf", to: "reports#paycheck_history_pdf"
        get "reports/paycheck_history_xlsx", to: "reports#paycheck_history_xlsx"
        get "reports/retirement_plans_pdf", to: "reports#retirement_plans_pdf"
        get "reports/retirement_plans_xlsx", to: "reports#retirement_plans_xlsx"
        get "reports/installment_loans_pdf", to: "reports#installment_loans_pdf"
        get "reports/installment_loans_xlsx", to: "reports#installment_loans_xlsx"
        get "reports/transmittal_preview", to: "reports#transmittal_preview"
        get "reports/saved_documents", to: "reports#saved_documents"
        match "reports/transmittal_log_pdf", to: "reports#transmittal_log_pdf", via: [ :get, :post ]
        match "reports/full_print_package_pdf", to: "reports#full_print_package_pdf", via: [ :get, :post ]
        match "reports/check_signoff_sheet", to: "reports#check_signoff_sheet", via: [ :get, :post ]
        post "reports/check_signoff_pdf", to: "reports#check_signoff_pdf"
        get "reports/check_signoff_preview", to: "reports#check_signoff_preview"

        # Payroll Reminder Config (per-company, singleton)
        get   "payroll_reminder_config",      to: "payroll_reminder_configs#show"
        put   "payroll_reminder_config",      to: "payroll_reminder_configs#update"
        post  "payroll_reminder_config/test", to: "payroll_reminder_configs#test"
        get   "payroll_reminder_config/logs", to: "payroll_reminder_configs#logs"

        # Employee Loans
        resources :employee_loans do
          member do
            post :record_payment
            post :record_addition
            post :mark_paid_off
            post :undo_paid_off
            post :suspend
            post :reactivate
            post :stop
            get :loan_schedule
            post :waive_scheduled_carry
          end
        end

        # Non-Employee Checks
        resource :remittance_recording, only: %i[show create], controller: "remittance_recordings" do
          post :attest
          post :withdraw
        end

        # Saved payees and payment templates (Checks & payments Phase D)
        resources :check_payees, only: %i[index create update] do
          member do
            post :deactivate
            post :reactivate
          end
        end
        resources :check_payment_templates, only: %i[index create update] do
          member do
            post :deactivate
            post :reactivate
            get :prefill
          end
        end

        resources :check_catch_ups, only: [ :index ] do
          collection do
            post :preview
            post :save_preview
            post :execute
          end
          post :reverse, on: :member
        end
        resources :non_employee_checks, except: [ :new, :edit ] do
          collection do
            get :export
            get :next_check_number
            post :batch_pdf
            post :mark_all_printed
          end
          member do
            post :mark_printed
            post :mark_paid
            post :void_check
            get :payroll_matches
            post :supersede_with_payroll_item
            get :check_pdf
            get :voucher_pdf
            get :history
          end
        end
        resource :payroll_liability_center, only: :show, controller: "payroll_liability_center" do
          get :estimates
          get :due_date_context
          post :due_date, action: :update_due_date
        end
        resource :remittance_queue, only: :show, controller: "remittance_queue" do
          get :availability
        end

        # General Transmittals (standalone, non-pay-period delivery packets)
        resources :general_transmittals, except: [ :new, :edit ] do
          collection do
            post :from_pay_period
          end
          member do
            post :preview_pdf
            post :generate_pdf
            post :refresh_from_pay_period
            get "artifacts/:artifact_id", action: :artifact_pdf, as: :artifact_pdf
          end
        end

        # Client profitability (hours from Cornerstone Tax, cost, fees, margin)
        scope "client_profitability", controller: :client_profitability, as: :client_profitability do
          get "/", action: :show
          patch "settings", action: :update_settings
          post "refresh", action: :refresh
          get "imports/:import_id", action: :import_status, as: :import
          get "links", action: :links
          put "client_links/:tax_client_id", action: :link_client, as: :client_link
          delete "client_links/:tax_client_id", action: :unlink_client
          put "staff_links/:tax_user_id", action: :link_staff, as: :staff_link
          delete "staff_links/:tax_user_id", action: :unlink_staff
          get "report", action: :report
          get "export", action: :export
          get "switch_dates", action: :switch_dates
          post "switch_dates", action: :create_switch_date
          post "switch_dates/:id/retire", action: :retire_switch_date, as: :retire_switch_date
        end

        # Invoice Center and bounded accounts receivable
        resources :finance_books, only: [ :index, :create, :update ]
        resources :finance_api_tokens, only: [ :index, :create, :destroy ]
        resource :finance_overview, only: [ :show ]
        resources :invoice_billing_profiles, except: [ :new, :edit ] do
          get :firm_details, on: :collection
          member do
            post :logo, action: :upload_logo
            delete :logo, action: :remove_logo
            post :sample_pdf
          end
        end
        resources :invoice_recipients, except: [ :new, :edit ] do
          collection do
            get :payroll_clients
            post :for_payroll_client
          end
        end
        resources :invoice_recurrences, only: [ :index, :create, :update ]
        resources :invoice_send_schedules, only: [ :index, :create, :update ]
        resources :invoices, except: [ :new, :edit ] do
          collection do
            post :import
            post :save_and_send
            get :save_and_send_state
          end
          member do
            patch :update_status
            post :preview_pdf
            post :generate_pdf
            post :issue
            get :download_artifact
            post :record_delivery
            patch :email, action: :update_email
            patch "deliveries/:delivery_id", action: :correct_delivery, as: :correct_delivery
          end
          resources :payments, controller: :invoice_payments, only: [ :create ] do
            post :reverse, on: :member
          end
          resources :credit_notes, controller: :invoice_credit_notes, only: [ :create ] do
            post :void, on: :member
          end
        end
        resource :invoice_receivables, only: [ :show ] do
          get :statement
        end

        # Organization-owned expense and vendor ledger
        resources :expense_vendors, only: [ :index, :create, :update ]
        resources :expenses, only: [ :index, :show, :create, :update ] do
          collection { get :export }
          member do
            post :void
            post :upload_artifact
            get "artifacts/:artifact_id", action: :download_artifact, as: :artifact
          end
          resources :payments, controller: :expense_payments, only: [ :create ] do
            post :reverse, on: :member
          end
        end
        resources :invoice_chat_sessions, except: [ :new, :edit ] do
          member do
            post :message
            post :confirm
            post :restore
            post :restore_preview
          end
        end

        # Timecard OCR
        resources :timecards, only: [ :index, :show, :create, :update, :destroy ] do
          member do
            patch :review
            patch :reprocess
            post :apply_to_payroll
          end
        end
        resources :punch_entries, only: [ :create, :update ]

        # Employee Wage Rates
        resources :employee_wage_rates, only: [ :index, :create, :update, :destroy ]

        # Pay Stubs
        get "pay_stubs/:id", to: "pay_stubs#show"
        post "pay_stubs/:id/generate", to: "pay_stubs#generate"
        get "pay_stubs/:id/download", to: "pay_stubs#download"
        post "pay_stubs/batch_pdf", to: "pay_stubs#batch_pdf"
        post "pay_stubs/direct_deposit_stubs_pdf", to: "pay_stubs#direct_deposit_stubs_pdf"
        post "pay_stubs/batch_generate", to: "pay_stubs#batch_generate"
        get "pay_stubs/employee/:employee_id", to: "pay_stubs#employee_stubs"

        # Tax Configuration Management
        get "tax_year_readiness", to: "tax_year_readiness#show"
        resources :tax_configs, only: [ :index, :show, :create, :update, :destroy ] do
          member do
            post :activate
            post :verify
            post :replace_withholding
            get :audit_logs
          end
          collection do
            patch ":id/filing_status/:filing_status", to: "tax_configs#update_filing_status"
            patch ":id/brackets/:filing_status", to: "tax_configs#update_brackets"
          end
        end
      end if payroll_routes
    end
  end

  # Defines the root path route ("/")
  # root "posts#index"
end
