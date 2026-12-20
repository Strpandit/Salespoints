module Api
  class WholesalerPostsController < ApplicationController
    rescue_from ActionController::ParameterMissing do |e|
      render json: { error: "Missing required parameter: #{e.param}" }, status: :unprocessable_entity
    end

    before_action :require_admin!, only: [:pending, :approve, :reject]

    def index
      stats_scope = nil
      admin_scope = nil
      posts = WholesalerPost.bulk_deals.includes(
        :media_attachments,
        dealer: :dealer_profile,
        product_variant: { product: { media_attachments: :blob } },
        dealer_product: [
          { product: { media_attachments: :blob } },
          { product_variant: { product: { media_attachments: :blob } } }
        ]
      ).order(*feed_group_order(:rating))

      if current_dealer.present? && params[:status] == "deleted"
        # "Deleted" filter: only the dealer's own deleted posts.
        posts = posts.where(dealer_id: current_dealer.id, approve_status: "deleted")
        stats_scope = posts
      elsif current_dealer.present?
        dealer_pincode = current_dealer.pincode
        # "My Posts" also lists the dealer's own deleted posts (read-only, with their order history).
        show_own_deleted = params[:feed] == "mine"
        posts = posts.where(
          "(dealer_id = :dealer_id AND (approve_status <> 'deleted' OR :show_own_deleted)) OR (approve_status = :approved AND #{WholesalerPost::LIVE_UNTIL_SQL} > :now AND :dealer_pincode = ANY(pincodes))",
          dealer_id: current_dealer.id,
          show_own_deleted: show_own_deleted,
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
        posts = posts.not_broadcasting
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

      # reorder (not order): the base query already sorts by rating, which would otherwise win over the chosen sort.
      case params[:sort_by]
      when "oldest"
        posts = posts.reorder("wholesaler_posts.created_at ASC")
      when "price_asc"
        posts = posts.reorder("wholesaler_posts.price ASC", "wholesaler_posts.created_at DESC")
      when "price_desc"
        posts = posts.reorder("wholesaler_posts.price DESC", "wholesaler_posts.created_at DESC")
      when "rating_desc"
        posts = posts.reorder("wholesaler_posts.rating DESC", "wholesaler_posts.created_at DESC")
      when "newest"
        posts = posts.reorder(*feed_group_order(:newest))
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
        product_variant: { product: { media_attachments: :blob } },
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

      link_error = product_link_error(post)
      return render json: { error: link_error }, status: :unprocessable_entity if link_error

      if post.save
        WholesalerPostNotificationService.notify_created!(post)
        render json: { data: post_payload(post), message: "Post submitted for admin review" }, status: :created
      else
        render json: { error: post.errors.full_messages }, status: :unprocessable_entity
      end
    end

    # "Sell": same details as a bulk-deal post, but the offer rings every dealer in range for QuickSellService::RING_SECONDS.
    # Whoever accepts first buys the whole stock; otherwise the post goes to admin review like any bulk deal.
    def quick_sell
      return render json: { error: "Only dealers can create posts" }, status: :forbidden unless current_dealer

      attrs = params[:wholesaler_post]
      return render json: { error: "Post details are required" }, status: :unprocessable_entity if attrs.blank?
      return render json: { error: "At least one pincode required" }, status: :unprocessable_entity if attrs[:pincodes].blank?

      location = current_dealer.dealer_location
      if location&.latitude.blank? || location&.longitude.blank?
        return render json: { error: "Please set your business location before using Sell, so nearby dealers can be found." }, status: :unprocessable_entity
      end
      if current_dealer.wholesaler_posts.quick_sell_open.where("quick_sell_expires_at > ?", Time.current).exists?
        return render json: { error: "Your previous offer is still ringing. Please wait for it to finish." }, status: :unprocessable_entity
      end

      post = current_dealer.wholesaler_posts.new(wholesaler_post_params)
      post.kind = "bulk_deal"
      post.approve_status = "broadcasting"
      post.quick_sell_expires_at = QuickSellService::RING_SECONDS.seconds.from_now
      post.listing_edit = true

      link_error = product_link_error(post)
      return render json: { error: link_error }, status: :unprocessable_entity if link_error
      if post.stock_quantity.to_i < 1
        return render json: { error: "Stock must be at least 1 unit" }, status: :unprocessable_entity
      end

      unless post.save
        return render json: { error: post.errors.full_messages }, status: :unprocessable_entity
      end

      recipients = QuickSellService.start!(post)
      post.reload
      message = if recipients.zero?
        "No dealers were found nearby, so your post was submitted for admin review."
      else
        "Your offer was sent to #{recipients} nearby dealer(s). It becomes a normal bulk deal if nobody accepts in #{QuickSellService::RING_SECONDS} seconds."
      end
      render json: {
        data: post_payload(post),
        quick_sell: { ring_seconds: QuickSellService::RING_SECONDS, recipients_count: recipients, expires_at: post.quick_sell_expires_at },
        message: message
      }, status: :created
    end

    # Sell offers that are ringing for this dealer right now (the web app polls this; phones get a push).
    def open_quick_sells
      return render json: { error: "Only dealers can view offers" }, status: :forbidden unless current_dealer

      post_ids = Notification.where(receiver: current_dealer, notification_type: QuickSellService::ALERT_KIND, notifiable_type: "WholesalerPost")
                             .where("notifications.created_at > ?", (QuickSellService::RING_SECONDS + 60).seconds.ago)
                             .pluck(:notifiable_id)
      posts = WholesalerPost.quick_sell_open.where(id: post_ids).where("quick_sell_expires_at > ?", Time.current)
                            .where.not(dealer_id: current_dealer.id).order(:quick_sell_expires_at)
      data = posts.map do |post|
        origin = post.dealer&.dealer_location
        mine = current_dealer.dealer_location
        distance = if origin&.latitude.present? && mine&.latitude.present?
          DealerLocation.distance_km(origin.latitude.to_f, origin.longitude.to_f, mine.latitude.to_f, mine.longitude.to_f).round(1)
        end
        qty = post.stock_quantity.to_i
        {
          id: post.id,
          title: post.title,
          modal_no: post.modal_no,
          ad_hoc_color: post.ad_hoc_color,
          quantity: qty,
          price: post.price.to_f,
          total_amount: (post.price.to_f * qty).round(2),
          pincode: Array(post.pincodes).first,
          distance_km: distance,
          expires_at: post.quick_sell_expires_at,
          seconds_left: [(post.quick_sell_expires_at - Time.current).ceil, 0].max,
          seller_code: PLATFORM_SELLER_NAME
        }
      end
      render json: { data: data }, status: :ok
    end

    # A dealer who got the Sell alert accepts it: they buy the whole stock and continue with the normal bulk-deal flow.
    def accept_quick_sell
      return render json: { error: "Only dealers can accept offers" }, status: :forbidden unless current_dealer

      order = QuickSellService.claim!(
        post_id: params[:id],
        dealer: current_dealer,
        latitude: params[:latitude],
        longitude: params[:longitude]
      )
      render json: {
        data: B2bOrderSerializer.render(order, base_url: request.base_url),
        message: "You accepted this offer. Complete the payment to confirm your order."
      }, status: :created
    rescue QuickSellService::Error => e
      render json: { error: e.message }, status: :unprocessable_entity
    rescue StandardError => e
      render_error(e)
    end

    # Every active model (variant) of the admin catalog, whether the dealer stocks it or not, for the
    # "All products" list when linking a bulk deal. The price is the same B2B price shown everywhere else.
    def catalog_variants
      return render json: { error: "Only dealers can list bulk deals" }, status: :forbidden unless current_dealer

      scope = ProductVariant.active.joins(product: :brand).merge(Product.active)
                            .includes(product: [:brand, { media_attachments: :blob }])
      if params[:search].present?
        q = "%#{ActiveRecord::Base.sanitize_sql_like(params[:search].strip)}%"
        scope = scope.where("products.name ILIKE :q OR product_variants.variant_sku ILIKE :q OR brands.name ILIKE :q", q: q)
      end
      scope = scope.order("products.name ASC", "product_variants.variant_sku ASC")

      per_page = (params[:per_page] || 30).to_i.clamp(1, 100)
      page = scope.page(params[:page]).per(per_page)
      render json: {
        data: page.map { |pv| catalog_variant_payload(pv) },
        meta: { current_page: page.current_page, total_pages: page.total_pages, total_count: page.total_count }
      }, status: :ok
    end

    # Several posts in one go (the "add-on" button). All are created together or none are, they share a
    # batch_id, and the feed keeps them side by side once they are live.
    MAX_BATCH_POSTS = 10

    def batch
      return render json: { error: "Only dealers can create posts" }, status: :forbidden unless current_dealer

      entries = batch_entries
      if entries.empty? || entries.size > MAX_BATCH_POSTS
        return render json: { error: "Add between 1 and #{MAX_BATCH_POSTS} posts" }, status: :unprocessable_entity
      end

      anchor = nil
      if params[:batch_with_post_id].present?
        anchor = current_dealer.wholesaler_posts.bulk_deals.not_deleted.find_by(id: params[:batch_with_post_id])
        return render json: { error: "Post not found" }, status: :not_found unless anchor
      end

      batch_id = anchor&.batch_id.presence || SecureRandom.uuid
      start_position = anchor ? (current_dealer.wholesaler_posts.in_batch(batch_id).maximum(:batch_position).to_i + 1) : 0
      created = []
      errors = []

      ActiveRecord::Base.transaction do
        anchor&.update_columns(batch_id: batch_id) if anchor && anchor.batch_id.blank?
        entries.each_with_index do |attrs, i|
          label = entries.size > 1 ? "Post #{i + 1}: " : ""
          if Array(attrs[:pincodes]).reject(&:blank?).empty?
            errors << "#{label}At least one pincode required"
            next
          end

          post = current_dealer.wholesaler_posts.new(attrs)
          post.approve_status = "pending"
          post.listing_edit = true
          post.batch_id = batch_id
          post.batch_position = start_position + i
          link_error = product_link_error(post)
          if link_error
            errors << "#{label}#{link_error}"
          elsif post.save
            created << post
          else
            post.errors.full_messages.each { |m| errors << "#{label}#{m}" }
          end
        end
        raise ActiveRecord::Rollback if errors.any?
      end

      return render json: { error: errors }, status: :unprocessable_entity if errors.any?

      created.each { |post| WholesalerPostNotificationService.notify_created!(post) }
      render json: {
        data: created.map { |post| post_payload(post) },
        message: created.size > 1 ? "#{created.size} posts submitted for admin review" : "Post submitted for admin review"
      }, status: :created
    end

    def pending
      scope = WholesalerPost.bulk_deals.includes(
        :media_attachments,
        dealer: :dealer_profile,
        product_variant: { product: { media_attachments: :blob } },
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

      scope = current_admin.accessible_wholesale_posts(scope).not_broadcasting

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

      post = WholesalerPost.bulk_deals.not_deleted.where.not(approve_status: %w[broadcasting sold]).find_by(id: params[:id])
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

      post = WholesalerPost.bulk_deals.not_deleted.where.not(approve_status: %w[broadcasting sold]).find_by(id: params[:id])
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
      return render json: { error: "Use My Products to edit this product" }, status: :unprocessable_entity if post.distributor?
      return render json: { error: "This post was deleted and cannot be edited" }, status: :unprocessable_entity if post.deleted?
      return render json: { error: "This post is being offered to nearby dealers right now and cannot be edited." }, status: :unprocessable_entity if post.broadcasting?
      return render json: { error: "This stock has been sold to another dealer and cannot be edited." }, status: :unprocessable_entity if post.approve_status == "sold"
      return render json: { error: "Invalid dealer product selection" }, status: :unprocessable_entity if invalid_dealer_product?(wholesaler_post_params[:dealer_product_id])
      return render json: { error: "Invalid product selection" }, status: :unprocessable_entity if invalid_catalog_variant?(wholesaler_post_params[:product_variant_id], post)

      if params[:wholesaler_post].key?(:pincodes) && params[:wholesaler_post][:pincodes].blank?
        return render json: { error: "At least one pincode required" }, status: :unprocessable_entity
      end

      was_expired = post.is_expired?
      post.assign_attributes(wholesaler_post_params)
      post.product_variant_id = nil if post.dealer_product_id.present?
      post.listing_edit = true

      if was_expired
        post.reuploaded_at = Time.current
        post.approve_status = "pending"
        post.reviewed_at = nil
        post.reviewed_by_admin = nil
        post.rejection_reason = nil
      elsif (post.changed - %w[stock_quantity updated_at]).any? || params.dig(:wholesaler_post, :media).present?
        # Stock-only edits keep the current approval; anything else goes back for review.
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
      return render json: { error: "Use My Products to delete this product" }, status: :unprocessable_entity if post.distributor?

      return render json: { error: "Post not found" }, status: :not_found if post.deleted?
      return render json: { error: "This post is being offered to nearby dealers right now and cannot be deleted." }, status: :unprocessable_entity if post.broadcasting?

      # Deleting only sets the status to "deleted": hidden from everyone else, never live again, and any
      # orders already placed keep pointing at it.
      post.mark_deleted!
      render json: { message: "Post deleted" }, status: :ok
    end

    def reupload
      return render json: { error: "Only dealers can re-upload posts" }, status: :forbidden unless current_dealer

      post = WholesalerPost.find_by(id: params[:id])
      return render json: { error: "Post not found" }, status: :not_found unless post
      return render json: { error: "You can re-upload only your own post" }, status: :forbidden unless post.dealer_id == current_dealer.id
      return render json: { error: "Distributor products never expire" }, status: :unprocessable_entity if post.distributor?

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
      
      if post.stock_quantity.to_i < qty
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
      return render json: { error: "Distributor products are reviewed under Distributor Products" }, status: :unprocessable_entity if post.distributor?
      return render json: { error: "This post was deleted and cannot be edited" }, status: :unprocessable_entity if post.deleted?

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
      params.require(:wholesaler_post).permit(:title, :body, :price, :stock_quantity, :min_order_quantity, :live_days, :modal_no, :hsn_code, :gst_enabled, :ad_hoc_color, :mf_year, pincodes: [])
    end

    def wholesaler_post_params
      params.require(:wholesaler_post).permit(:title, :body, :price, :stock_quantity, :min_order_quantity, :live_days, :modal_no, :hsn_code, :gst_enabled, :dealer_product_id, :product_variant_id, :ad_hoc_color, :mf_year, media: [], pincodes: [])
    end

    # Order of the feed. Posts created together (same batch_id) stay side by side: the whole group takes the
    # rank of its best post, and inside a group the posts keep the order the dealer added them in.
    def feed_group_order(primary)
      group = "COALESCE(wholesaler_posts.batch_id, 'p' || wholesaler_posts.id::text)"
      newest = "MAX(wholesaler_posts.created_at) OVER (PARTITION BY #{group}) DESC"
      lead = primary == :rating ? [Arel.sql("MAX(COALESCE(wholesaler_posts.rating, 0)) OVER (PARTITION BY #{group}) DESC")] : []
      lead + [Arel.sql(newest), Arel.sql(group), Arel.sql("wholesaler_posts.batch_position ASC"), Arel.sql("wholesaler_posts.id ASC")]
    end

    # Only active catalog models that are still sellable can be linked to a post. An unchanged link on an
    # existing post stays valid even if the model was switched off later.
    def invalid_catalog_variant?(variant_id, post = nil)
      return false if variant_id.blank?
      return false if post && post.product_variant_id.to_s == variant_id.to_s

      !ProductVariant.active.joins(:product).merge(Product.active).exists?(id: variant_id)
    end

    def product_link_error(post)
      return "Invalid dealer product selection" if invalid_dealer_product?(post.dealer_product_id)
      return "Invalid product selection" if invalid_catalog_variant?(post.product_variant_id)

      post.product_variant_id = nil if post.dealer_product_id.present?
      nil
    end

    def invalid_dealer_product?(dealer_product_id)
      return false if dealer_product_id.blank?

      current_dealer.dealer_products.not_deleted.for_b2b.find_by(id: dealer_product_id).blank?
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
        gst_enabled: post.gst_enabled,
        kind: post.kind,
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
        product_variant_id: (is_admin || is_owner) ? post.product_variant_id : nil,
        batch_id: post.batch_id,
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

    # posts[0][title], posts[1][title] ... (or an array) -> permitted attribute sets, in the order sent.
    def batch_entries
      raw = params[:posts]
      list =
        case raw
        when ActionController::Parameters then raw.to_unsafe_h.sort_by { |k, _| k.to_s.to_i }.map(&:last)
        when Array then raw.map { |e| e.respond_to?(:to_unsafe_h) ? e.to_unsafe_h : e }
        else []
        end
      list.select { |h| h.is_a?(Hash) }.map do |h|
        ActionController::Parameters.new(h).permit(:title, :body, :price, :stock_quantity, :min_order_quantity, :live_days, :modal_no, :hsn_code, :gst_enabled, :dealer_product_id, :product_variant_id, :ad_hoc_color, :mf_year, media: [], pincodes: [])
      end
    end

    def catalog_variant_payload(variant)
      product = variant.product
      attrs = begin
        parsed = variant.variant_attributes.is_a?(String) ? JSON.parse(variant.variant_attributes.presence || "{}") : variant.variant_attributes
        parsed.is_a?(Hash) ? parsed.values.map(&:to_s).reject(&:blank?).join(" / ") : nil
      rescue JSON::ParserError
        nil
      end
      {
        id: variant.id,
        product_id: product.id,
        product_name: product.name,
        brand_name: product.brand&.name,
        variant_sku: variant.variant_sku,
        variant_label: attrs.presence,
        hsn_code: variant.effective_hsn_code,
        price: variant.dealer_selling_price.to_f,
        media: variant.display_media_attachments.first(3).map { |file| attachment_payload(file) }.compact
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
