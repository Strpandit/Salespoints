module Api
  # "My Products" for dealers registered as a Distributor: they list and sell their own products.
  #   dealer  : index / show / create / update / destroy / publish / unpublish
  #   buyers  : marketplace (shown under B2B Products > Distributor Products; buying reuses wholesaler_posts#buy)
  #   admin   : admin (list + review), suspend (unpublish with a note), restore
  # A distributor product is a WholesalerPost with kind "distributor". Publishing makes it live immediately;
  # admins moderate afterwards by suspending it with a note.
  class DistributorProductsController < ApplicationController
    rescue_from ActionController::ParameterMissing do |e|
      render json: { error: "Missing required parameter: #{e.param}" }, status: :unprocessable_entity
    end

    before_action :require_distributor!, only: [:index, :create, :update, :destroy, :publish, :unpublish]
    before_action :require_admin_reader!, only: [:admin]
    before_action :require_admin_writer!, only: [:suspend, :restore]
    before_action :set_owned_product, only: [:update, :destroy, :publish, :unpublish]

    INCLUDES = [:media_attachments, { dealer: :dealer_profile }].freeze

    # GET /distributor_products - the distributor's own products
    def index
      scope = base_scope.where(dealer_id: current_dealer.id)
      stats = status_counts(scope)
      # Deleted products only show under the "Deleted" filter.
      scope = params[:status] == "deleted" ? scope.where(approve_status: "deleted") : scope.not_deleted
      scope = scope.where(approve_status: params[:status]) if %w[draft approved suspended].include?(params[:status])
      scope = apply_search(scope)
      scope = apply_sort(scope)
      render_page(scope, stats: stats)
    end

    # GET /distributor_products/marketplace - published products for dealers (B2B Products tab)
    def marketplace
      return render json: { error: "Only dealers can browse distributor products" }, status: :forbidden unless current_dealer

      scope = base_scope.visible_to_marketplace.where.not(dealer_id: current_dealer.id)
      scope = scope.by_pincode(current_dealer.pincode.to_s)
      scope = scope.where("wholesaler_posts.price >= ?", params[:min_price].to_f) if params[:min_price].present?
      scope = scope.where("wholesaler_posts.price <= ?", params[:max_price].to_f) if params[:max_price].present?
      scope = apply_search(scope)
      scope = apply_sort(scope)
      render_page(scope)
    end

    # GET /distributor_products/admin - review queue / all products for admins
    def admin
      scope = current_admin.accessible_wholesale_posts(base_scope)
      scope = scope.where(dealer_id: params[:dealer_id]) if params[:dealer_id].present?
      stats = status_counts(scope)
      scope = if %w[draft approved suspended deleted].include?(params[:status])
                scope.where(approve_status: params[:status])
              else
                scope.not_deleted
              end
      if params[:search].present?
        q = "%#{params[:search].strip}%"
        scope = scope.joins(:dealer).where(
          "wholesaler_posts.title ILIKE :q OR wholesaler_posts.modal_no ILIKE :q OR dealers.dealer_code ILIKE :q OR dealers.first_name ILIKE :q OR dealers.last_name ILIKE :q", q: q
        )
      end
      scope = apply_sort(scope)
      render_page(scope, stats: stats)
    end

    def show
      post = base_scope.find_by_slug_or_id(params[:id])
      return render json: { error: "Not found" }, status: :not_found unless post&.distributor?

      return render json: { error: "Not found" }, status: :not_found if post.deleted? && current_admin.blank?

      owner = current_dealer&.id == post.dealer_id
      unless owner || current_admin.present? || post.visible_to_others?
        return render json: { error: "Product is no longer available" }, status: :forbidden
      end

      render json: { data: payload(post) }
    end

    def create
      attrs = product_params
      return render json: { error: "At least one serviceable pincode is required" }, status: :unprocessable_entity if publishing? && attrs[:pincodes].blank?

      post = current_dealer.wholesaler_posts.new(attrs)
      post.kind = "distributor"
      post.approve_status = "draft"
      post.listing_edit = true

      error = publish_blockers(post) if publishing?
      return render json: { error: error }, status: :unprocessable_entity if error

      post.approve_status = "approved" if publishing?
      post.published_at = Time.current if publishing?

      if post.save
        if post.published? then DistributorProductNotificationService.notify_published!(post)
        else DistributorProductNotificationService.notify_created_draft!(post)
        end
        render json: { data: payload(post), message: post.published? ? "Product published" : "Product saved as draft" }, status: :created
      else
        render json: { error: post.errors.full_messages }, status: :unprocessable_entity
      end
    end

    def update
      attrs = product_params
      if params[:wholesaler_post].key?(:pincodes) && attrs[:pincodes].blank? && @post.published?
        return render json: { error: "A published product needs at least one serviceable pincode" }, status: :unprocessable_entity
      end

      @post.assign_attributes(attrs)
      @post.listing_edit = true
      sync_media!(@post)

      # "Save & Publish" on a draft is one request, so the dealer gets one "published" notification (not
      # "updated" + "published").
      publish_now = publishing? && @post.approve_status == "draft"
      error = publish_blockers(@post) if @post.published? || publish_now
      return render json: { error: error }, status: :unprocessable_entity if error

      if publish_now
        @post.approve_status = "approved"
        @post.published_at = Time.current
      end

      if @post.save
        if publish_now
          DistributorProductNotificationService.notify_published!(@post)
        else
          DistributorProductNotificationService.notify_updated!(@post)
        end
        render json: { data: payload(@post), message: publish_now ? "Product saved and published" : "Product updated" }
      else
        render json: { error: @post.errors.full_messages }, status: :unprocessable_entity
      end
    end

    # "Delete" only sets the status to "deleted": the product is hidden from everyone, can never be published
    # again, and any orders already placed keep pointing at it.
    def destroy
      @post.mark_deleted!
      DistributorProductNotificationService.notify_deleted!(@post)
      render json: { message: "Product deleted" }
    end

    def publish
      return render json: { error: "This product was unpublished by the admin team. Contact support to have it restored." }, status: :unprocessable_entity if @post.approve_status == "suspended"
      return render json: { message: "Product is already published", data: payload(@post) } if @post.published?

      error = publish_blockers(@post)
      return render json: { error: error }, status: :unprocessable_entity if error

      @post.approve_status = "approved"
      @post.published_at = Time.current
      @post.listing_edit = true
      if @post.save
        DistributorProductNotificationService.notify_published!(@post)
        render json: { data: payload(@post), message: "Product published" }
      else
        render json: { error: @post.errors.full_messages }, status: :unprocessable_entity
      end
    end

    def unpublish
      return render json: { error: "Only a published product can be unpublished" }, status: :unprocessable_entity unless @post.published?

      if @post.update(approve_status: "draft")
        DistributorProductNotificationService.notify_unpublished_by_owner!(@post)
        render json: { data: payload(@post), message: "Product unpublished" }
      else
        render json: { error: @post.errors.full_messages }, status: :unprocessable_entity
      end
    end

    # PATCH /distributor_products/:id/suspend { note: "..." } - admin takes a product down
    def suspend
      post = admin_find_post
      return unless post

      note = params[:note].to_s.strip
      return render json: { error: "A note explaining why the product is being unpublished is required" }, status: :unprocessable_entity if note.length < 5
      return render json: { error: "Product is already suspended" }, status: :unprocessable_entity if post.approve_status == "suspended"

      post.update!(approve_status: "suspended", rejection_reason: note, reviewed_at: Time.current, reviewed_by_admin: current_admin)
      DistributorProductNotificationService.notify_suspended!(post, current_admin)
      ActivityLogger.log_admin(actor: current_admin, action: "distributor_product_suspended", target: post,
                               description: "Unpublished distributor product '#{post.title}'. Note: #{note}", request: request)
      render json: { data: payload(post), message: "Product unpublished and the dealer has been notified" }
    end

    # PATCH /distributor_products/:id/restore - admin lifts a suspension (product returns to draft)
    def restore
      post = admin_find_post
      return unless post
      return render json: { error: "Product is not suspended" }, status: :unprocessable_entity unless post.approve_status == "suspended"

      post.update!(approve_status: "draft", rejection_reason: nil, reviewed_at: Time.current, reviewed_by_admin: current_admin)
      DistributorProductNotificationService.notify_restored!(post, current_admin)
      ActivityLogger.log_admin(actor: current_admin, action: "distributor_product_restored", target: post,
                               description: "Restored distributor product '#{post.title}'", request: request)
      render json: { data: payload(post), message: "Product restored to draft and the dealer has been notified" }
    end

    private

    def base_scope
      WholesalerPost.distributor_products.includes(*INCLUDES)
    end

    def publishing?
      ActiveModel::Type::Boolean.new.cast(params[:publish])
    end

    def require_distributor!
      return render json: { error: "Only dealers can manage products" }, status: :forbidden unless current_dealer
      return if current_dealer.distributor?

      render json: { error: "My Products is available only for dealers registered as a Distributor" }, status: :forbidden
    end

    def require_admin_reader!
      return render json: { error: "Admin only" }, status: :forbidden unless current_admin.present?
      return if current_admin.can_access?(:wholesaler_posts, :read)

      render json: { error: "Access denied" }, status: :forbidden
    end

    def require_admin_writer!
      return render json: { error: "Admin only" }, status: :forbidden unless current_admin.present?
      return if current_admin.can_access?(:wholesaler_posts, :write)

      render json: { error: "Access denied" }, status: :forbidden
    end

    def set_owned_product
      @post = WholesalerPost.distributor_products.not_deleted.find_by(id: params[:id])
      return render json: { error: "Product not found" }, status: :not_found unless @post
      return render json: { error: "You can manage only your own products" }, status: :forbidden unless @post.dealer_id == current_dealer.id
    end

    def admin_find_post
      post = current_admin.accessible_wholesale_posts(WholesalerPost.distributor_products.not_deleted).find_by(id: params[:id])
      render json: { error: "Product not found or access denied" }, status: :not_found unless post
      post
    end

    # Rules a product must meet to be live (shown to other dealers).
    def publish_blockers(post)
      return "Add at least one product image before publishing" unless post.media.attached? || post.media_attachments.any?
      return "Stock must be at least 1 to publish" unless post.stock_quantity.to_i.positive?
      return "Add at least one serviceable pincode before publishing" if post.pincodes.blank?
      return "Price must be greater than 0" unless post.price.to_f.positive?

      nil
    end

    # existing_media_ids is the "keep" list: images not listed are removed (only when the client sends it).
    def sync_media!(post)
      raw = params.dig(:wholesaler_post, :existing_media_ids)
      return if raw.nil?

      keep = Array(raw).map(&:to_s)
      post.media_attachments.each { |att| att.purge_later unless keep.include?(att.id.to_s) }
    end

    def product_params
      permitted = params.require(:wholesaler_post).permit(
        :title, :body, :price, :stock_quantity, :min_order_quantity, :modal_no, :hsn_code, :gst_enabled,
        :ad_hoc_color, :mf_year, media: [], pincodes: []
      )
      permitted[:pincodes] = permitted[:pincodes].map { |p| p.to_s.strip }.reject(&:blank?) if permitted.key?(:pincodes)
      permitted
    end

    def apply_search(scope)
      return scope if params[:search].blank?

      q = "%#{params[:search].strip}%"
      scope.where("wholesaler_posts.title ILIKE :q OR wholesaler_posts.body ILIKE :q OR wholesaler_posts.modal_no ILIKE :q", q: q)
    end

    def apply_sort(scope)
      case params[:sort_by]
      when "price_asc" then scope.reorder("wholesaler_posts.price ASC")
      when "price_desc" then scope.reorder("wholesaler_posts.price DESC")
      when "oldest" then scope.reorder("wholesaler_posts.created_at ASC")
      else scope.reorder("wholesaler_posts.created_at DESC")
      end
    end

    def status_counts(scope)
      counts = scope.reorder(nil).group(:approve_status).count
      { all: counts.except("deleted").values.sum, approved: counts["approved"].to_i, draft: counts["draft"].to_i, suspended: counts["suspended"].to_i, deleted: counts["deleted"].to_i }
    end

    def render_page(scope, stats: nil)
      per_page = (params[:per_page] || 20).to_i.clamp(1, 100)
      page = scope.page(params[:page]).per(per_page)
      render json: {
        data: page.map { |post| payload(post) },
        meta: {
          current_page: page.current_page, next_page: page.next_page, prev_page: page.prev_page,
          total_pages: page.total_pages, total_count: page.total_count, stats: stats
        }.compact
      }
    end

    def payload(post)
      dealer = post.dealer
      is_admin = current_admin.present?
      is_owner = current_dealer.present? && post.dealer_id == current_dealer.id
      host = request.base_url
      {
        id: post.id,
        slug: post.slug,
        kind: post.kind,
        title: post.title,
        body: post.body,
        price: post.price,
        stock_quantity: post.stock_quantity,
        min_order_quantity: post.min_order_quantity,
        effective_min_order_quantity: post.effective_min_order_quantity,
        modal_no: post.modal_no,
        hsn_code: post.effective_hsn_code,
        gst_enabled: post.gst_enabled,
        ad_hoc_color: post.ad_hoc_color,
        mf_year: post.mf_year,
        pincodes: post.pincodes,
        approve_status: post.approve_status,
        is_published: post.published?,
        is_suspended: post.approve_status == "suspended",
        suspension_note: (is_admin || is_owner) && post.approve_status == "suspended" ? post.rejection_reason : nil,
        published_at: post.published_at,
        reviewed_at: post.reviewed_at,
        is_owner: is_owner,
        dealer_id: (is_admin || is_owner) ? post.dealer_id : nil,
        dealer_name: is_admin ? admin_dealer_label(dealer) : WholesalerPostsController::PLATFORM_SELLER_NAME,
        dealer: is_admin && dealer ? {
          id: dealer.id, dealer_code: dealer.dealer_code, full_name: dealer.full_name, email: dealer.email,
          business_name: dealer.dealer_profile&.business_name, gst_number: dealer.dealer_profile&.gst_number
        } : nil,
        media: post.display_media_attachments.map { |file| BlobUrlHelper.attachment_payload(file, host: host) }.compact,
        created_at: post.created_at,
        updated_at: post.updated_at
      }
    end

    def admin_dealer_label(dealer)
      return "Dealer" unless dealer
      return "#{dealer.dealer_profile.business_name} (#{dealer.dealer_code})" if dealer.dealer_profile&.business_name.present?

      "Dealer Code: #{dealer.dealer_code}"
    end
  end
end
