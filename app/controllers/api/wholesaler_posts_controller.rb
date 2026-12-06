module Api
  class WholesalerPostsController < ApplicationController
    rescue_from ActionController::ParameterMissing do |e|
      render json: { error: "Missing required parameter: #{e.param}" }, status: :unprocessable_entity
    end

    before_action :require_admin!, only: [:pending, :approve, :reject]

    def index
      stats_scope = nil
      admin_scope = nil
      posts = WholesalerPost.includes(
        :media_attachments,
        dealer: :dealer_profile,
        dealer_product: [
          { product: { media_attachments: :blob } },
          { product_variant: { product: { media_attachments: :blob } } }
        ]
      ).order(Arel.sql("COALESCE(rating, 0) DESC"), created_at: :desc)

      if current_dealer.present?
        dealer_pincode = current_dealer.pincode
        posts = posts.where(
          "dealer_id = :dealer_id OR (approve_status = :approved AND #{WholesalerPost::LIVE_UNTIL_SQL} > :now AND :dealer_pincode = ANY(pincodes))",
          dealer_id: current_dealer.id,
          approved: "approved",
          now: Time.current,
          dealer_pincode: dealer_pincode
        )
        stats_scope = posts
        # Optional feed tab: "mine" = my own posts, "others" = everyone else's (old clients send nothing).
        case params[:feed]
        when "mine" then posts = posts.where(dealer_id: current_dealer.id)
        when "others" then posts = posts.where.not(dealer_id: current_dealer.id)
        end
      elsif current_admin.present?
        if params[:dealer_id].present?
          unless current_admin.can_access?(:dealers, :read)
            return render json: { error: "Access denied" }, status: :forbidden
          end

          target_dealer = current_admin.accessible_dealers(Dealer.all).find_by(id: params[:dealer_id])
          return render json: { error: "Dealer not found or access denied" }, status: :forbidden unless target_dealer

          posts = posts.where(dealer_id: target_dealer.id)
        else
          posts = current_admin.accessible_wholesale_posts(posts)
        end
        admin_scope = posts
        posts = apply_admin_status_filter(posts, params[:status])
        posts = apply_admin_status_filter(posts, params[:approve_status])
      else
        posts = posts.where(approve_status: "approved").visible_to_marketplace
      end

      if params[:min_rating].present? && params[:min_rating] != "all"
        posts = posts.where("wholesaler_posts.rating >= ?", params[:min_rating].to_f)
      end

      if params[:min_price].present?
        posts = posts.where("wholesaler_posts.price >= ?", params[:min_price].to_f)
      end

      if params[:max_price].present?
        posts = posts.where("wholesaler_posts.price <= ?", params[:max_price].to_f)
      end

      if params[:search].present?
        q = "%#{params[:search].strip}%"
        if current_admin.present?
          posts = posts.joins(:dealer).where(
            "wholesaler_posts.title ILIKE :q OR wholesaler_posts.body ILIKE :q OR dealers.dealer_code ILIKE :q OR dealers.first_name ILIKE :q OR dealers.last_name ILIKE :q",
            q: q
          )
        else
          posts = posts.where(
            "wholesaler_posts.title ILIKE :q OR wholesaler_posts.body ILIKE :q OR wholesaler_posts.modal_no ILIKE :q",
            q: q
          )
        end
      end

      if params[:pincode].present?
        posts = posts.where("? = ANY(pincodes)", params[:pincode])
      end

      case params[:sort_by]
      when "oldest"
        posts = posts.order("wholesaler_posts.created_at ASC")
      when "price_asc"
        posts = posts.order("wholesaler_posts.price ASC")
      when "price_desc"
        posts = posts.order("wholesaler_posts.price DESC")
      when "rating_desc"
        posts = posts.order("wholesaler_posts.rating DESC")
      else
        posts = posts.order("wholesaler_posts.created_at DESC")
      end

      per_page = (params[:per_page] || 20).to_i.clamp(1, 100)
      paginated = posts.page(params[:page]).per(per_page)

      current_ratings = {}
      if current_dealer.present? && paginated.any?
        current_ratings = WholesalerPostRating
          .where(dealer_id: current_dealer.id, wholesaler_post_id: paginated.map(&:id))
          .pluck(:wholesaler_post_id, :rating)
          .to_h
      end

      render json: {
        data: paginated.map { |post| post_payload(post, current_ratings[post.id]) },
        meta: {
          current_page: paginated.current_page,
          next_page: paginated.next_page,
          prev_page: paginated.prev_page,
          total_pages: paginated.total_pages,
          total_count: paginated.total_count,
          stats: feed_stats(stats_scope, admin_scope)
        }.compact
      }, status: :ok
    end

    def show
      post = WholesalerPost.includes(
        :media_attachments,
        dealer: :dealer_profile,
        dealer_product: [
          { product: { media_attachments: :blob } },
          { product_variant: { product: { media_attachments: :blob } } }
        ]
      ).find_by_slug_or_id(params[:id])
      return render json: { error: "Not found" }, status: :not_found unless post

      unless post.visible_to_others? || current_dealer&.id == post.dealer_id || current_admin.present?
        return render json: { error: "Post is no longer visible" }, status: :forbidden
      end

      my_rating = current_dealer&.wholesaler_post_ratings&.find_by(wholesaler_post_id: post.id)&.rating
      render json: { data: post_payload(post, my_rating) }, status: :ok
    end

    def create
      return render json: { error: "Only dealers can create posts" }, status: :forbidden unless current_dealer

      if params[:wholesaler_post][:pincodes].blank?
        return render json: { error: "At least one pincode required" }, status: :unprocessable_entity
      end

      post = current_dealer.wholesaler_posts.new(wholesaler_post_params)
      post.approve_status = "pending"
      post.listing_edit = true

      return render json: { error: "Invalid dealer product selection" }, status: :unprocessable_entity if invalid_dealer_product?(post.dealer_product_id)

      if post.save
        WholesalerPostNotificationService.notify_created!(post)
        render json: { data: post_payload(post), message: "Post submitted for admin review" }, status: :created
      else
        render json: { error: post.errors.full_messages }, status: :unprocessable_entity
      end
    end

    def pending
      scope = WholesalerPost.includes(
        :media_attachments,
        dealer: :dealer_profile,
        dealer_product: [
          { product: { media_attachments: :blob } },
          { product_variant: { product: { media_attachments: :blob } } }
        ]
      )
      if params[:status].present? && params[:status] != "all"
        scope = scope.where(approve_status: params[:status])
      end
      if params[:approve_status].present? && params[:approve_status] != "all"
        scope = scope.where(approve_status: params[:approve_status])
      end

      scope = current_admin.accessible_wholesale_posts(scope)

      if params[:min_rating].present? && params[:min_rating] != "all"
        scope = scope.where("wholesaler_posts.rating >= ?", params[:min_rating].to_f)
      end

      if params[:min_price].present?
        scope = scope.where("wholesaler_posts.price >= ?", params[:min_price].to_f)
      end

      if params[:max_price].present?
        scope = scope.where("wholesaler_posts.price <= ?", params[:max_price].to_f)
      end

      if params[:search].present?
        q = "%#{params[:search].strip}%"
        scope = scope.joins(:dealer).where(
          "wholesaler_posts.title ILIKE :q OR wholesaler_posts.body ILIKE :q OR dealers.dealer_code ILIKE :q OR dealers.first_name ILIKE :q OR dealers.last_name ILIKE :q",
          q: q
        )
      end

      if params[:pincode].present?
        scope = scope.where("? = ANY(pincodes)", params[:pincode])
      end

      case params[:sort_by]
      when "oldest"
        scope = scope.order("wholesaler_posts.created_at ASC")
      when "price_asc"
        scope = scope.order("wholesaler_posts.price ASC")
      when "price_desc"
        scope = scope.order("wholesaler_posts.price DESC")
      when "rating_desc"
        scope = scope.order("wholesaler_posts.rating DESC")
      else
        scope = scope.order("wholesaler_posts.created_at DESC")
      end

      paginated = scope.page(params[:page]).per(params[:per_page] || 15)

      render json: {
        data: paginated.map { |post| post_payload(post) },
        meta: {
          current_page: paginated.current_page,
          next_page: paginated.next_page,
          prev_page: paginated.prev_page,
          total_pages: paginated.total_pages,
          total_count: paginated.total_count
        }
      }
    end

    def approve
      unless current_admin.can_access?(:wholesaler_posts, :write)
        return render json: { error: "Access denied" }, status: :forbidden
      end

      post = WholesalerPost.find_by(id: params[:id])
      return render json: { error: "Not found" }, status: :not_found unless post

      post.update!(
        approve_status: "approved",
        reviewed_at: Time.current,
        rejection_reason: nil,
        reviewed_by_admin: current_admin
      )

      notify_dealers_on_approval(post)
      WholesalerPostNotificationService.notify_approved!(post)
      ActivityLogger.log_admin(actor: current_admin, action: "wholesaler_post_approved", target: post, description: "Approved wholesale post '#{post.title}'", request: request)

      render json: { message: "Post approved", data: post_payload(post) }
    end

    def reject
      unless current_admin.can_access?(:wholesaler_posts, :write)
        return render json: { error: "Access denied" }, status: :forbidden
      end

      post = WholesalerPost.find_by(id: params[:id])
      return render json: { error: "Not found" }, status: :not_found unless post

      post.update!(
        approve_status: "rejected",
        rejection_reason: params[:rejection_reason],
        reviewed_at: Time.current,
        reviewed_by_admin: current_admin
      )

      WholesalerPostNotificationService.notify_rejected!(post)
      ActivityLogger.log_admin(actor: current_admin, action: "wholesaler_post_rejected", target: post, description: "Rejected wholesale post '#{post.title}'. Reason: #{params[:rejection_reason]}", request: request)

      render json: { message: "Post rejected", data: post_payload(post) }
    end

    def update
      unless params[:wholesaler_post].is_a?(ActionController::Parameters)
        return render json: { error: "Missing required parameter: wholesaler_post" }, status: :unprocessable_entity
      end

      if current_admin.present?
        return admin_update_post
      end

      return render json: { error: "Only dealers can edit posts" }, status: :forbidden unless current_dealer

      post = WholesalerPost.find_by(id: params[:id])
      return render json: { error: "Post not found" }, status: :not_found unless post
      return render json: { error: "You can edit only your own post" }, status: :forbidden unless post.dealer_id == current_dealer.id
      return render json: { error: "Invalid dealer product selection" }, status: :unprocessable_entity if invalid_dealer_product?(wholesaler_post_params[:dealer_product_id])

      if params[:wholesaler_post].key?(:pincodes) && params[:wholesaler_post][:pincodes].blank?
        return render json: { error: "At least one pincode required" }, status: :unprocessable_entity
      end

      was_expired = post.is_expired?
      post.assign_attributes(wholesaler_post_params)
      post.listing_edit = true
      if was_expired
        post.reuploaded_at = Time.current
        post.approve_status = "pending"
        post.reviewed_at = nil
        post.reviewed_by_admin = nil
        post.rejection_reason = nil
      elsif post.changed?
        post.approve_status = "pending"
        post.reviewed_at = nil
        post.reviewed_by_admin = nil
        post.rejection_reason = nil
      end

      if post.save
        WholesalerPostNotificationService.notify_created!(post) if was_expired || post.approve_status == "pending"
        render json: { data: post_payload(post, current_dealer_rating_for(post)), message: was_expired ? "Post updated and submitted for review" : "Post updated and sent for review" }, status: :ok
      else
        render json: { error: post.errors.full_messages }, status: :unprocessable_entity
      end
    end

    def destroy
      return render json: { error: "Only dealers can delete posts" }, status: :forbidden unless current_dealer

      post = WholesalerPost.find_by(id: params[:id])
      return render json: { error: "Post not found" }, status: :not_found unless post
      return render json: { error: "You can delete only your own post" }, status: :forbidden unless post.dealer_id == current_dealer.id

      post.destroy
      render json: { message: "Post deleted" }, status: :ok
    end

    def reupload
      return render json: { error: "Only dealers can re-upload posts" }, status: :forbidden unless current_dealer

      post = WholesalerPost.find_by(id: params[:id])
      return render json: { error: "Post not found" }, status: :not_found unless post
      return render json: { error: "You can re-upload only your own post" }, status: :forbidden unless post.dealer_id == current_dealer.id

      unless post.can_reupload?
        return render json: { error: "This post cannot be re-uploaded. Only expired approved posts can be re-uploaded." }, status: :unprocessable_entity
      end

      if params[:live_days].present? && !LiveDuration::OPTIONS.include?(params[:live_days].to_i)
        return render json: { error: "Live duration must be one of #{LiveDuration::OPTIONS.join(', ')} days" }, status: :unprocessable_entity
      end

      if post.reupload!(new_live_days: params[:live_days])
        render json: { 
          data: post_payload(post), 
          message: "Post re-uploaded successfully. Waiting for admin approval." 
        }, status: :ok
      else
        render json: { error: post.errors.full_messages }, status: :unprocessable_entity
      end
    end

    def buy
      return render json: { error: "Only dealers can buy" }, status: :forbidden unless current_dealer

      post = WholesalerPost.find_by(id: params[:id])
      return render json: { error: "Post not found" }, status: :not_found unless post
      return render json: { error: "Post is no longer visible" }, status: :unprocessable_entity unless post.visible_to_others?

      if post.dealer_id == current_dealer.id
        return render json: { error: "Cannot buy your own products" }, status: :unprocessable_entity
      end

      seller = post.dealer
      return render json: { error: "Seller dealer is unavailable" }, status: :unprocessable_entity unless seller&.status == "active"

      buyer_latitude = params[:latitude].presence&.to_f
      buyer_longitude = params[:longitude].presence&.to_f
      
      if buyer_latitude.blank? || buyer_longitude.blank?
        location = current_dealer.dealer_location
        if location&.latitude.present? && location.longitude.present?
          buyer_latitude = location.latitude.to_f
          buyer_longitude = location.longitude.to_f
        else
          return render json: { error: "Location is required for buy now" }, status: :unprocessable_entity
        end
      end

      buyer_pincode = params[:pincode].presence
      if buyer_pincode.blank?
        buyer_pincode = current_dealer.pincode
        if buyer_pincode.blank?
          return render json: { error: "Pincode is required for buy now" }, status: :unprocessable_entity
        end
      end
      
      unless post.pincodes.include?(buyer_pincode.to_s)
        return render json: { error: "This product is not available for your pincode" }, status: :unprocessable_entity
      end

      min_qty = post.effective_min_order_quantity
      qty = params[:quantity].to_i.positive? ? params[:quantity].to_i : min_qty

      if qty < min_qty
        return render json: { error: "Minimum order quantity for this post is #{min_qty} units" }, status: :unprocessable_entity
      end

      requested_radius = params[:radius_km].presence&.to_f
      if requested_radius.blank? || requested_radius <= 0
        requested_radius = current_dealer.dealer_location&.service_radius_km.to_f
        requested_radius = 5.0 if requested_radius <= 0
      end
      
      if post.stock_quantity < qty
        return render json: { error: "Insufficient stock available" }, status: :unprocessable_entity
      end

      begin
        order = B2bWholesalerDirectOrderService.new(
          buyer: current_dealer,
          seller: seller,
          wholesaler_post: post,
          quantity: qty,
          latitude: buyer_latitude,
          longitude: buyer_longitude,
          requested_radius_km: requested_radius,
          payment_method: nil,
          payment_status: "pending"
        ).call

        render json: {
          data: B2bOrderSerializer.render(order, base_url: request.base_url),
          message: "Order request created successfully."
        }, status: :created
        
      rescue StandardError => e
        render_error(e)
      end
    end

    def rate
      return render json: { error: "Only dealers can rate" }, status: :forbidden unless current_dealer

      post = WholesalerPost.find_by(id: params[:id])
      return render json: { error: "Post not found" }, status: :not_found unless post
      return render json: { error: "Post is no longer visible" }, status: :unprocessable_entity unless post.visible_to_others?
      return render json: { error: "Cannot rate your own post" }, status: :unprocessable_entity if post.dealer_id == current_dealer.id

      rating_value = params[:rating].to_f
      return render json: { error: "Rating must be between 1 and 5" }, status: :unprocessable_entity unless rating_value.between?(1, 5)

      dealer_rating = post.wholesaler_post_ratings.find_or_initialize_by(dealer_id: current_dealer.id)
      dealer_rating.rating = rating_value
      dealer_rating.save!

      post.update!(
        rating: post.wholesaler_post_ratings.average(:rating).to_f.round(2),
        rating_count: post.wholesaler_post_ratings.count
      )

      render json: { data: post_payload(post, dealer_rating.rating), message: "Rating submitted" }, status: :ok
    end

    private

    # "expired" isn't an approve_status; it means the live window has closed.
    def apply_admin_status_filter(scope, status)
      return scope if status.blank? || status == "all"
      return scope.live_window_closed if status == "expired"

      scope.where(approve_status: status)
    end

    # Header numbers for the whole feed (not just the current page).
    def feed_stats(dealer_scope, admin_scope)
      if dealer_scope
        base = WholesalerPost.where(id: dealer_scope.except(:order, :includes, :preload, :eager_load).reselect(:id))
        {
          total: base.count,
          mine: base.where(dealer_id: current_dealer.id).count,
          others: base.where.not(dealer_id: current_dealer.id).count,
          linked: base.where.not(dealer_product_id: nil).count,
          average_rating: base.average(:rating).to_f.round(1)
        }
      elsif admin_scope
        base = WholesalerPost.where(id: admin_scope.except(:order, :includes, :preload, :eager_load).reselect(:id))
        {
          all: base.count,
          pending: base.where(approve_status: "pending").count,
          approved: base.where(approve_status: "approved").count,
          rejected: base.where(approve_status: "rejected").count,
          expired: base.live_window_closed.count
        }
      end
    end

    def require_admin!
      return if current_user_type == "AdminUser"

      render json: { error: "Admin only" }, status: :forbidden
    end

    def admin_update_post
      unless current_admin.can_access?(:wholesaler_posts, :write)
        return render json: { error: "Access denied" }, status: :forbidden
      end

      post = WholesalerPost.find_by(id: params[:id])
      return render json: { error: "Post not found" }, status: :not_found unless post

      unless admin_can_access_post?(post)
        return render json: { error: "Access denied for this post" }, status: :forbidden
      end

      if params[:wholesaler_post].key?(:pincodes) && params[:wholesaler_post][:pincodes].blank?
        return render json: { error: "At least one pincode required" }, status: :unprocessable_entity
      end

      post.assign_attributes(admin_wholesaler_post_params)
      post.listing_edit = true
      post.reviewed_by_admin = current_admin
      post.reviewed_at = Time.current

      if post.save
        render json: { data: post_payload(post), message: "Post updated successfully" }, status: :ok
      else
        render json: { error: post.errors.full_messages }, status: :unprocessable_entity
      end
    end

    def admin_can_access_post?(post)
      return true if current_admin.super_admin?

      scope = current_admin.accessible_wholesale_posts(WholesalerPost.where(id: post.id))
      scope.exists?
    end

    def admin_wholesaler_post_params
      params.require(:wholesaler_post).permit(:title, :body, :price, :stock_quantity, :min_order_quantity, :live_days, :modal_no, :hsn_code, :ad_hoc_color, :mf_year, pincodes: [])
    end

    def wholesaler_post_params
      params.require(:wholesaler_post).permit(:title, :body, :price, :stock_quantity, :min_order_quantity, :live_days, :modal_no, :hsn_code, :dealer_product_id, :ad_hoc_color, :mf_year, media: [], pincodes: [])
    end

    def invalid_dealer_product?(dealer_product_id)
      return false if dealer_product_id.blank?

      current_dealer.dealer_products.for_b2b.find_by(id: dealer_product_id).blank?
    end

    def current_dealer_rating_for(post)
      return nil unless current_dealer

      current_dealer.wholesaler_post_ratings.find_by(wholesaler_post_id: post.id)&.rating
    end

    PLATFORM_SELLER_NAME = "Salespoints India".freeze

    def post_payload(post, current_user_rating = nil)
      dealer = post.dealer
      is_admin = current_admin.present?
      is_owner = current_dealer.present? && post.dealer_id == current_dealer.id

      {
        id: post.id,
        slug: post.slug,
        title: post.title,
        body: post.body,
        price: post.price,
        stock_quantity: post.stock_quantity,
        min_order_quantity: post.min_order_quantity,
        effective_min_order_quantity: post.effective_min_order_quantity,
        live_days: post.live_days,
        live_duration_label: post.live_duration_label,
        modal_no: post.modal_no,
        hsn_code: post.effective_hsn_code,
        ad_hoc_color: post.ad_hoc_color,
        mf_year: post.mf_year,
        rating: post.rating.to_f,
        rating_count: post.rating_count.to_i,
        current_user_rating: current_user_rating&.to_f,
        pincodes: post.pincodes,
        approve_status: post.approve_status,
        rejection_reason: post.rejection_reason,
        reviewed_at: post.reviewed_at,
        visible_until: post.visible_until,
        is_expired: post.is_expired?,
        is_owner: is_owner,
        can_reupload: post.can_reupload?,
        dealer_id: (is_admin || is_owner) ? post.dealer_id : nil,
        dealer_product_id: post.dealer_product_id,
        dealer_name: is_admin ? dealer_display_name(dealer) : PLATFORM_SELLER_NAME,
        dealer: dealer && (if is_admin
          {
            id: dealer.id,
            dealer_code: dealer.dealer_code,
            full_name: dealer.full_name,
            email: dealer.email,
            business_name: dealer.dealer_profile&.business_name,
            store_image: dealer.dealer_profile&.store_image&.attached? ?
              dealer.dealer_profile.store_image.map { |file| attachment_payload(file) } :
              []
          }
        else
          # Restrict dealer identity and dealer_code on non-admin bulk deal responses.
          {
            id: is_owner ? dealer.id : nil,
            dealer_code: PLATFORM_SELLER_NAME,
            full_name: nil,
            email: is_owner ? dealer.email : nil,
            business_name: nil,
            store_image: []
          }
        end),
        distance_km: post.respond_to?(:distance_km) ? post.distance_km : nil,
        media: post.display_media_attachments.map { |file| attachment_payload(file) }.compact,
        created_at: post.created_at,
        reuploaded_at: post.reuploaded_at
      }
    end

    def attachment_payload(file)
      BlobUrlHelper.attachment_payload(file, host: request.base_url)
    end

    def dealer_display_name(dealer)
      return "Dealer" unless dealer
      return "#{dealer.dealer_profile.business_name} (#{dealer.dealer_code})" if dealer.dealer_profile&.business_name.present?
      return "Dealer Code: #{dealer.dealer_code}" if dealer.dealer_code.present?

      "Dealer ##{dealer.id}"
    end

    def notify_dealers_on_approval(post)
      WholesalerPostNotificationService.notify_matching_dealers_live!(post)
    rescue StandardError => e
      Rails.logger.error("[WholesalerPostsController] failed to broadcast dealer notification: #{e.message}")
    end
  end
end
