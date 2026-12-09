module Api
  class DealerPayoutsController < ApplicationController
    def index
      if current_admin.present?
        unless current_admin.super_admin? || current_admin.can_access?(:payouts, :read) || current_admin.can_access?(:orders, :read)
          return render json: { error: "Access denied: You do not have permission to view payout requests." }, status: :forbidden
        end
      end

      filtered = apply_filters(scoped_payouts)
      return if performed?

      per_page = params[:per_page].to_i
      per_page = 20 if per_page <= 0
      per_page = [per_page, 100].min
      payouts = filtered.recent.page(params[:page]).per(per_page)

      summary_meta = {}
      if current_dealer.present?
        summary_meta = DealerPayoutService.new(dealer: current_dealer).summary_balances
      end

      render json: {
        data: DealerPayoutSerializer.render(payouts),
        meta: {
          current_page: payouts.current_page,
          next_page: payouts.next_page,
          prev_page: payouts.prev_page,
          total_pages: payouts.total_pages,
          total_count: payouts.total_count
        }.merge(summary_meta),
        message: "Dealer payouts fetched successfully"
      }, status: :ok
    end

    def summary
      unless current_dealer.present? || current_admin.present?
        return render json: { error: "Unauthorized" }, status: :forbidden
      end

      if current_admin.present?
        unless current_admin.super_admin? || current_admin.can_access?(:payouts, :read) || current_admin.can_access?(:orders, :read)
          return render json: { error: "Access denied: You do not have permission to view dealer payout summaries." }, status: :forbidden
        end
      end

      target_dealer =
        if current_dealer.present?
          current_dealer
        elsif params[:dealer_id].present?
          Dealer.find_by(id: params[:dealer_id])
        end

      return render json: { error: "Dealer not found" }, status: :not_found unless target_dealer

      service = DealerPayoutService.new(dealer: target_dealer)
      data = service.summary_balances

      if current_admin.present?
        eligible = service.eligible_orders
        
        # Build comprehensive order log for dealer (delivered/replacement_delivered)
        ready_statuses = DealerPayoutService::PAYOUT_READY_ORDER_STATUSES
        retail_orders = Order
          .where(seller_dealer_id: target_dealer.id, status: ready_statuses)
          .where("delivered_at IS NOT NULL")
          .order(delivered_at: :desc)
          .limit(50)
        b2b_orders = B2bOrder
          .where(seller_dealer_id: target_dealer.id, status: ready_statuses)
          .where("delivered_at IS NOT NULL")
          .order(delivered_at: :desc)
          .limit(50)

        orders_list = []
        retail_orders.each do |o|
          fallback_rate = o.dealer_offer_id.present? ? 0.03 : 0.02
          fin = service.calculate_order_financials(o) rescue { net_payout_amount: o.total_amount, commission_fee: (o.total_amount * fallback_rate).round(2), commission_rate: fallback_rate, gross_amount: o.total_amount }
          orders_list << {
            id: o.id,
            reference_number: o.order_number,
            order_type: "b2c",
            payment_method: o.payment_method.presence || "online",
            payment_status: o.payment_status,
            status: o.status,
            total_amount: o.total_amount.to_f,
            gross_amount: (fin[:gross_amount] || o.total_amount).to_f,
            commission_fee: fin[:commission_fee].to_f,
            commission_rate: (fin[:commission_rate].to_f * 100).round(2),
            base_commission_fee: fin[:base_commission_fee].to_f,
            commission_gst: fin[:commission_gst].to_f,
            is_accessories: fin[:is_accessories] || false,
            net_payout_amount: fin[:net_payout_amount].to_f,
            buyer_name: o.buyer&.full_name || "Buyer",
            created_at: o.created_at&.iso8601,
            delivered_at: o.delivered_at&.iso8601
          }
        end

        b2b_orders.each do |o|
          fin = service.calculate_order_financials(o) rescue { net_payout_amount: o.total_amount, commission_fee: (o.total_amount * 0.01).round(2), commission_rate: 0.01, gross_amount: o.total_amount }
          otype = o.source_type == "WholesalerPost" ? "wholesale" : "b2b"
          orders_list << {
            id: o.id,
            reference_number: o.reference_number.presence || "B2B-#{o.id}",
            order_type: otype,
            payment_method: o.payment_method.presence || "online",
            payment_status: o.payment_status,
            status: o.status,
            total_amount: o.total_amount.to_f,
            gross_amount: (fin[:gross_amount] || o.total_amount).to_f,
            commission_fee: fin[:commission_fee].to_f,
            commission_rate: (fin[:commission_rate].to_f * 100).round(2),
            base_commission_fee: fin[:base_commission_fee].to_f,
            commission_gst: fin[:commission_gst].to_f,
            is_accessories: fin[:is_accessories] || false,
            net_payout_amount: fin[:net_payout_amount].to_f,
            buyer_name: o.buyer_dealer&.full_name || "Dealer",
            created_at: o.created_at&.iso8601,
            delivered_at: o.delivered_at&.iso8601 || o.created_at&.iso8601
          }
        end

        orders_list.sort_by! { |item| item[:created_at].to_s }.reverse!

        payout_history = target_dealer.dealer_payouts.order(created_at: :desc).limit(30).map do |p|
          {
            id: p.id,
            request_number: p.request_number,
            amount: p.amount.to_f,
            status: p.status,
            payment_reference: p.payment_reference,
            payment_mode: p.payment_mode,
            created_at: p.created_at&.iso8601,
            paid_at: p.paid_at&.iso8601
          }
        end

        pending_cod_payouts = target_dealer.dealer_payouts.where(status: %w[pending approved processing]).select { |p| service.payout_is_cod?(p) }.map do |p|
          {
            id: p.id,
            request_number: p.request_number,
            amount: p.amount.to_f,
            status: p.status,
            created_at: p.created_at&.iso8601,
            selected_orders: (p.metadata || {})["selected_orders"] || []
          }
        end

        data = data.merge(
          eligible_orders: eligible,
          all_orders: orders_list,
          payout_history: payout_history,
          pending_cod_payouts: pending_cod_payouts,
          dealer_name: target_dealer.full_name,
          dealer_code: target_dealer.dealer_code,
          dealer_email: target_dealer.email,
          dealer_phone: target_dealer.phone
        )
      end

      render json: {
        data: data,
        message: "Payout summary fetched successfully"
      }, status: :ok
    end

    def eligible_orders
      return render json: { error: "Dealer only" }, status: :forbidden unless current_dealer.present?

      data = DealerPayoutService.new(dealer: current_dealer).eligible_orders

      render json: {
        data: data,
        message: "Eligible payout orders fetched successfully"
      }, status: :ok
    end

    def create
      return render json: { error: "Dealer only" }, status: :forbidden unless current_dealer.present?

      payout = DealerPayoutService.new(dealer: current_dealer).request!(
        amount: params[:amount],
        note: params[:note],
        order_id: params[:order_id],
        order_type: params[:order_type],
        orders: params[:orders],
        invoice_number: params[:invoice_number],
        gst_invoice: params[:gst_invoice]
      )

      render json: {
        data: DealerPayoutSerializer.render(payout),
        message: "Payout request submitted successfully"
      }, status: :created
    rescue StandardError => e
      render_error(e)
    end

    def update
      payout = scoped_payouts.find_by(id: params[:id])
      return render json: { error: "Payout request not found" }, status: :not_found unless payout

      if current_admin.present?
        unless current_admin.can_access?(:payouts, :write)
          return render json: { error: "Access denied: You do not have permission to update payout requests." }, status: :forbidden
        end

        handle_admin_transition!(payout)
      elsif current_dealer.present?
        handle_dealer_transition!(payout)
      else
        return render json: { error: "Unauthorized" }, status: :forbidden
      end

      render json: {
        data: DealerPayoutSerializer.render(payout.reload),
        message: "Payout request updated successfully"
      }, status: :ok
    rescue StandardError => e
      render_error(e)
    end

    private

    def scoped_payouts
      if current_admin.present?
        DealerPayout.includes(:dealer, :approved_by_admin, :processed_by_admin)
      elsif current_dealer.present?
        current_dealer.dealer_payouts.includes(:approved_by_admin, :processed_by_admin)
      else
        DealerPayout.none
      end
    end

    def apply_filters(scope)
      if params[:status].present? && params[:status] != "all"
        scope = scope.where(status: params[:status])
      end

      if params[:search].present?
        query = "%#{params[:search].to_s.strip}%"
        scope = scope.joins("LEFT JOIN dealers ON dealers.id = dealer_payouts.dealer_id")
                     .where(
                       "dealer_payouts.request_number ILIKE :q OR " \
                       "dealer_payouts.payment_reference ILIKE :q OR " \
                       "dealers.first_name ILIKE :q OR " \
                       "dealers.last_name ILIKE :q OR " \
                       "dealers.dealer_code ILIKE :q OR "                        "(dealer_payouts.requestable_type = 'Order' AND dealer_payouts.requestable_id IN (SELECT orders.id FROM orders WHERE orders.order_number ILIKE :q)) OR "                        "(dealer_payouts.requestable_type = 'B2bOrder' AND dealer_payouts.requestable_id IN (SELECT b2b_orders.id FROM b2b_orders WHERE b2b_orders.reference_number ILIKE :q)) OR "                        "dealer_payouts.dealer_id IN (SELECT dealer_profiles.dealer_id FROM dealer_profiles WHERE dealer_profiles.business_name ILIKE :q)",
                       q: query
                     )
      end

      start_date = parse_filter_date(params[:start_date], "start_date")
      return nil if performed?
      end_date = parse_filter_date(params[:end_date], "end_date")
      return nil if performed?

      if start_date && end_date && start_date > end_date
        render json: { error: "start_date must not be after end_date" }, status: :unprocessable_entity
        return nil
      end

      scope = scope.where("dealer_payouts.created_at >= ?", start_date.beginning_of_day) if start_date
      scope = scope.where("dealer_payouts.created_at <= ?", end_date.end_of_day) if end_date

      scope
    end

    def parse_filter_date(value, name)
      return nil if value.blank?

      Time.zone.parse(value.to_s) || raise(ArgumentError)
    rescue ArgumentError, TypeError
      render json: { error: "Invalid #{name}: expected a valid date (YYYY-MM-DD)" }, status: :unprocessable_entity
      nil
    end

    def handle_admin_transition!(payout)
      service = DealerPayoutService.new(dealer: payout.dealer)
      action = params[:action_type].to_s

      case action
      when "approve"
        service.approve!(payout: payout, admin: current_admin, note: params[:admin_note])
      when "reject"
        service.reject!(payout: payout, admin: current_admin, note: params[:admin_note])
      when "processing"
        if params[:disburse_via_cashfree].to_s == "true"
          payout = SettlementAndPayoutAutomationService.new.process_cashfree_payout!(
            payout: payout,
            admin: current_admin
          )
        else
          service.mark_processing!(payout: payout, admin: current_admin, note: params[:admin_note])
        end
      when "paid"
        if params[:payment_reference].to_s.strip.blank?
          raise ArgumentError, "Payment reference is required to mark a payout as paid"
        end
        if params[:penalty].present? && !valid_penalty?(params[:penalty])
          raise ArgumentError, "Penalty must be a valid number"
        end
        service.mark_paid!(
          payout: payout,
          admin: current_admin,
          payment_reference: params[:payment_reference].to_s,
          payment_mode: params[:payment_mode].to_s.presence || "neft",
          note: params[:admin_note],
          penalty: params[:penalty],
          adjusted_cod_payout_ids: params[:adjusted_cod_payout_ids]
        )
      when "failed"
        service.mark_failed!(payout: payout, admin: current_admin, note: params[:admin_note])
      else
        raise StandardError, "Invalid admin payout action"
      end
    end

    def valid_penalty?(value)
      num = BigDecimal(value.to_s.strip, exception: false)
      !num.nil? && num.finite?
    end

    def handle_dealer_transition!(payout)
      raise StandardError, "Unauthorized payout request access" unless payout.dealer_id == current_dealer.id

      action = params[:action_type].to_s
      if action == "cancel"
        DealerPayoutService.new(dealer: current_dealer).cancel!(payout: payout)
      else
        raise StandardError, "Invalid dealer payout action"
      end
    end
  end
end
