# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Books
        class ExportsController < BaseController
          def index
            render json: ::Books::Exports.index(
              user: current_user,
              company: current_company,
              before_batch_id: params[:before_batch_id]
            )
          end

          def update_settings
            render json: ::Books::Exports.update_edition!(user: current_user, company: current_company, edition: params[:edition])
          end

          def create
            download = ::Books::Exports.export!(
              user: current_user,
              company: current_company,
              edition: params[:edition],
              signed_entry_ids: params[:signed_entry_ids],
              confirmed_repeat_entry_ids: params[:confirmed_repeat_entry_ids],
              retry_batch_id: params[:retry_batch_id]
            )
            response.set_header("X-Books-Export-Batch-Id", download.batch.id.to_s)
            response.set_header("X-Books-Export-Fingerprint", download.result.file_fingerprint)
            response.set_header("X-Books-Export-File-Count", download.result.files.size.to_s)
            send_data download.result.bytes, filename: download.result.filename, type: download.result.content_type, disposition: "attachment"
          end

          def update_import_status
            permitted = Array(params[:entries]).map do |entry|
              entry.respond_to?(:permit) ? entry.permit(:signed_entry_id, :status, :note).to_h : entry
            end
            render json: ::Books::Exports.update_import_status!(
              user: current_user,
              company: current_company,
              batch_id: params[:id],
              entries: permitted,
              mark_waiting_imported: ActiveModel::Type::Boolean.new.cast(params[:mark_waiting_imported]) == true,
              change_refused: ActiveModel::Type::Boolean.new.cast(params[:change_refused]) == true
            )
          end
        end
      end
    end
  end
end
