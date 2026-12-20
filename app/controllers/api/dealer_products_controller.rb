module Api
  class DealerProductsController < ApplicationController
    # Everything DealerProductSerializer reads per row, loaded in bulk (output is unchanged).
    LIST_PRELOADS = [
      { dealer: [{ dealer_profile: [{ store_image_attachments: :blob }, { aadhar_card_attachments: :blob },
                                    { pan_card_attachment: :blob }, { gst_certificate_attachment: :blob },
                                    { cancel_cheque_attachment: :blob }, { brand_invoices_attachments: :blob }] },
                 :dealer_location] },
      { product: [{ category: [:brands, :cat_filters, { cat_icon_attachment: :blob }] }, { brand: :categories },
                  :product_variants, :product_specifications, { media_attachments: :blob },
                  { product_variant_colors: { media_attachments: :blob } }] },
      { product_variant: { product: [{ media_attachments: :blob }, :product_variant_colors] } }
    ].freeze

    skip_before_action :authenticate_request!, only: [:shop_index, :similar, :check_pincode]
    before_action :set_dealer_product, only: [:show, :update, :update_stock, :approve, :reject, :revert_to_pending, :destroy, :toggle_active]
    before_action :block_deleted_dealer_product!, only: [:update, :update_stock, :approve, :reject, :revert_to_pending, :toggle_active]

    def index
      if current_dealer
        items = current_dealer.dealer_products.left_outer_joins(:product, :product_variant)

        if params[:approve_status].present? && params[:approve_status] != "all"
          items = items.where(approve_status: params[:approve_status])
        else
          items = items.not_deleted
        end

        if params[:is_active].present? && params[:is_active] != "all"
          is_act = ActiveModel::Type::Boolean.new.cast(params[:is_active])
          items = items.where(is_active: is_act)
        end

        if params[:stock_status].present? && params[:stock_status] != "all"
          case params[:stock_status]
          when "in_stock"
            items = items.where("dealer_products.stock_quantity > ?", 10)
          when "low_stock"
            items = items.where("dealer_products.stock_quantity BETWEEN ? AND ?", 1, 10)
          when "out_of_stock"
            items = items.where("dealer_products.stock_quantity = ?", 0)
          end
        end

        if params[:channel].present? && params[:channel] != "all"
          case params[:channel]
          when "b2c"
            items = items.where(sell_in_b2c: true, sell_in_b2b: false)
          when "b2b"
            items = items.where(sell_in_b2b: true, sell_in_b2c: false)
          when "both"
            items = items.where(sell_in_b2b: true, sell_in_b2c: true)
          when "unlisted"
            items = items.where(sell_in_b2b: false, sell_in_b2c: false)
          when "wholesale"
            # Products the dealer has put up on the wholesaler feed (any post that was not rejected).
            items = items.where(id: WholesalerPost.where.not(dealer_product_id: nil).where.not(approve_status: "rejected").select(:dealer_product_id))
          end
        end

        if params[:category_id].present? && params[:category_id] != "all"
          items = items.where(products: { category_id: params[:category_id] })
        end

        if params[:brand_id].present? && params[:brand_id] != "all"
          items = items.where(products: { brand_id: params[:brand_id] })
        end

        if params[:min_price].present?
          items = items.where("product_variants.dealer_selling_price >= ?", params[:min_price].to_f)
        end

        if params[:max_price].present?
          items = items.where("product_variants.dealer_selling_price <= ?", params[:max_price].to_f)
        end

        if params[:search].present?
          q = "%#{params[:search].strip}%"
          items = items.where(
            "products.name ILIKE :q OR product_variants.variant_sku ILIKE :q OR products.hsn_code ILIKE :q",
            q: q
          )
        end

        case params[:sort_by]
        when "stock_asc"
          items = items.order("dealer_products.stock_quantity ASC")
        when "stock_desc"
          items = items.order("dealer_products.stock_quantity DESC")
        when "price_asc"
          items = items.order("product_variants.dealer_selling_price ASC NULLS LAST")
        when "price_desc"
          items = items.order("product_variants.dealer_selling_price DESC NULLS LAST")
        when "name_asc"
          items = items.order("products.name ASC NULLS LAST")
        when "name_desc"
          items = items.order("products.name DESC NULLS LAST")
        when "oldest"
          items = items.order("dealer_products.created_at ASC")
        else
          items = items.order("dealer_products.created_at DESC")
        end

        items = items.page(params[:page]).per(params[:per_page] || 20)
      elsif current_admin
        items = DealerProduct.left_outer_joins(:dealer, :product, :product_variant)

        if params[:approve_status].present? && params[:approve_status] != "all"
          items = items.where(approve_status: params[:approve_status])
        else
          items = items.not_deleted
        end

        if params[:is_active].present? && params[:is_active] != "all"
          is_act = ActiveModel::Type::Boolean.new.cast(params[:is_active])
          items = items.where(is_active: is_act)
        end

        if params[:stock_status].present? && params[:stock_status] != "all"
          case params[:stock_status]
          when "in_stock"
            items = items.where("dealer_products.stock_quantity > ?", 10)
          when "low_stock"
            items = items.where("dealer_products.stock_quantity BETWEEN ? AND ?", 1, 10)
          when "out_of_stock"
            items = items.where("dealer_products.stock_quantity = ?", 0)
          end
        end

        if params[:channel].present? && params[:channel] != "all"
          case params[:channel]
          when "b2c"
            items = items.where(sell_in_b2c: true, sell_in_b2b: false)
          when "b2b"
            items = items.where(sell_in_b2b: true, sell_in_b2c: false)
          when "both"
            items = items.where(sell_in_b2b: true, sell_in_b2c: true)
          when "unlisted"
            items = items.where(sell_in_b2b: false, sell_in_b2c: false)
          when "wholesale"
            # Products the dealer has put up on the wholesaler feed (any post that was not rejected).
            items = items.where(id: WholesalerPost.where.not(dealer_product_id: nil).where.not(approve_status: "rejected").select(:dealer_product_id))
          end
        end

        if params[:category_id].present? && params[:category_id] != "all"
          items = items.where(products: { category_id: params[:category_id] })
        end

        if params[:brand_id].present? && params[:brand_id] != "all"
          items = items.where(products: { brand_id: params[:brand_id] })
        end

        if params[:dealer_id].present? && params[:dealer_id] != "all"
          items = items.where(dealer_id: params[:dealer_id])
        end

        if params[:min_price].present?
          items = items.where("product_variants.dealer_selling_price >= ?", params[:min_price].to_f)
        end

        if params[:max_price].present?
          items = items.where("product_variants.dealer_selling_price <= ?", params[:max_price].to_f)
        end

        if params[:search].present?
          q = "%#{params[:search].strip}%"
          items = items.where(
            "dealers.dealer_code ILIKE :q OR dealers.first_name ILIKE :q OR dealers.last_name ILIKE :q OR dealers.email ILIKE :q OR products.name ILIKE :q OR product_variants.variant_sku ILIKE :q OR products.hsn_code ILIKE :q",
            q: q
          )
        end

        case params[:sort_by]
        when "stock_asc"
          items = items.order("dealer_products.stock_quantity ASC")
        when "stock_desc"
          items = items.order("dealer_products.stock_quantity DESC")
        when "price_asc"
          items = items.order("product_variants.dealer_selling_price ASC NULLS LAST")
        when "price_desc"
          items = items.order("product_variants.dealer_selling_price DESC NULLS LAST")
        when "name_asc"
          items = items.order("products.name ASC NULLS LAST")
        when "name_desc"
          items = items.order("products.name DESC NULLS LAST")
        when "oldest"
          items = items.order("dealer_products.created_at ASC")
        else
          items = items.order("dealer_products.created_at DESC")
        end

        items = items.page(params[:page]).per(params[:per_page] || 20)
      else
        return unauthorized("Unauthorized")
      end

      items = items.preload(*LIST_PRELOADS)
      render json: serialize_resource(items, DealerProductSerializer, base_url: request.base_url).merge(
        meta: {
          current_page: items.current_page,
          next_page: items.next_page,
          prev_page: items.prev_page,
          total_pages: items.total_pages,
          total_count: items.total_count
        },
        message: "Dealer products fetched successfully"
      )
    end

    # Public listing for customers: only approved, active, in-stock dealer products.
    def shop_index
      items = DealerProduct.live.for_b2c.where("dealer_products.stock_quantity > 0").includes(:dealer, :product, :product_variant)

      if params[:category_id].present?
        items = items.joins(:product).where(products: { category_id: params[:category_id] })
      end

      if params[:product_id].present?
        items = items.where(product_id: params[:product_id])
      end

      if params[:product_variant_id].present?
        items = items.where(product_variant_id: params[:product_variant_id])
      end

      if params[:search].present?
        items = SearchQuery.apply(items.joins(:product), params[:search], [
          "products.name ILIKE :p",
          "products.hsn_code ILIKE :p",
          "dealer_products.product_variant_id IN (SELECT id FROM product_variants WHERE variant_sku ILIKE :p OR hsn_code ILIKE :p)"
        ])
      end

      case params[:sort]
      when "price_asc"
        items = items.joins(:product_variant).order("product_variants.selling_price ASC")
      when "price_desc"
        items = items.joins(:product_variant).order("product_variants.selling_price DESC")
      else
        items = items.order(created_at: :desc)
      end

      items = items.page(params[:page]).per(params[:per_page] || 20)

      items = items.preload(*LIST_PRELOADS)
      render json: serialize_resource(items, DealerProductSerializer, base_url: request.base_url).merge(
        meta: {
          current_page: items.current_page,
          next_page: items.next_page,
          prev_page: items.prev_page,
          total_pages: items.total_pages,
          total_count: items.total_count
        },
        message: "Dealer products fetched successfully"
      ), status: :ok
    end

    # Dealer-only B2B listing: same catalog style but excludes own products.
    def b2b_shop_index
      return unauthorized("Dealers only") unless current_dealer

      params_with_location = auto_capture_location(params)
      if params[:brands].present?
        brand_list = params[:brands].split(",").map(&:strip)
        params_with_location[:brands] = brand_list if brand_list.any?
      end

      if params[:ratings].present?
        rating_list = params[:ratings].split(",").map(&:to_i).select { |r| r >= 1 && r <= 5 }
        params_with_location[:ratings] = rating_list if rating_list.any?
      end

      if params[:min_price].present?
        params_with_location[:min_price] = params[:min_price].to_f
      end

      if params[:max_price].present?
        params_with_location[:max_price] = params[:max_price].to_f
      end

      items = B2bShopCatalogService.new(buyer_dealer: current_dealer, params: params_with_location).call
      filters_meta = fetch_filters_meta(params_with_location)

      render json: serialize_resource(items, DealerProductSerializer, base_url: request.base_url).merge(
        meta: {
          current_page: items.current_page,
          next_page: items.next_page,
          prev_page: items.prev_page,
          total_pages: items.total_pages,
          total_count: items.total_count
        },
        filters: filters_meta,
        message: "B2B dealer products fetched successfully"
      ), status: :ok
    rescue StandardError => e
      render_error(e)
    end

    def create
      dealer = submission_dealer
      return unauthorized("Unauthorized") unless dealer

      dealer_product = create_dealer_product_submission!(dealer)

      render json: serialize_resource(dealer_product, DealerProductSerializer, base_url: request.base_url).merge(
        message: dealer_product_creation_message
      ), status: :created
    rescue ActiveRecord::RecordInvalid => e
      render json: { error: e.record.errors.full_messages }, status: :unprocessable_entity
    end

    def show
      unless authorized_dealer_product_action? || visible_to_non_owner?
        return render json: { error: "Dealer product not found" }, status: :not_found
      end

      render json: serialize_resource(@dealer_product, DealerProductSerializer, base_url: request.base_url)
    end

    def update
      return unauthorized("Unauthorized") unless authorized_dealer_product_action?

      if @dealer_product.update(update_dealer_product_params)
        render json: serialize_resource(@dealer_product, DealerProductSerializer, base_url: request.base_url).merge(
          message: "Dealer product updated successfully"
        ), status: :ok
      else
        render json: { error: @dealer_product.errors.full_messages }, status: :unprocessable_entity
      end
    end

    # Dealer-only B2B product detail.
    def b2b_show
      return unauthorized("Dealers only") unless current_dealer

      product = Product.find_by!(slug: params[:slug])

      items = DealerProduct.live
                          .for_b2b
                          .includes(:dealer, :product, :product_variant)
                          .where(product_id: product.id)
                          .where.not(dealer_id: current_dealer.id)
                          .where("dealer_products.stock_quantity > 0")

      return render json: { error: "Product not found" }, status: :not_found if items.blank?

      render json: serialize_resource(items.first, DealerProductSerializer, base_url: request.base_url, variants: items).merge(
        message: "B2B dealer product fetched successfully"
      ), status: :ok
    end

    def update_stock
      return unauthorized("Unauthorized") unless authorized_dealer_product_action?

      stock = params[:stock_quantity].to_i
      return render json: { error: "Invalid stock" }, status: :unprocessable_entity if stock < 0

      if @dealer_product.update(stock_quantity: stock)
        render json: serialize_resource(@dealer_product, DealerProductSerializer, base_url: request.base_url).merge(message: "Stock updated"), status: :ok
      else
        render json: { error: @dealer_product.errors.full_messages }, status: :unprocessable_entity
      end
    end

    def approve
      return forbidden("Admin only") unless current_admin
      return forbidden("Access denied") unless current_admin.can_access?(:dealer_products, :write)
      return if reject_missing_dealer!

      if @dealer_product.stock_quantity.nil? || @dealer_product.stock_quantity <= 0
        return render json: { error: "Stock quantity must be greater than 0 before approval" }, status: :unprocessable_entity
      end

      if @dealer_product.approve_status == "approved"
        return render json: { error: "Dealer product is already approved" }, status: :unprocessable_entity
      end

      if @dealer_product.update(approve_status: :approved, is_active: true)
        @dealer_product.product.update!(is_active: true) unless @dealer_product.product.is_active?
        @dealer_product.product_variant&.update!(is_active: true) unless @dealer_product.product_variant&.is_active?
        notify_admins_about_product_action(@dealer_product.product.name, @dealer_product.dealer.full_name, "approved")
        PushEventsHub.dealer_custom_product_approved(@dealer_product.dealer, @dealer_product.product)
        render json: serialize_resource(@dealer_product, DealerProductSerializer, base_url: request.base_url).merge(message: "Dealer product approved")
      else
        render json: { error: @dealer_product.errors.full_messages }, status: :unprocessable_entity
      end
    end

    def reject
      return forbidden("Admin only") unless current_admin
      return forbidden("Access denied") unless current_admin.can_access?(:dealer_products, :write)
      return if reject_missing_dealer!

      if @dealer_product.approve_status == "rejected"
        return render json: { error: "Dealer product is already rejected" }, status: :unprocessable_entity
      end

      rejection_reason = params[:reason] || "Does not meet quality standards"

      if @dealer_product.update(approve_status: :rejected, is_active: false)
        notify_admins_about_product_action(@dealer_product.product.name, @dealer_product.dealer.full_name, "rejected", rejection_reason)
        PushEventsHub.dealer_custom_product_rejected(@dealer_product.dealer, @dealer_product.product, rejection_reason)
        render json: serialize_resource(@dealer_product, DealerProductSerializer, base_url: request.base_url).merge(message: "Dealer product rejected")
      else
        render json: { error: @dealer_product.errors.full_messages }, status: :unprocessable_entity
      end
    end

    def revert_to_pending
      return forbidden("Admin only") unless current_admin
      return forbidden("Access denied") unless current_admin.can_access?(:dealer_products, :write)
      return if reject_missing_dealer!

      if @dealer_product.approve_status != "rejected"
        return render json: { error: "Only rejected products can be reverted to pending" }, status: :unprocessable_entity
      end

      if @dealer_product.update(approve_status: :pending, is_active: false)
        notify_admins_about_product_action(@dealer_product.product.name, @dealer_product.dealer.full_name, "reverted_to_pending")
        render json: serialize_resource(@dealer_product, DealerProductSerializer, base_url: request.base_url).merge(message: "Dealer product reverted to pending")
      else
        render json: { error: @dealer_product.errors.full_messages }, status: :unprocessable_entity
      end
    end

    def destroy
      return unauthorized("Unauthorized") unless authorized_dealer_product_action?

      return render json: { error: "Dealer product not found" }, status: :not_found if @dealer_product.deleted?

      @dealer_product.mark_deleted!
      render json: { message: "Dealer product deleted" }, status: :ok
    end

    def toggle_active
      return forbidden("Access denied") unless authorized_dealer_product_action?
      return if reject_missing_dealer!

      if @dealer_product.approve_status != "approved"
        return render json: { error: "Product must be approved before activation" }, status: :unprocessable_entity
      end

      @dealer_product.update!(is_active: !@dealer_product.is_active)

      render json: serialize_resource(@dealer_product, DealerProductSerializer, base_url: request.base_url).merge(
        message: "Product status updated successfully"
      )
    end

    # Public similar products for customers.
    def similar
      base_scope = DealerProduct.live.for_b2c.where("dealer_products.stock_quantity > 0").includes(:product, :product_variant)

      if params[:dealer_product_id].present?
        current = DealerProduct.live.includes(:product).find_by(id: params[:dealer_product_id])
        return render json: { error: "Dealer product not found" }, status: :not_found unless current

        items = base_scope.joins(:product)
                          .where(products: { category_id: current.product.category_id })
                          .where.not(id: current.id)
                          .limit(8)
      elsif params[:product_id].present?
        items = base_scope.where(product_id: params[:product_id]).limit(8)
      else
        items = base_scope.limit(8)
      end

      render json: serialize_resource(items, DealerProductSerializer, base_url: request.base_url).merge(
        message: "Similar dealer products fetched successfully"
      ), status: :ok
    end

    # Dealer-only similar products for B2B details page, excluding own products.
     def b2b_similar
      return unauthorized("Dealers only") unless current_dealer

      product = params[:product_id].present? ? Product.find_by(id: params[:product_id]) : Product.find_by(slug: params[:slug])
      return render json: { error: "Product not found" }, status: :not_found unless product

      items = DealerProduct.live
                          .for_b2b
                          .includes(:dealer, :product, :product_variant)
                          .joins(:product)
                          .where(products: { category_id: product.category_id })
                          .where.not(product_id: product.id)
                          .where.not(dealer_id: current_dealer.id)
                          .where("dealer_products.stock_quantity > 0")
                          .select(
                            "DISTINCT ON (dealer_products.product_id) dealer_products.*",
                            "SUM(dealer_products.stock_quantity) OVER(PARTITION BY dealer_products.product_id) AS stock_quantity"
                          )
                          .order("dealer_products.product_id")
                          .limit(8)

      render json: serialize_resource(
        items,
        DealerProductSerializer,
        base_url: request.base_url
      ).merge(
        message: "Similar B2B products fetched successfully"
      ), status: :ok
    end


    def check_b2b_pincode
      return unauthorized("Dealers only") unless current_dealer

      result = B2bPincodeAvailabilityService.new(
        pincode: params[:pincode],
        product_id: params[:product_id],
        product_variant_id: params[:product_variant_id],
        quantity: params[:quantity] || 1,
        buyer_dealer: current_dealer,
      ).call

      render json: result, status: :ok
    rescue StandardError => e
      render json: {
        deliverable: false,
        error: e.message,
        message: e.message,
        sellers_count: 0,
        available_items_count: 0,
        sellers: []
      }, status: :unprocessable_entity
    end

    def b2b_search_suggestions
      return unauthorized("Dealers only") unless current_dealer

      query = params[:q].presence || params[:search].presence
      suggestions = B2bSearchSuggestionService.new(
        buyer_dealer: current_dealer,
        query: query.to_s,
        pincode: params[:pincode].presence || params[:postal_code].presence
      ).call

      render json: { data: suggestions, message: "Suggestions fetched successfully" }, status: :ok
    end

    def check_pincode
      pincode = params[:pincode]
      product_variant_id = params[:product_variant_id]

      if pincode.blank?
        return render json: { error: "Pincode is required" }, status: :unprocessable_entity
      end

      if product_variant_id.blank?
        return render json: { error: "Product variant ID is required" }, status: :unprocessable_entity
      end

      eligible_dealers = Dealer.active
                              .includes(:dealer_products)
                              .where(dealer_products: {
                                product_variant_id: product_variant_id,
                                sell_in_b2c: true,
                                is_active: true,
                                approve_status: "approved"
                              })
                              .where("dealer_products.stock_quantity > 0")
                              .where(pincode: pincode)
                              .distinct

      render json: {
        deliverable: eligible_dealers.any?,
        message: eligible_dealers.any? ? "Product is available in your pincode" : "No sellers available for delivery in your pincode",
        sellers_count: eligible_dealers.count,
        sellers: eligible_dealers.map do |dealer|
          {
            id: dealer.id,
            dealer_code: dealer.dealer_code,
            business_name: dealer.dealer_profile&.business_name,
            stock_quantity: dealer.dealer_products.find_by(product_variant_id: product_variant_id)&.stock_quantity || 0
          }
        end
      }, status: :ok
    end

    private

    # Dealers are nested next to products here: hide their private data from everyone but admins and the owner.
    def viewer_context
      super.merge(redact_dealer: true)
    end

    def dealer_product_params
      params.require(:dealer_product).permit(
        :dealer_id,
        :product_id,
        :product_variant_id,
        :stock_quantity,
        :sell_in_b2b,
        :sell_in_b2c,
        color_stocks: {},
        product_attributes: [
          :name, :slug, :desc, :material, :brand_id, :category_id,
          :is_featured, :is_new, :tax_rate, :price, :selling_price, :dealer_price,
          :dealer_selling_price, :discount_percentage, :variant_sku, :hsn_code,
          :primary_media_blob_id, :primary_new_media_index,
          :purge_media_blob_ids, { purge_media_blob_ids: [] },
          media: [],
          features: [], care_instructions: [],
          product_specifications_attributes: [:id, :key, :value, :_destroy],
          product_variant_colors_attributes: [
            :id, :color_name, :color_hex, :primary_media_blob_id, :primary_new_media_index, :_destroy,
            :purge_media_blob_ids, { purge_media_blob_ids: [] },
            { media: [] }
          ],
          product_variants_attributes: [
            :id, :variant_sku, :price, :selling_price, :dealer_price, :hsn_code,
            :dealer_selling_price, :discount_percentage, :is_active, :_destroy,
            { media: [], variant_attributes: [:key, :value], product_variant_colors_attributes: [:id, :color_name, :color_hex, :_destroy] }
          ]
        ]
      )
    end

    def auto_capture_location(params)
      new_params = params.to_unsafe_h.with_indifferent_access
      
      return new_params if new_params[:latitude].present? && new_params[:longitude].present?
      
      default_address = current_dealer.addresses.where(is_default: true).first ||
                        current_dealer.addresses.first
      
      if default_address.present?
        if default_address.latitude.present? && default_address.longitude.present?
          new_params[:latitude] = default_address.latitude
          new_params[:longitude] = default_address.longitude
          new_params[:postal_code] = default_address.postal_code
        elsif default_address.postal_code.present?
          new_params[:pincode] = default_address.postal_code
        end
      end
      
      new_params
    end

    def fetch_filters_meta(params)
      base_scope = DealerProduct.live
                                .for_b2b
                                .where("dealer_products.stock_quantity > 0")
                                .where.not(dealer_id: current_dealer.id)

      if params[:category_id].present?
        base_scope = base_scope.joins(:product).where(products: { category_id: params[:category_id] })
      end

      if params[:search].present?
        base_scope = SearchQuery.apply(base_scope.joins(:product), params[:search], [
          "products.name ILIKE :p",
          "products.slug ILIKE :p",
          "products.hsn_code ILIKE :p",
          "dealer_products.product_variant_id IN (SELECT id FROM product_variants WHERE variant_sku ILIKE :p OR hsn_code ILIKE :p)"
        ])
      end

      brands = base_scope.joins(product: :brand)
                     .where.not(brands: { name: [nil, ""] })
                     .pluck(Arel.sql("DISTINCT brands.name"))
                     .compact
                     .sort

      price_min = base_scope.joins(:product_variant)
                            .where("product_variants.dealer_selling_price > 0 OR product_variants.dealer_price > 0")
                            .minimum(Arel.sql("COALESCE(product_variants.dealer_selling_price, product_variants.dealer_price)"))
                            .to_f

      price_max = base_scope.joins(:product_variant)
                            .where("product_variants.dealer_selling_price > 0 OR product_variants.dealer_price > 0")
                            .maximum(Arel.sql("COALESCE(product_variants.dealer_selling_price, product_variants.dealer_price)"))
                            .to_f

      {
        brands: brands,
        price_range: {
          min: price_min,
          max: price_max
        }
      }
    end

    def submission_dealer
      return current_dealer if current_dealer
      return Dealer.find_by(id: dealer_product_params[:dealer_id]) if current_admin && dealer_product_params[:dealer_id].present?

      nil
    end

    def create_dealer_product_submission!(dealer)
      ActiveRecord::Base.transaction do
        product, variant = resolved_product_and_variant_for_submission
        status = submission_status
        dealer_product = dealer.dealer_products.new(
          product: product,
          product_variant: variant,
          stock_quantity: dealer_product_params[:stock_quantity],
          color_stocks: dealer_product_params[:color_stocks] || {},
          sell_in_b2b: sales_channel_param(:sell_in_b2b),
          sell_in_b2c: sales_channel_param(:sell_in_b2c),
          approve_status: status[:approve_status],
          is_active: status[:is_active]
        )
        dealer_product.save!
        if status[:approve_status] == :pending
          notify_admins_about_product_action(product.name, dealer.full_name, "submitted")
        end
        dealer_product
      end
    end

    def catalog_mapping?
      dealer_product_params[:product_id].present?
    end

    def submission_status
      if catalog_mapping? || current_admin
        { approve_status: :approved, is_active: true }
      else
        { approve_status: :pending, is_active: false }
      end
    end

    def dealer_product_creation_message
      if catalog_mapping?
        "Product mapped successfully and is now live"
      elsif current_admin
        "Dealer product mapped successfully"
      else
        "Dealer product created and sent for approval"
      end
    end

    def resolved_product_and_variant_for_submission
      if dealer_product_params[:product_id].present?
        product = Product.find(dealer_product_params[:product_id])
        variant =
          if dealer_product_params[:product_variant_id].present?
            product.product_variants.find(dealer_product_params[:product_variant_id])
          else
            product.product_variants.first || product.ensure_default_variant!
          end

        unless variant
          raise ActiveRecord::RecordInvalid.new(
            product.tap { |record| record.errors.add(:base, "Product pricing is required before mapping a dealer") }
          )
        end

        return [product, variant]
      end

      product_attrs = dealer_product_params[:product_attributes]
      raise ActiveRecord::RecordInvalid.new(DealerProduct.new.tap { |dp| dp.errors.add(:base, "Product details are required") }) if product_attrs.blank?

      normalized = normalize_product_submission_attributes(product_attrs.to_h.deep_dup)
      product = Product.new(normalized.merge("is_active" => false))
      product.save!

      variant = product.product_variants.first
      unless variant
        raise ActiveRecord::RecordInvalid.new(product.tap { |record| record.errors.add(:base, "At least one price set is required to create a dealer product") })
      end

      variant.update!(is_active: false)
      [product, variant]
    end

    def normalize_product_submission_attributes(attrs)
      if attrs.key?("features")
        attrs["features"] = normalize_text_list(attrs["features"])
      end

      if attrs.key?("care_instructions")
        attrs["care_instructions"] = normalize_text_list(attrs["care_instructions"])
      end

      variant_attrs = attrs["product_variants_attributes"]
      return attrs if variant_attrs.present?

      fallback_variant = build_fallback_variant_attributes(attrs)
      attrs["product_variants_attributes"] = [fallback_variant] if fallback_variant.present?
      attrs
    end

    def normalize_text_list(val)
      return [] if val.blank?
      Array(val).flat_map do |item|
        item.is_a?(String) ? item.split(/\r?\n/) : item
      end.map(&:to_s).map(&:strip).reject(&:blank?)
    end

    def build_fallback_variant_attributes(attrs)
      variant_attrs = {}
      %w[variant_sku price selling_price dealer_price dealer_selling_price discount_percentage].each do |key|
        value = attrs.delete(key)
        variant_attrs[key] = value if value.present?
      end

      variant_attrs["variant_sku"] ||= default_variant_sku(attrs["name"])
      return if variant_attrs.except("variant_sku").values.all?(&:blank?)

      variant_attrs["is_active"] = false
      variant_attrs
    end

    def default_variant_sku(product_name)
      base = product_name.to_s.parameterize.upcase
      return "VAR-#{SecureRandom.hex(4).upcase}" if base.blank?

      "#{base}-DEFAULT"
    end

    def update_dealer_product_params
      dp_params = params[:dealer_product] || params
      attrs = {}
      # A listing can only move between variants of its own (approved) product; pointing it at another
      # product's variant would skip catalog approval.
      if dp_params.key?(:product_variant_id) && dp_params[:product_variant_id].present? &&
         ProductVariant.exists?(id: dp_params[:product_variant_id], product_id: @dealer_product.product_id)
        attrs[:product_variant_id] = dp_params[:product_variant_id]
      end
      attrs[:stock_quantity] = dp_params[:stock_quantity] if dp_params.key?(:stock_quantity) && dp_params[:stock_quantity].present?
      attrs[:color_stocks] = dp_params[:color_stocks] if dp_params.key?(:color_stocks)
      attrs[:sell_in_b2b] = ActiveModel::Type::Boolean.new.cast(dp_params[:sell_in_b2b]) if dp_params.key?(:sell_in_b2b)
      attrs[:sell_in_b2c] = ActiveModel::Type::Boolean.new.cast(dp_params[:sell_in_b2c]) if dp_params.key?(:sell_in_b2c)
      attrs
    end

    def sales_channel_param(key)
      return true unless dealer_product_params.key?(key)

      ActiveModel::Type::Boolean.new.cast(dealer_product_params[key])
    end

    def set_dealer_product
      # dealer_products has no slug column; the previous slug fallback raised a 500 for unknown ids.
      @dealer_product = DealerProduct.find_by(id: params[:id])
      render json: { error: "Dealer product not found" }, status: :not_found unless @dealer_product
    end

    def block_deleted_dealer_product!
      render json: { error: "This product has been deleted" }, status: :unprocessable_entity if @dealer_product&.deleted?
    end

    def authorized_dealer_product_action?
      return current_admin.can_access?(:dealer_products, :write) if current_user_type == "AdminUser"
      return false unless current_user_type == "Dealer"

      current_dealer.id == @dealer_product.dealer_id
    end

    def visible_to_non_owner?
      @dealer_product.is_active? && @dealer_product.approved? && (@dealer_product.sell_in_b2b? || @dealer_product.sell_in_b2c?)
    end

    # Renders 422 and returns true when the product's dealer is missing or soft-deleted.
    def reject_missing_dealer!
      dealer = @dealer_product.dealer
      return false if dealer && dealer.deleted_at.blank?

      render json: { error: "Associated dealer is deleted or missing for this product" }, status: :unprocessable_entity
      true
    end

    def forbidden(msg)
      render json: { error: msg }, status: :forbidden and return
    end

    def unauthorized(msg)
      render json: { error: msg }, status: :unauthorized and return
    end

    def get_admin_emails
      emails = AdminUser.where(status: "active", is_super_admin: true).pluck(:email)
      emails << current_admin.email if respond_to?(:current_admin) && current_admin&.email.present?
      emails.compact.map(&:strip).reject(&:blank?).uniq
    end

    def notify_admins_about_product_action(product_name, dealer_name, action, details = nil, changes = {})
      actor = respond_to?(:current_admin) && current_admin ? current_admin : current_user
      admin_emails = get_admin_emails
      admin_emails.each do |email|
        AdminNotificationMailer.product_action(email, product_name, action, dealer_name, actor, changes, details).deliver_later
      end
    end
  end
end
