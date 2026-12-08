# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # A tax client's contacts (#971), for every Tax staff role. Making one
      # contact primary clears the client's previous primary in the same
      # transaction; idx_tax_client_contacts_one_primary backs it in SQL.
      class ClientContactsController < ClientRecordsController
        PERMITTED = %i[first_name last_name email phone is_primary].freeze

        before_action :set_contact, only: %i[update destroy]

        # GET /api/v1/tax_practice/clients/:client_id/contacts
        def index
          contacts = @client.contacts.ordered.to_a
          tax_audit("read", metadata: { result_count: contacts.size })
          render json: { contacts: contacts.map { |contact| TaxClientPayload.contact(contact) } }
        end

        # POST /api/v1/tax_practice/clients/:client_id/contacts
        def create
          contact = @client.contacts.new(contact_params.merge(organization: tax_organization))
          save_contact!(contact)
          render json: { contact: TaxClientPayload.contact(contact) }, status: :created
        rescue ActiveRecord::RecordInvalid
          render_tax_invalid(contact)
        end

        # PATCH /api/v1/tax_practice/clients/:client_id/contacts/:id
        def update
          @contact.assign_attributes(contact_params)
          save_contact!(@contact)
          render json: { contact: TaxClientPayload.contact(@contact) }
        rescue ActiveRecord::RecordInvalid
          render_tax_invalid(@contact)
        end

        # DELETE /api/v1/tax_practice/clients/:client_id/contacts/:id
        def destroy
          TaxClientContact.transaction do
            @contact.destroy!
            record_mutation!(@contact, %w[deleted])
          end
          head :no_content
        end

        private

        def set_contact
          @contact = find_client_record!(TaxClientContact, params[:id])
        end

        # role is a contact's free-text relationship (spouse, bookkeeper),
        # never an access role; it's assigned on its own so mass assignment
        # never carries a "role" key. A non-string value clears it.
        def contact_params
          input = params.require(:contact)
          attributes = input.permit(*PERMITTED)
          attributes[:role] = input[:role].is_a?(String) ? input[:role] : nil if input.key?(:role)
          attributes
        end

        def save_contact!(contact)
          TaxClientContact.transaction do
            @client.lock!
            if contact.is_primary
              @client.contacts.where(is_primary: true).where.not(id: contact.id)
                .update_all(is_primary: false, updated_at: Time.current)
            end
            contact.save!
            record_mutation!(contact, contact.saved_changes.keys)
          end
        end
      end
    end
  end
end
