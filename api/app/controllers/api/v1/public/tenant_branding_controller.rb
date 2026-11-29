# frozen_string_literal: true

module Api
  module V1
    module Public
      class TenantBrandingController < ActionController::API
        def show
          response.headers["Cache-Control"] = "no-store"

          host = params[:host]
          slug = params[:slug]
          if host.nil? ^ slug.nil?
            branding = TenantSubdomainRegistry.branding_for(host: host, slug: slug, logo_base_url: public_asset_origin)
          end

          return branding_not_found unless branding

          render json: branding
        end

        # An enabled company's uploaded logo, by content fingerprint. The
        # address changes when the logo does, so it can be cached for good.
        # Accepted trade-off for email images: replacing or removing a logo
        # immediately returns 404 for the previous digest and deletes the old
        # R2 objects so removed logos never linger; cold opens of older emails
        # then fall back to the image alt text.
        def logo
          digest, extension = params[:file].to_s.split(".", 2)
          company = TenantSubdomainRegistry.logo_company_for(slug: params[:slug], digest: digest)
          return head :not_found unless company && company.brand_logo_extension == extension

          bytes = TenantLogoStorageService.new.download(company)
          return head :not_found unless bytes

          send_public_image(bytes, company.brand_logo_content_type)
        end

        # A pre-generated PNG icon variant (apple-touch, manifest any/maskable,
        # or favicon) for an enabled company, content-addressed by logo digest
        # (and brand background color for maskable_512).
        def icon
          company, variant = TenantSubdomainRegistry.icon_company_for(slug: params[:slug], file: params[:file])
          return head :not_found unless company && variant

          bytes = TenantLogoStorageService.new.download_variant(company, variant)
          return head :not_found unless bytes

          send_public_image(bytes, "image/png")
        end

        # Per-company W3C Web App Manifest for an enabled employee subdomain.
        # Served same-origin on the employee host via Netlify's /manifest/*
        # 200 proxy rewrite (and Caddy in local-prod). Disabled or unknown
        # subdomains receive an empty 404 with no information leak.
        def manifest
          response.headers["Cache-Control"] = "no-store"

          slug = manifest_slug_param
          host = params[:host]
          base_url = public_asset_origin
          manifest_body = if slug.present? && host.nil?
            TenantSubdomainRegistry.manifest_for(slug: slug, logo_base_url: base_url)
          elsif host.present? && params[:file].nil? && params[:slug].nil?
            TenantSubdomainRegistry.manifest_for(host: host, logo_base_url: base_url)
          end
          return head :not_found unless manifest_body

          response.headers["X-Content-Type-Options"] = "nosniff"
          render json: manifest_body, content_type: "application/manifest+json; charset=utf-8"
        end

        private

        def manifest_slug_param
          if params[:file].present?
            return unless params[:slug].nil?

            file = params[:file].to_s
            file.delete_suffix(".webmanifest") if file.end_with?(".webmanifest")
          else
            params[:slug]
          end
        end

        # Resolves the API origin for public logo/icon URLs from configured
        # environment settings or an explicit allowlist of API hosts — never
        # from arbitrary Host or X-Forwarded-Host headers.
        def public_asset_origin
          EmployeeEmails::Brand.public_asset_origin_for(request)
        end

        def send_public_image(bytes, content_type)
          response.headers["Cache-Control"] = "public, max-age=31536000, immutable"
          response.headers["X-Content-Type-Options"] = "nosniff"
          # Only PNG and WebP are stored; the policy is a second line of defense.
          response.headers["Content-Security-Policy"] = "default-src 'none'; style-src 'unsafe-inline'; sandbox"
          response.headers["Cross-Origin-Resource-Policy"] = "cross-origin"
          send_data bytes, type: content_type, disposition: "inline"
        end

        def branding_not_found
          origin = request.headers["Origin"]
          response.headers["Vary"] = [ response.headers["Vary"], "Origin" ].compact.join(", ")
          if request.get? && TenantSubdomainRegistry.tenant_shaped_origin?(origin)
            response.headers["Access-Control-Allow-Origin"] = origin
          end
          head :not_found
        end
      end
    end
  end
end
