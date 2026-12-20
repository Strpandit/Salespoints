require 'csv'
module Api
  class AnalyticsController < ApplicationController
    before_action :authorize_analytics_access
    before_action :validate_date_params

    # ─── ADMIN DASHBOARD ───────────────────────────────────────────────────────
    def dashboard
      period = params[:period].presence || "monthly"
      date_range = date_range_for(period)
      previous_range = previous_range_for(date_range)

      channel_filter = params[:channel].to_s.downcase.presence || "all"
      payment_filter = params[:payment_mode].to_s.downcase.presence || "all"

      ready_statuses = %w[delivered replacement_delivered]

      # Scoped B2C and B2B Orders strictly delivered / replacement_delivered and paid (or COD)
      b2c_orders = Order.where(created_at: date_range, status: ready_statuses)
                        .where("payment_status = 'paid' OR payment_method = 'cod'")
      b2b_orders = B2bOrder.where(created_at: date_range, status: ready_statuses)
                           .where("payment_status = 'paid' OR payment_method = 'cod'")

      prev_b2c_orders = Order.where(created_at: previous_range, status: ready_statuses)
                             .where("payment_status = 'paid' OR payment_method = 'cod'")
      prev_b2b_orders = B2bOrder.where(created_at: previous_range, status: ready_statuses)
                                .where("payment_status = 'paid' OR payment_method = 'cod'")

      # Payment filter
      if payment_filter == "prepaid"
        b2c_orders = b2c_orders.where.not(payment_method: "cod")
        b2b_orders = b2b_orders.where.not(payment_method: "cod")
        prev_b2c_orders = prev_b2c_orders.where.not(payment_method: "cod")
        prev_b2b_orders = prev_b2b_orders.where.not(payment_method: "cod")
      elsif payment_filter == "postpaid"
        b2c_orders = b2c_orders.where(payment_method: "cod")
        b2b_orders = b2b_orders.where(payment_method: "cod")
        prev_b2c_orders = prev_b2c_orders.where(payment_method: "cod")
        prev_b2b_orders = prev_b2b_orders.where(payment_method: "cod")
      end

      # Channel filter
      if channel_filter == "b2c"
        b2b_orders = B2bOrder.none
        prev_b2b_orders = B2bOrder.none
      elsif channel_filter == "b2b"
        b2c_orders = Order.none
        prev_b2c_orders = Order.none
        b2b_orders = b2b_orders.where("source_type IS NULL OR source_type != 'WholesalerPost'")
        prev_b2b_orders = prev_b2b_orders.where("source_type IS NULL OR source_type != 'WholesalerPost'")
      elsif channel_filter == "wholesale"
        b2c_orders = Order.none
        prev_b2c_orders = Order.none
        b2b_orders = b2b_orders.where(source_type: "WholesalerPost")
        prev_b2b_orders = prev_b2b_orders.where(source_type: "WholesalerPost")
      end

      b2c_revenue = b2c_orders.sum(:total_amount).to_f
      b2b_revenue = b2b_orders.sum(:total_amount).to_f
      total_revenue = b2c_revenue + b2b_revenue

      prev_b2c_revenue = prev_b2c_orders.sum(:total_amount).to_f
      prev_b2b_revenue = prev_b2b_orders.sum(:total_amount).to_f
      previous_revenue = prev_b2c_revenue + prev_b2b_revenue

      total_orders_count = b2c_orders.count + b2b_orders.count
      previous_orders_count = prev_b2c_orders.count + prev_b2b_orders.count

      # Staff / Dealers / Customers
      staff_count    = AdminUser.count
      dealer_count   = Dealer.count
      customer_count = Account.count
      total_users    = staff_count + dealer_count + customer_count

      prev_staff     = AdminUser.where("created_at <= ?", previous_range.end).count
      prev_dealers   = Dealer.where("created_at <= ?", previous_range.end).count
      prev_customers = Account.where("created_at <= ?", previous_range.end).count
      prev_total_users = prev_staff + prev_dealers + prev_customers

      # Products breakdown (catalog + dealer)
      catalog_products = Product.count
      dealer_prods     = DealerProduct.count
      total_products   = catalog_products + dealer_prods
      active_products  = Product.where(is_active: true).count + DealerProduct.where(is_active: true).count
      inactive_products = [total_products - active_products, 0].max

      prev_products = Product.where("created_at <= ?", previous_range.end).count +
                      DealerProduct.where("created_at <= ?", previous_range.end).count

      avg_order_value = total_orders_count.positive? ? (total_revenue / total_orders_count).round(2) : 0

      # Revenue trend (grouped by date)
      revenue_trend = build_revenue_trend(date_range, b2c_orders, b2b_orders)

      # All statuses B2C and B2B orders for Recent Orders & Status Breakdown (filtered by channel & payment mode)
      all_status_b2c = Order.where(created_at: date_range)
      all_status_b2b = B2bOrder.where(created_at: date_range)

      if payment_filter == "prepaid"
        all_status_b2c = all_status_b2c.where.not(payment_method: "cod")
        all_status_b2b = all_status_b2b.where.not(payment_method: "cod")
      elsif payment_filter == "postpaid"
        all_status_b2c = all_status_b2c.where(payment_method: "cod")
        all_status_b2b = all_status_b2b.where(payment_method: "cod")
      end

      if channel_filter == "b2c"
        all_status_b2b = B2bOrder.none
      elsif channel_filter == "b2b"
        all_status_b2c = Order.none
        all_status_b2b = all_status_b2b.where("source_type IS NULL OR source_type != 'WholesalerPost'")
      elsif channel_filter == "wholesale"
        all_status_b2c = Order.none
        all_status_b2b = all_status_b2b.where(source_type: "WholesalerPost")
      end

      # Orders by status across all statuses
      b2c_by_status = all_status_b2c.group(:status).count
      b2b_by_status = all_status_b2b.group(:status).count
      orders_by_status = b2c_by_status.merge(b2b_by_status) { |_k, a, b| a + b }

      # Payment method breakdown
      payment_breakdown = build_payment_breakdown(b2c_orders, b2b_orders)

      # Top sellers (dealers by revenue)
      top_sellers = build_top_sellers(date_range)

      data = {
        totalRevenue:    total_revenue,
        totalOrders:     total_orders_count,
        totalProducts:   total_products,
        totalCustomers:  customer_count,
        avgOrderValue:   avg_order_value,
        revenueGrowth:   growth_percentage(previous_revenue, total_revenue),
        ordersGrowth:    growth_percentage(previous_orders_count, total_orders_count),
        usersGrowth:     growth_percentage(prev_total_users, total_users),
        productsGrowth:  growth_percentage(prev_products, total_products),
        users: {
          total:     total_users,
          staff:     staff_count,
          dealers:   dealer_count,
          customers: customer_count
        },
        products: {
          total:    total_products,
          active:   active_products,
          inactive: inactive_products,
          catalog:  catalog_products,
          dealer:   dealer_prods
        },
        revenueTrend:      revenue_trend,
        ordersByStatus:    orders_by_status,
        paymentBreakdown:  payment_breakdown,
        topSellers:        top_sellers,
        topProducts:       top_products_combined(date_range),
        recentOrders:      recent_orders_combined(all_status_b2c, all_status_b2b)
      }

      render json: { success: true, data: data }
    end

    # ─── DEALER DASHBOARD ──────────────────────────────────────────────────────
    def dealer_dashboard
      return render json: { success: false, error: "Access denied" }, status: :forbidden unless current_dealer

      period = params[:period].presence || "monthly"
      date_range = date_range_for(period)
      previous_range = previous_range_for(date_range)

      dealer = current_dealer

      channel_filter = params[:channel].to_s.downcase.presence || "all"
      payment_filter = params[:payment_mode].to_s.downcase.presence || "all"

      ready_statuses = %w[delivered replacement_delivered]

      # Scoped B2C and B2B orders for this dealer
      b2c_orders = Order.where(seller_dealer_id: dealer.id, created_at: date_range, status: ready_statuses)
                        .where("payment_status = 'paid' OR payment_method = 'cod'")
      prev_b2c   = Order.where(seller_dealer_id: dealer.id, created_at: previous_range, status: ready_statuses)
                        .where("payment_status = 'paid' OR payment_method = 'cod'")

      b2b_orders = B2bOrder.where(seller_dealer_id: dealer.id, created_at: date_range, status: ready_statuses)
                           .where("payment_status = 'paid' OR payment_method = 'cod'")
      prev_b2b   = B2bOrder.where(seller_dealer_id: dealer.id, created_at: previous_range, status: ready_statuses)
                           .where("payment_status = 'paid' OR payment_method = 'cod'")

      # Payment filter
      if payment_filter == "prepaid"
        b2c_orders = b2c_orders.where.not(payment_method: "cod")
        prev_b2c   = prev_b2c.where.not(payment_method: "cod")
        b2b_orders = b2b_orders.where.not(payment_method: "cod")
        prev_b2b   = prev_b2b.where.not(payment_method: "cod")
      elsif payment_filter == "postpaid"
        b2c_orders = b2c_orders.where(payment_method: "cod")
        prev_b2c   = prev_b2c.where(payment_method: "cod")
        b2b_orders = b2b_orders.where(payment_method: "cod")
        prev_b2b   = prev_b2b.where(payment_method: "cod")
      end

      # Channel filter
      if channel_filter == "b2c"
        b2b_orders = B2bOrder.none
        prev_b2b   = B2bOrder.none
      elsif channel_filter == "b2b"
        b2c_orders = Order.none
        prev_b2c   = Order.none
        b2b_orders = b2b_orders.where("source_type IS NULL OR source_type != 'WholesalerPost'")
        prev_b2b   = prev_b2b.where("source_type IS NULL OR source_type != 'WholesalerPost'")
      elsif channel_filter == "wholesale"
        b2c_orders = Order.none
        prev_b2c   = Order.none
        b2b_orders = b2b_orders.where(source_type: "WholesalerPost")
        prev_b2b   = prev_b2b.where(source_type: "WholesalerPost")
      end

      b2c_revenue = b2c_orders.sum(:total_amount).to_f
      b2b_revenue = b2b_orders.sum(:total_amount).to_f
      total_revenue = b2c_revenue + b2b_revenue

      prev_b2c_revenue = prev_b2c.sum(:total_amount).to_f
      prev_b2b_revenue = prev_b2b.sum(:total_amount).to_f
      previous_revenue = prev_b2c_revenue + prev_b2b_revenue

      total_orders = b2c_orders.count + b2b_orders.count
      prev_orders = prev_b2c.count + prev_b2b.count

      avg_order_value = total_orders.positive? ? (total_revenue / total_orders).round(2) : 0

      # Inventory / products
      dealer_products = DealerProduct.where(dealer_id: dealer.id)
      total_inventory  = dealer_products.sum(:stock_quantity).to_i
      total_listed     = dealer_products.count
      active_listed    = dealer_products.where(is_active: true).count
      low_stock_count  = dealer_products.where("stock_quantity <= 10 AND stock_quantity > 0").count
      out_of_stock     = dealer_products.where(stock_quantity: 0).count

      prev_products = DealerProduct.where(dealer_id: dealer.id, created_at: ..previous_range.end).count

      # Pending payouts & Total paid out
      pending_payouts = DealerPayout.where(dealer_id: dealer.id, status: %w[pending approved processing]).sum(:amount).to_f rescue 0.0
      total_paid_out = DealerPayout.where(dealer_id: dealer.id, status: "paid").sum(:amount).to_f rescue 0.0

      # All statuses B2C and B2B orders for Recent Orders & Status Breakdown (filtered by channel & payment mode)
      all_status_b2c = Order.where(seller_dealer_id: dealer.id, created_at: date_range)
      all_status_b2b = B2bOrder.where(seller_dealer_id: dealer.id, created_at: date_range)

      if payment_filter == "prepaid"
        all_status_b2c = all_status_b2c.where.not(payment_method: "cod")
        all_status_b2b = all_status_b2b.where.not(payment_method: "cod")
      elsif payment_filter == "postpaid"
        all_status_b2c = all_status_b2c.where(payment_method: "cod")
        all_status_b2b = all_status_b2b.where(payment_method: "cod")
      end

      if channel_filter == "b2c"
        all_status_b2b = B2bOrder.none
      elsif channel_filter == "b2b"
        all_status_b2c = Order.none
        all_status_b2b = all_status_b2b.where("source_type IS NULL OR source_type != 'WholesalerPost'")
      elsif channel_filter == "wholesale"
        all_status_b2c = Order.none
        all_status_b2b = all_status_b2b.where(source_type: "WholesalerPost")
      end

      # Orders by status across all statuses
      b2c_by_status = all_status_b2c.group(:status).count
      b2b_by_status = all_status_b2b.group(:status).count
      orders_by_status = b2c_by_status.merge(b2b_by_status) { |_k, a, b| a + b }

      # Revenue trend
      revenue_trend = build_dealer_revenue_trend(dealer.id, date_range, b2c_orders, b2b_orders)

      # Top products for this dealer
      top_prods = dealer_top_products(dealer.id, date_range)

      # Recent orders across all statuses
      recent_b2c = all_status_b2c.order(created_at: :desc).limit(10).map do |o|
        {
          id: o.order_number,
          order_number: o.order_number,
          customer: Account.find_by(id: o.buyer_id)&.full_name || "Customer",
          amount: o.total_amount.to_f,
          status: o.status,
          date: o.created_at,
          type: "B2C",
          items: (o.order_items.count rescue 1)
        }
      end

      recent_b2b = all_status_b2b.order(created_at: :desc).limit(10).map do |o|
        {
          id: o.reference_number,
          order_number: o.reference_number,
          customer: o.buyer_dealer&.dealer_profile&.business_name || o.buyer_dealer&.full_name || "Dealer",
          amount: o.total_amount.to_f,
          status: o.status,
          date: o.created_at,
          type: "B2B",
          items: (o.b2b_order_items.count rescue 1)
        }
      end

      recent_orders = (recent_b2c + recent_b2b).sort_by { |o| o[:date] }.reverse.first(15)

      data = {
        totalRevenue:   total_revenue,
        totalOrders:    total_orders,
        avgOrderValue:  avg_order_value,
        pendingPayout:  pending_payouts,
        totalPaidOut:   total_paid_out,
        revenueGrowth:  growth_percentage(previous_revenue, total_revenue),
        ordersGrowth:   growth_percentage(prev_orders, total_orders),
        productsGrowth: growth_percentage(prev_products, total_listed),
        inventory: {
          total:       total_inventory,
          listed:      total_listed,
          active:      active_listed,
          lowStock:    low_stock_count,
          outOfStock:  out_of_stock
        },
        ordersByStatus:  orders_by_status,
        revenueTrend:    revenue_trend,
        topProducts:     top_prods,
        recentOrders:    recent_orders
      }

      render json: { success: true, data: data }
    end

    # ─── OTHER ENDPOINTS ───────────────────────────────────────────────────────
    def revenue
      range = date_range_for(params[:period] || "monthly")
      b2c_trend = Order.where(created_at: range).group("DATE(created_at)").sum(:total_amount)
      b2b_trend = B2bOrder.where(created_at: range).group("DATE(created_at)").sum(:total_amount)
      combined = b2c_trend.merge(b2b_trend) { |_key, v1, v2| v1 + v2 }
      render json: { success: true, data: { trend: combined } }
    end

    def orders
      range = date_range_for(params[:period] || "monthly")
      total = Order.where(created_at: range).count + B2bOrder.where(created_at: range).count
      render json: { success: true, data: { total: total } }
    end

    def payments
      range = date_range_for(params[:period] || "monthly")
      b2c_p = Order.where(created_at: range).group(:payment_status).count
      b2b_p = B2bOrder.where(created_at: range).group(:payment_status).count
      combined = b2c_p.merge(b2b_p) { |_key, v1, v2| v1 + v2 }
      render json: { success: true, data: { payment_statuses: combined } }
    end

    def sellers
      return render json: { success: true, data: [] } if current_user_type == "Dealer"

      range = date_range_for(params[:period] || "monthly")
      data = build_top_sellers(range)
      render json: { success: true, data: data }
    end

    def products
      render json: { success: true, data: top_products_combined(date_range_for(params[:period] || "monthly")) }
    end

    def customers
      orders = Order.where(created_at: date_range_for(params[:period] || "monthly")).where(buyer_type: "Account")
      data = orders.group(:buyer_id).count.map { |buyer_id, count| { buyer_id: buyer_id, orders: count } }
      render json: { success: true, data: data }
    end

    def real_time
      today = Time.current.beginning_of_day..Time.current.end_of_day
      orders_count  = Order.where(created_at: today).count + B2bOrder.where(created_at: today).count
      revenue_sum   = Order.where(created_at: today).sum(:total_amount).to_f +
                      B2bOrder.where(created_at: today).sum(:total_amount).to_f
      pending_count = Order.where(created_at: today, payment_status: "pending").count +
                      B2bOrder.where(created_at: today, payment_status: "pending_payment").count

      render json: {
        success: true,
        data: {
          today_orders:     orders_count,
          today_revenue:    revenue_sum,
          pending_payments: pending_count,
          recent_orders:    recent_orders_combined
        },
        timestamp: Time.current
      }
    end

    private

    def validate_date_params
      %w[start_date end_date].each do |key|
        next if params[key].blank?

        parsed = begin
          Time.zone.parse(params[key].to_s)
        rescue ArgumentError
          nil
        end
        next if parsed

        return render json: { success: false, error: "Invalid #{key}: expected a valid date (YYYY-MM-DD)" }, status: :unprocessable_entity
      end
    end

    DEALER_ACTIONS = %w[dealer_dashboard].freeze

    SHARED_DASHBOARD_ACTIONS = %w[dashboard real_time].freeze

    def authorize_analytics_access
      if current_admin
        return if current_admin.can_access?(:analytics, :read)
        return if SHARED_DASHBOARD_ACTIONS.include?(action_name) &&
                  ENV.fetch("ENFORCE_ANALYTICS_PERMISSION_ON_DASHBOARD", "false") != "true"

        return render json: { success: false, error: "You do not have permission to view analytics" }, status: :forbidden
      end
      return if current_dealer && DEALER_ACTIONS.include?(action_name)

      render json: { success: false, error: "Access denied" }, status: :forbidden
    end

    # ─── REVENUE TREND ─────────────────────────────────────────────────────────
    def build_revenue_trend(date_range, b2c_scope = nil, b2b_scope = nil)
      b2c_query = b2c_scope || Order.where(created_at: date_range, status: %w[delivered replacement_delivered]).where("payment_status = 'paid' OR payment_method = 'cod'")
      b2b_query = b2b_scope || B2bOrder.where(created_at: date_range, status: %w[delivered replacement_delivered]).where("payment_status = 'paid' OR payment_method = 'cod'")

      b2c = b2c_query.group("DATE(created_at)").sum(:total_amount)
      b2b = b2b_query.group("DATE(created_at)").sum(:total_amount)

      merged = b2c.merge(b2b) { |_k, a, b| a + b }
      merged.sort.map do |date, amount|
        { date: date.to_s, amount: amount.to_f, label: Date.parse(date.to_s).strftime("%d %b") }
      end
    end

    def build_dealer_revenue_trend(dealer_id, date_range, b2c_scope = nil, b2b_scope = nil)
      b2c_query = b2c_scope || Order.where(seller_dealer_id: dealer_id, created_at: date_range, status: %w[delivered replacement_delivered]).where("payment_status = 'paid' OR payment_method = 'cod'")
      b2b_query = b2b_scope || B2bOrder.where(seller_dealer_id: dealer_id, created_at: date_range, status: %w[delivered replacement_delivered]).where("payment_status = 'paid' OR payment_method = 'cod'")

      b2c = b2c_query.group("DATE(created_at)").sum(:total_amount)
      b2b = b2b_query.group("DATE(created_at)").sum(:total_amount)

      merged = b2c.merge(b2b) { |_k, a, b| a + b }
      merged.sort.map do |date, amount|
        { date: date.to_s, amount: amount.to_f, label: Date.parse(date.to_s).strftime("%d %b") }
      end
    end

    # ─── TOP SELLERS ───────────────────────────────────────────────────────────
    def build_top_sellers(date_range)
      ready_statuses = %w[delivered replacement_delivered]

      b2c_orders = Order.where(created_at: date_range, seller_dealer_id: Dealer.select(:id))
                        .where(status: ready_statuses)
                        .where("payment_status = 'paid' OR payment_method = 'cod'")

      b2b_orders = B2bOrder.where(created_at: date_range)
                           .where(status: ready_statuses)
                           .where("payment_status = 'paid' OR payment_method = 'cod'")

      combined = {}
      payout_service = DealerPayoutService.new

      init_seller_stats = lambda do
        {
          orders: 0, revenue: 0.0, commission: 0.0,
          b2c_orders: 0, b2c_revenue: 0.0, b2c_commission: 0.0,
          b2c_online_orders: 0, b2c_online_revenue: 0.0, b2c_online_commission: 0.0,
          b2c_cod_orders: 0, b2c_cod_revenue: 0.0, b2c_cod_commission: 0.0,
          b2b_orders: 0, b2b_revenue: 0.0, b2b_commission: 0.0,
          b2b_online_orders: 0, b2b_online_revenue: 0.0, b2b_online_commission: 0.0,
          b2b_cod_orders: 0, b2b_cod_revenue: 0.0, b2b_cod_commission: 0.0,
          wholesaler_orders: 0, wholesaler_revenue: 0.0, wholesaler_commission: 0.0,
          wholesaler_online_orders: 0, wholesaler_online_revenue: 0.0, wholesaler_online_commission: 0.0,
          wholesaler_cod_orders: 0, wholesaler_cod_revenue: 0.0, wholesaler_cod_commission: 0.0,
          online_orders: 0, online_revenue: 0.0, online_commission: 0.0,
          cod_orders: 0, cod_revenue: 0.0, cod_commission: 0.0
        }
      end

      b2c_orders.each do |o|
        sid = o.seller_dealer_id
        next if sid.blank?
        combined[sid] ||= init_seller_stats.call
        amt = o.total_amount.to_f
        fin = payout_service.calculate_order_financials(o) rescue nil
        fallback_rate = o.dealer_offer_id.present? ? 0.03 : 0.02
        comm = fin ? fin[:commission_fee].to_f : (amt * fallback_rate).round(2)

        combined[sid][:orders] += 1
        combined[sid][:revenue] += amt
        combined[sid][:commission] += comm
        combined[sid][:b2c_orders] += 1
        combined[sid][:b2c_revenue] += amt
        combined[sid][:b2c_commission] += comm

        if o.payment_method.to_s.downcase == "cod"
          combined[sid][:cod_orders] += 1
          combined[sid][:cod_revenue] += amt
          combined[sid][:cod_commission] += comm
          combined[sid][:b2c_cod_orders] += 1
          combined[sid][:b2c_cod_revenue] += amt
          combined[sid][:b2c_cod_commission] += comm
        else
          combined[sid][:online_orders] += 1
          combined[sid][:online_revenue] += amt
          combined[sid][:online_commission] += comm
          combined[sid][:b2c_online_orders] += 1
          combined[sid][:b2c_online_revenue] += amt
          combined[sid][:b2c_online_commission] += comm
        end
      end

      b2b_orders.includes(
        b2b_order_items: [
          { product_variant: { product: :category } },
          { dealer_product: { product: :category } },
          { wholesaler_post: { product: :category } }
        ]
      ).each do |o|
        sid = o.seller_dealer_id
        next if sid.blank?
        combined[sid] ||= init_seller_stats.call
        amt = o.total_amount.to_f
        fin = payout_service.calculate_order_financials(o) rescue nil
        comm = fin ? fin[:commission_fee].to_f : (amt * 0.01).round(2)
        is_wholesaler = (o.respond_to?(:wholesaler_post_id) && o.wholesaler_post_id.present?) || (o.is_direct_buy? && o.source_type == "WholesalerPost")
        is_cod = o.payment_method.to_s.downcase == "cod"

        combined[sid][:orders] += 1
        combined[sid][:revenue] += amt
        combined[sid][:commission] += comm

        if is_wholesaler
          combined[sid][:wholesaler_orders] += 1
          combined[sid][:wholesaler_revenue] += amt
          combined[sid][:wholesaler_commission] += comm
          if is_cod
            combined[sid][:wholesaler_cod_orders] += 1
            combined[sid][:wholesaler_cod_revenue] += amt
            combined[sid][:wholesaler_cod_commission] += comm
          else
            combined[sid][:wholesaler_online_orders] += 1
            combined[sid][:wholesaler_online_revenue] += amt
            combined[sid][:wholesaler_online_commission] += comm
          end
        else
          combined[sid][:b2b_orders] += 1
          combined[sid][:b2b_revenue] += amt
          combined[sid][:b2b_commission] += comm
          if is_cod
            combined[sid][:b2b_cod_orders] += 1
            combined[sid][:b2b_cod_revenue] += amt
            combined[sid][:b2b_cod_commission] += comm
          else
            combined[sid][:b2b_online_orders] += 1
            combined[sid][:b2b_online_revenue] += amt
            combined[sid][:b2b_online_commission] += comm
          end
        end

        if is_cod
          combined[sid][:cod_orders] += 1
          combined[sid][:cod_revenue] += amt
          combined[sid][:cod_commission] += comm
        else
          combined[sid][:online_orders] += 1
          combined[sid][:online_revenue] += amt
          combined[sid][:online_commission] += comm
        end
      end

      dealers = Dealer.where(id: combined.keys).index_by(&:id)

      combined.sort_by { |_, v| -v[:revenue] }.map do |dealer_id, stats|
        d = dealers[dealer_id]
        next unless d
        {
          id:                           d.id,
          name:                         d.dealer_profile&.business_name.presence || [d.first_name, d.last_name].compact.join(" ").presence || d.dealer_code,
          dealer_code:                  d.dealer_code,
          orders:                       stats[:orders],
          revenue:                      stats[:revenue].round(2),
          commission:                   stats[:commission].round(2),
          b2c_orders:                   stats[:b2c_orders],
          b2c_revenue:                  stats[:b2c_revenue].round(2),
          b2c_commission:               stats[:b2c_commission].round(2),
          b2c_online_orders:            stats[:b2c_online_orders],
          b2c_online_revenue:           stats[:b2c_online_revenue].round(2),
          b2c_online_commission:        stats[:b2c_online_commission].round(2),
          b2c_cod_orders:               stats[:b2c_cod_orders],
          b2c_cod_revenue:              stats[:b2c_cod_revenue].round(2),
          b2c_cod_commission:           stats[:b2c_cod_commission].round(2),
          b2b_orders:                   stats[:b2b_orders],
          b2b_revenue:                  stats[:b2b_revenue].round(2),
          b2b_commission:               stats[:b2b_commission].round(2),
          b2b_online_orders:            stats[:b2b_online_orders],
          b2b_online_revenue:           stats[:b2b_online_revenue].round(2),
          b2b_online_commission:        stats[:b2b_online_commission].round(2),
          b2b_cod_orders:               stats[:b2b_cod_orders],
          b2b_cod_revenue:              stats[:b2b_cod_revenue].round(2),
          b2b_cod_commission:           stats[:b2b_cod_commission].round(2),
          wholesaler_orders:            stats[:wholesaler_orders],
          wholesaler_revenue:           stats[:wholesaler_revenue].round(2),
          wholesaler_commission:        stats[:wholesaler_commission].round(2),
          wholesaler_online_orders:     stats[:wholesaler_online_orders],
          wholesaler_online_revenue:    stats[:wholesaler_online_revenue].round(2),
          wholesaler_online_commission: stats[:wholesaler_online_commission].round(2),
          wholesaler_cod_orders:        stats[:wholesaler_cod_orders],
          wholesaler_cod_revenue:       stats[:wholesaler_cod_revenue].round(2),
          wholesaler_cod_commission:    stats[:wholesaler_cod_commission].round(2),
          online_orders:                stats[:online_orders],
          online_revenue:               stats[:online_revenue].round(2),
          online_commission:            stats[:online_commission].round(2),
          cod_orders:                   stats[:cod_orders],
          cod_revenue:                  stats[:cod_revenue].round(2),
          cod_commission:               stats[:cod_commission].round(2)
        }
      end.compact
    end

    # ─── PAYMENT BREAKDOWN ─────────────────────────────────────────────────────
    def build_payment_breakdown(b2c_orders, b2b_orders)
      b2c_methods = b2c_orders.unscope(:order).group(:payment_method).count
      b2b_methods = b2b_orders.unscope(:order).group(:payment_method).count

      combined = b2c_methods.transform_keys(&:to_s)
      b2b_methods.each do |method, count|
        combined[method.to_s] = (combined[method.to_s] || 0) + count
      end

      total = combined.values.sum.to_f
      combined.sort_by { |_, v| -v }.map do |method, count|
        {
          method:     method.presence || "unknown",
          count:      count,
          percentage: total.positive? ? ((count / total) * 100).round(1) : 0
        }
      end
    end

    # ─── TOP PRODUCTS ──────────────────────────────────────────────────────────
    def top_products_combined(date_range)
      b2c_items = OrderItem.joins(:order, product_variant: :product)
                          .where(orders: { created_at: date_range })
                          .group("products.name")
                          .select("products.name as product_title, SUM(order_items.quantity) as units_total, SUM(order_items.total_price) as revenue_total")
      
      b2b_items = B2bOrderItem.joins(:b2b_order)
                              .joins("INNER JOIN products ON products.id = COALESCE((SELECT dp.product_id FROM dealer_products dp WHERE dp.id = b2b_order_items.dealer_product_id), (SELECT pv.product_id FROM product_variants pv WHERE pv.id = b2b_order_items.product_variant_id))")
                              .where(b2b_orders: { created_at: date_range })
                              .group("products.name")
                              .select("products.name as product_title, SUM(b2b_order_items.quantity) as units_total, SUM(b2b_order_items.total_price) as revenue_total")
      
      combined = {}
      
      b2c_items.each do |item|
        combined[item.product_title] ||= { revenue: 0, units: 0 }
        combined[item.product_title][:revenue] += item.revenue_total.to_f
        combined[item.product_title][:units] += item.units_total.to_i
      end
      
      b2b_items.each do |item|
        combined[item.product_title] ||= { revenue: 0, units: 0 }
        combined[item.product_title][:revenue] += item.revenue_total.to_f
        combined[item.product_title][:units] += item.units_total.to_i
      end
      
      sorted = combined.sort_by { |_, v| -v[:revenue] }.first(5)
      
      if sorted.empty?
        Product.limit(5).map { |p| { name: p.name, revenue: 0.0, units: 0 } }
      else
        sorted.map do |name, data|
          {
            name:    name || "Product",
            revenue: data[:revenue].round(2),
            units:   data[:units]
          }
        end
      end
    end

    def dealer_top_products(dealer_id, date_range)
      b2c_items = OrderItem.joins(:order, product_variant: :product)
                          .where(orders: { created_at: date_range, seller_dealer_id: dealer_id })
                          .where.not(orders: { status: %w[cancelled pending] })
                          .group("products.name")
                          .select("products.name as product_title, SUM(order_items.quantity) as units_total, SUM(order_items.total_price) as revenue_total")
      
      b2b_items = B2bOrderItem.joins(:b2b_order)
                              .joins("INNER JOIN products ON products.id = COALESCE((SELECT dp.product_id FROM dealer_products dp WHERE dp.id = b2b_order_items.dealer_product_id), (SELECT pv.product_id FROM product_variants pv WHERE pv.id = b2b_order_items.product_variant_id))")
                              .where(b2b_orders: { created_at: date_range, seller_dealer_id: dealer_id })
                              .where.not(b2b_orders: { status: %w[cancelled pending_request pending_payment rejected_request expired_request] })
                              .where.not(b2b_orders: { request_status: %w[rejected_request expired_request pending_request] })
                              .group("products.name")
                              .select("products.name as product_title, SUM(b2b_order_items.quantity) as units_total, SUM(b2b_order_items.total_price) as revenue_total")
      
      combined = {}
      
      b2c_items.each do |item|
        combined[item.product_title] ||= { revenue: 0, units: 0 }
        combined[item.product_title][:revenue] += item.revenue_total.to_f
        combined[item.product_title][:units] += item.units_total.to_i
      end
      
      b2b_items.each do |item|
        combined[item.product_title] ||= { revenue: 0, units: 0 }
        combined[item.product_title][:revenue] += item.revenue_total.to_f
        combined[item.product_title][:units] += item.units_total.to_i
      end
      
      sorted = combined.sort_by { |_, v| -v[:revenue] }.first(5)
      
      sorted.map do |name, data|
        {
          name:    name || "Product",
          revenue: data[:revenue].round(2),
          units:   data[:units]
        }
      end
    end

    # ─── RECENT ORDERS (ADMIN) ─────────────────────────────────────────────────
    def recent_orders_combined(b2c_scope = nil, b2b_scope = nil)
      b2c_query = b2c_scope || Order.all
      b2b_query = b2b_scope || B2bOrder.all

      b2c_rows = b2c_query.order(created_at: :desc).limit(15).to_a
      b2c_item_counts = OrderItem.where(order_id: b2c_rows.map(&:id)).group(:order_id).count
      b2c_dealers = Dealer.where(id: b2c_rows.select { |o| o.buyer_type == "Dealer" }.map(&:buyer_id)).index_by(&:id)
      b2c_accounts = Account.where(id: b2c_rows.reject { |o| o.buyer_type == "Dealer" }.map(&:buyer_id)).index_by(&:id)

      b2c = b2c_rows.map do |o|
        buyer = o.buyer_type == "Dealer" ? b2c_dealers[o.buyer_id] : b2c_accounts[o.buyer_id]
        buyer_name = buyer&.full_name || buyer&.email
        {
          id:           o.order_number,
          order_number: o.order_number,
          customer:     buyer_name || "Customer",
          amount:       o.total_amount.to_f,
          status:       o.status,
          date:         o.created_at,
          type:         "B2C",
          items:        b2c_item_counts[o.id].to_i
        }
      end

      b2b_rows = b2b_query.order(created_at: :desc).limit(15).includes(buyer_dealer: :dealer_profile).to_a
      b2b_item_counts = B2bOrderItem.where(b2b_order_id: b2b_rows.map(&:id)).group(:b2b_order_id).count

      b2b = b2b_rows.map do |o|
        buyer_name = o.buyer_dealer&.dealer_profile&.business_name || o.buyer_dealer&.full_name || "Dealer"
        {
          id:           o.reference_number,
          order_number: o.reference_number,
          customer:     buyer_name,
          amount:       o.total_amount.to_f,
          status:       o.status,
          date:         o.created_at,
          type:         "B2B",
          items:        b2b_item_counts[o.id].to_i
        }
      end

      (b2c + b2b).sort_by { |item| item[:date] }.reverse.first(20)
    end

    # ─── DATE HELPERS ──────────────────────────────────────────────────────────
    def safe_parse_time(value)
      return nil if value.blank?

      Time.zone.parse(value.to_s)
    rescue ArgumentError
      nil
    end

    def date_range_for(period)
      if params[:start_date].present? || params[:end_date].present?
        start_t = safe_parse_time(params[:start_date])&.beginning_of_day || 10.years.ago
        end_t = safe_parse_time(params[:end_date])&.end_of_day || Time.current.end_of_day
        return start_t..end_t
      end

      case period.to_s
      when "today"     then Time.current.beginning_of_day..Time.current.end_of_day
      when "weekly"    then 1.week.ago.beginning_of_day..Time.current.end_of_day
      when "quarterly" then 3.months.ago.beginning_of_day..Time.current.end_of_day
      when "yearly"    then 1.year.ago.beginning_of_day..Time.current.end_of_day
      when "all"       then 10.years.ago..Time.current.end_of_day
      else                  1.month.ago.beginning_of_day..Time.current.end_of_day
      end
    end

    def previous_range_for(current_range)
      duration = current_range.end - current_range.begin
      (current_range.begin - duration)..current_range.begin
    end

    def growth_percentage(previous_value, current_value)
      return current_value.positive? ? 100.0 : 0.0 if previous_value.to_f.zero?
      (((current_value.to_f - previous_value.to_f) / previous_value.to_f) * 100).round(2)
    end
  end
end