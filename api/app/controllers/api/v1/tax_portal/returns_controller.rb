# frozen_string_literal: true

module Api
  module V1
    module TaxPortal
      # The acting client's published Tax returns (#984), with a progress
      # stepper over the organization's active stages and action items from
      # the current stage's portal_action_kind. A return that isn't published
      # (portal_visible false), or belongs to another client, is the same
      # uniform 404 as one that doesn't exist; the tax_portal_select policy
      # hides it in SQL too. A person the client shared with sees only the returns
      # their consent covers (TaxPortal::VisibleReturns).
      #
      # bill is the fee staff chose to show (TaxPortal::BillPresenter), or nil.
      class ReturnsController < BaseController
        # GET /api/v1/tax_portal/returns
        def index
          returns = published_returns.ordered.to_a
          tax_audit("read", resource_type: "TaxReturn", metadata: { result_count: returns.size })
          presented = presenter(returns)
          bills = bill_presenter(returns)
          render json: { returns: returns.map { |tax_return| presented.summary(tax_return).merge(bill: bills.bill(tax_return)) } }
        end

        # GET /api/v1/tax_portal/returns/:id
        def show
          id = portal_record_id(params[:id])
          tax_return = id && published_returns.find_by(id: id)
          unless tax_return
            return render_tax_denied(:not_found, event_category: "read", resource_type: "TaxReturn",
              reason: "Tax return not found or not published")
          end

          tax_audit("read", resource: tax_return)
          render json: { return: presenter([ tax_return ]).summary(tax_return)
            .merge(bill: bill_presenter([ tax_return ]).bill(tax_return)) }
        end

        private

        def published_returns
          ::TaxPortal::VisibleReturns.for(current_portal_link)
        end

        def presenter(returns)
          ::TaxPortal::ReturnPresenter.new(organization_id: current_portal_link.organization_id, returns: returns,
            can_upload: !::TaxPortal::LinkPermissions.view_only?(current_portal_link))
        end

        # An archived client has no row here (tax_clients' portal policy), so
        # no bill.
        def bill_presenter(returns)
          tax_client = TaxClient.find_by(id: current_portal_link.tax_client_id, archived_at: nil, system_kind: nil,
            organization_id: current_portal_link.organization_id)
          ::TaxPortal::BillPresenter.new(link: current_portal_link, tax_client: tax_client, returns: returns)
        end
      end
    end
  end
end
