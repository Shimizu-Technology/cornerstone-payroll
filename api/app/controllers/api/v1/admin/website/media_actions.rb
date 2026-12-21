# frozen_string_literal: true

module Api::V1::Admin::Website::MediaActions
  def media_index
    return unless (site = require_scoped_site!)

    refs = TenantSiteMediaAsset.usage(site)
    render json: { media: site.media_assets.order(id: :desc).map { |asset| media_json(asset, refs[asset.id]) } }
  end

  def create_media
    return unless (site = require_scoped_site!)

    asset = WebsiteMediaStorage.new.attach!(site: site, file: params[:file], kind: params[:kind],
      metadata: media_params, user: current_user) { |item| audit_media(item, "create") }
    render json: { media: media_json(asset, []) }, status: :created
  rescue WebsiteMediaStorage::Unavailable, R2StorageService::ConfigurationError, R2StorageService::UploadError
    render json: { error: "Media uploads are temporarily unavailable." }, status: :service_unavailable
  rescue WebsiteMediaStorage::Invalid, ActiveRecord::RecordInvalid => error
    render json: { error: error.message }, status: :unprocessable_content
  end

  def update_media
    return unless (site = require_scoped_site!)

    site.with_lock do
      next unless (asset = find_scoped_record!(site.media_assets, params[:id], label: "Media"))

      asset.update!(media_params)
      audit_media(asset, "update")
      render json: { media: media_json(asset, TenantSiteMediaAsset.usage(site)[asset.id]) }
    end
  rescue ActiveRecord::RecordInvalid => error
    render json: { error: error.message }, status: :unprocessable_content
  end

  def destroy_media
    return unless (site = require_scoped_site!)

    site.with_lock do
      next unless (asset = find_scoped_record!(site.media_assets, params[:id], label: "Media"))

      refs = TenantSiteMediaAsset.usage(site)[asset.id]
      if refs.any?
        render json: { error: "Still used by #{refs.uniq.join(', ')}" }, status: :conflict
        next
      end
      asset.destroy!
      audit_media(asset, "delete")
      ActiveRecord.after_all_transactions_commit do
        R2StorageService.new.delete(asset.storage_key)
      rescue StandardError => error
        PayrollTelemetry.log(:warn, "website_media_storage_delete_failed",
          tenant_site_id: asset.tenant_site_id, storage_key: asset.storage_key, error_class: error.class.name)
      end
      head :no_content
    end
  end

  def media_content
    return unless (site = require_scoped_site!)
    return unless (asset = find_scoped_record!(site.media_assets, params[:id], label: "Media"))

    bytes = WebsiteMediaStorage.load(asset.manifest)
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["Cache-Control"] = "private, max-age=300"
    send_data bytes, type: asset.content_type, disposition: "inline"
  rescue WebsiteStaticBundle::Invalid
    head :not_found
  end

  private

  def media_params
    params.permit(:alt_text, :caption).to_h.symbolize_keys
  end

  def audit_media(asset, verb)
    record_website_audit!(event_category: "mutation", action: "tenant_site_media_asset##{verb}",
      record_type: asset.class.name, record_id: asset.id.to_s)
  end

  def media_json(asset, refs)
    asset.slice(:id, :kind, :alt_text, :caption, :content_type, :byte_size, :width, :height, :original_filename)
      .merge(usage_count: refs.size, refs: refs.uniq, preview_url: "#{request.path.split('/media').first}/media/#{asset.id}/content")
  end
end
