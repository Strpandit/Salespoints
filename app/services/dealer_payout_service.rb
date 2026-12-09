class DealerPayoutService
  ACTIVE_PAYOUT_STATUSES = %w[pending approved processing paid].freeze
  PAYOUT_READY_ORDER_STATUSES = %w[delivered replacement_delivered].freeze
  PAYOUT_READY_PAYMENT_STATUSES = %w[paid].freeze

  COMMISSION_RATES = {
    b2c: BigDecimal("0.02"),
    offer_mart: BigDecimal("0.03"),
    b2b: BigDecimal("0.01"),
    wholesaler: BigDecimal("0.01")
  }.freeze

  def initialize(dealer: nil)
    @dealer = dealer
  end

  def summary_balances
    cleanup_duplicate_cod_deductions!
    process_cod_commission_deductions!

    online_net_earned, online_commission_total = calculate_online_sales_totals
    cod_gross = calculate_total_gross_cod_sales
    cod_deduction_total = calculate_total_cod_deductions

    total_earnings = [online_net_earned - cod_deduction_total, 0.to_d].max.round(2)

    all_payouts = @dealer.dealer_payouts
    prepaid_payouts = all_payouts.reject { |p| payout_is_cod?(p) }
    postpaid_payouts = all_payouts.select { |p| payout_is_cod?(p) }

    prepaid_pending = prepaid_payouts.select { |p| p.status.in?(%w[pending approved processing]) }.sum(&:amount).to_d.round(2)
    prepaid_paid = prepaid_payouts.select { |p| p.status == "paid" }.sum(&:amount).to_d.round(2)

    postpaid_pending = postpaid_payouts.select { |p| p.status.in?(%w[pending approved processing]) }.sum(&:amount).to_d.round(2)
    postpaid_paid = postpaid_payouts.select { |p| p.status == "paid" }.sum(&:amount).to_d.round(2)
    cod_commission_owed = [cod_deduction_total - postpaid_paid, 0.to_d].max.round(2)

    eligible_rows = eligible_orders
    eligible_online_rows = eligible_rows.select { |r| r[:payment_method].to_s.downcase != "cod" }
    eligible_cod_rows = eligible_rows.select { |r| r[:payment_method].to_s.downcase == "cod" }

    eligible_online_net = eligible_online_rows.sum { |row| BigDecimal(row[:net_payout_amount].to_s) }
    eligible_online_commission = eligible_online_rows.sum { |row| BigDecimal(row[:commission_fee].to_s) }
    eligible_cod_commission = eligible_cod_rows.sum { |row| BigDecimal(row[:commission_fee].to_s) }
    eligible_cod_gross = eligible_cod_rows.sum { |row| BigDecimal(row[:gross_amount].to_s) }

    available_balance = [eligible_online_net, 0.to_d].max.round(2)

    {
      total_earnings: total_earnings.to_f,
      available_balance: available_balance.to_f,
      pending_payout: (prepaid_pending + postpaid_pending).to_f,
      paid_balance: (prepaid_paid + postpaid_paid).to_f,
      prepaid_total_earnings: online_net_earned.to_f,
      prepaid_available_balance: eligible_online_net.to_f,
      prepaid_pending_payout: prepaid_pending.to_f,
      prepaid_paid_balance: prepaid_paid.to_f,
      prepaid_platform_commission: online_commission_total.to_f,
      prepaid_eligible_commission: eligible_online_commission.to_f,
      postpaid_total_earnings: cod_gross.to_f,
      postpaid_commission_owed: cod_commission_owed.to_f,
      postpaid_total_commission: cod_deduction_total.to_f,
      postpaid_available_balance: eligible_cod_commission.to_f,
      postpaid_pending_payout: postpaid_pending.to_f,
      postpaid_paid_balance: postpaid_paid.to_f,
      pending_invoices_cod_count: eligible_cod_rows.length,
      pending_invoices_cod_amount: eligible_cod_commission.to_f,
      pending_invoices_cod_gross: eligible_cod_gross.to_f,
      dealer_status: @dealer.status,
      bank_verified: @dealer.dealer_profile&.bank_verified? || false,
      eligible_orders_count: eligible_rows.length
    }
  end

  def payout_is_cod?(payout)
    mode = (payout.metadata || {})["payout_mode"]
    return true if mode == "postpaid"
    return false if mode == "prepaid"

    selected = (payout.metadata || {})["selected_orders"]
    if selected.is_a?(Array) && selected.any?
      selected.any? { |item| (item["payment_method"] || item[:payment_method]).to_s.downcase == "cod" }
    elsif payout.requestable.present?
      payout.requestable.try(:payment_method).to_s.downcase == "cod"
    else
      false
    end
  end

  def eligible_orders
    claimed_keys = claimed_order_keys

    retail_orders = Order
      .includes(:buyer, :seller_dealer, :return_requests)
      .where(seller_dealer_id: @dealer.id)
      .where(status: PAYOUT_READY_ORDER_STATUSES)
      .where("payment_status = 'paid' OR payment_method = 'cod'")
      .where("delivered_at IS NOT NULL")
      .order(delivered_at: :desc)

    b2b_orders = B2bOrder
      .includes(
        :buyer_dealer,
        :seller_dealer,
        :return_requests,
        b2b_order_items: [
          { product_variant: { product: :category } },
          { dealer_product: { product: :category } },
          { wholesaler_post: { product: :category } }
        ]
      )
      .where(seller_dealer_id: @dealer.id)
      .where(status: PAYOUT_READY_ORDER_STATUSES)
      .where("payment_status = 'paid' OR payment_method = 'cod'")
      .where("delivered_at IS NOT NULL")
      .order(delivered_at: :desc)

    payload = []
    retail_orders.each { |order| append_eligible_order(payload, order, claimed_keys: claimed_keys) }
    b2b_orders.each { |order| append_eligible_order(payload, order, claimed_keys: claimed_keys) }
    payload.sort_by { |row| row[:delivered_at].to_s }.reverse
  end

  def request!(amount: nil, note: nil, order_id: nil, order_type: nil, orders: nil, invoice_number: nil, gst_invoice: nil)
    raise StandardError, "Dealer account must be active to request payout" unless @dealer.active?

    profile = @dealer.dealer_profile
    raise StandardError, "Dealer bank details are incomplete" if profile.blank? || profile.bank_name.blank? || profile.bank_account_number.blank? || profile.ifsc_code.blank?
    raise StandardError, "Please verify your bank account before requesting payout" unless profile.bank_verified?

    target_orders = []

    if orders.present?
      parsed = orders.is_a?(String) ? (JSON.parse(orders) rescue []) : Array(orders)
      raise StandardError, "No orders specified in payout request" if parsed.empty?

      seen_keys = Set.new
      parsed.each do |item|
        item_hash = item.is_a?(Hash) ? item.with_indifferent_access : {}
        oid = item_hash[:order_id] || item_hash[:id]
        otype = item_hash[:order_type] || item_hash[:type]

        ord = find_requestable(order_id: oid, order_type: otype)
        raise StandardError, "Order ##{oid} (#{otype}) not found or does not belong to your account" unless ord.present?

        key = "#{ord.class.name}:#{ord.id}"
        if seen_keys.include?(key)
          raise StandardError, "Duplicate order detected: Order #{request_reference(ord)} is included multiple times in this request"
        end
        seen_keys.add(key)
        target_orders << ord
      end

      # Validate that orders do not mix Prepaid (Online) and Postpaid (COD) payment modes
      payment_modes = target_orders.map { |o| o.try(:payment_method).to_s.downcase == "cod" ? "cod" : "online" }.uniq
      if payment_modes.length > 1
        raise StandardError, "Cannot mix Prepaid (Online) and Postpaid (COD) orders in a single payout request. Please submit separate requests for Online and COD orders."
      end
    elsif order_id.present?
      ord = find_requestable(order_id: order_id, order_type: order_type)
      raise StandardError, "Order ##{order_id} not found or does not belong to your account" unless ord.present?
      target_orders << ord
    end

    # Enforce invoice number validation & uniqueness per dealer
    if invoice_number.present?
      cleaned_inv = invoice_number.to_s.strip
      existing_invoice = @dealer.dealer_payouts
                                .where("LOWER(TRIM(invoice_number)) = ?", cleaned_inv.downcase)
                                .where(status: ACTIVE_PAYOUT_STATUSES)
                                .exists?
      if existing_invoice
        raise StandardError, "Invoice number '#{cleaned_inv}' has already been submitted for an active or completed payout request."
      end
    end

    payout = nil

    Dealer.transaction do
      # Serialise concurrent payout requests for this dealer: eligibility/claimed-order checks below
      # read committed payouts, so without this lock two simultaneous requests can claim the same orders.
      Dealer.lock.find(@dealer.id)
      if invoice_number.present?
        dup_invoice = @dealer.dealer_payouts
                             .where("LOWER(TRIM(invoice_number)) = ?", invoice_number.to_s.strip.downcase)
                             .where(status: ACTIVE_PAYOUT_STATUSES)
                             .exists?
        raise StandardError, "Invoice number '#{invoice_number.to_s.strip}' has already been submitted for an active or completed payout request." if dup_invoice
      end

      if target_orders.any?
        total_gross = 0.to_d
        total_commission = 0.to_d
        total_net_payout = 0.to_d
        order_summaries = []

        target_orders.each do |order|
          validate_requestable_eligibility!(order)
          breakdown = calculate_order_financials(order)

          total_gross += breakdown[:gross_amount]
          total_commission += breakdown[:commission_fee]
          total_net_payout += breakdown[:net_payout_amount]

          order_summaries << {
            order_id: order.id,
            order_type: requestable_type_param(order),
            reference_number: request_reference(order),
            flow_type: requestable_flow(order),
            buyer_name: buyer_name_for(order),
            payment_method: order.try(:payment_method).presence || "online",
            payment_status: order.try(:payment_status) || "paid",
            gross_amount: breakdown[:gross_amount].to_f,
            commission_rate: (breakdown[:commission_rate] * 100).to_f,
            commission_fee: breakdown[:commission_fee].to_f,
            base_commission_fee: breakdown[:base_commission_fee].to_f,
            commission_gst: breakdown[:commission_gst].to_f,
            is_accessories: breakdown[:is_accessories],
            net_payout_amount: breakdown[:net_payout_amount].to_f,
            created_at: order.created_at&.iso8601,
            delivered_at: order.delivered_at&.iso8601
          }
        end

        is_all_cod = target_orders.all? { |o| o.try(:payment_method).to_s.downcase == "cod" }
        payout_amount = is_all_cod ? total_commission.round(2) : total_net_payout.round(2)

        primary_requestable = target_orders.first

        payout = DealerPayout.create!(
          dealer: @dealer,
          requestable: primary_requestable,
          amount: payout_amount,
          bank_name: profile.bank_name,
          bank_account_number: profile.bank_account_number,
          ifsc_code: profile.ifsc_code,
          account_holder_name: profile.account_holder_name.presence || @dealer.full_name.presence || profile.business_name,
          invoice_number: invoice_number.presence,
          admin_note: note,
          metadata: payout_metadata(profile, primary_requestable, invoice_number, note).merge(
            "payout_mode" => is_all_cod ? "postpaid" : "prepaid",
            "is_cod" => is_all_cod,
            "selected_orders" => order_summaries,
            "order_count" => target_orders.length,
            "total_gross" => total_gross.to_f,
            "total_commission" => total_commission.to_f,
            "penalty" => 0.0,
            "net_payout" => total_net_payout.to_f
          )
        )
      else
        value = BigDecimal(amount.to_s).round(2)
        raise StandardError, "Payout amount must be greater than 0" unless value.positive?

        summary = summary_balances
        # Amount-only payouts do not claim orders, so the eligible-order balance never shrinks; deduct
        # earlier amount-only requests explicitly or the same balance could be withdrawn repeatedly.
        already_requested = @dealer.dealer_payouts.where(status: ACTIVE_PAYOUT_STATUSES).select do |p|
          p.requestable_id.blank? && !(p.metadata || {})["selected_orders"].is_a?(Array) && !payout_is_cod?(p)
        end.sum { |p| p.amount.to_d }
        raise StandardError, "Insufficient available balance" if value > BigDecimal(summary[:available_balance].to_s) - already_requested

        payout = DealerPayout.create!(
          dealer: @dealer,
          requestable: nil,
          amount: value,
          bank_name: profile.bank_name,
          bank_account_number: profile.bank_account_number,
          ifsc_code: profile.ifsc_code,
          account_holder_name: profile.account_holder_name.presence || @dealer.full_name.presence || profile.business_name,
          invoice_number: invoice_number.presence,
          admin_note: note,
          metadata: payout_metadata(profile, nil, invoice_number, note)
        )
      end

      payout.gst_invoice.attach(gst_invoice) if gst_invoice.present?
    end

    DealerPayoutNotificationService.request_created!(payout.reload) rescue nil
    payout
  end

  def approve!(payout:, admin:, note: nil)
    raise StandardError, "Only pending payouts can be approved" unless payout.pending?

    payout.update!(
      status: "approved",
      approved_at: Time.current,
      approved_by_admin: admin,
      admin_note: [payout.admin_note, note].compact.join("\n").presence
    )
    DealerPayoutNotificationService.status_updated!(payout.reload, actor: admin) rescue nil
  end

  def reject!(payout:, admin:, note:)
    raise StandardError, "Only pending payouts can be rejected" unless payout.pending?

    payout.update!(
      status: "rejected",
      rejected_at: Time.current,
      approved_by_admin: admin,
      admin_note: [payout.admin_note, note].compact.join("\n").presence
    )
    DealerPayoutNotificationService.status_updated!(payout.reload, actor: admin) rescue nil
  end

  def mark_processing!(payout:, admin:, note: nil)
    raise StandardError, "Only approved payouts can move to processing" unless payout.approved?

    payout.update!(
      status: "processing",
      processing_at: Time.current,
      processed_by_admin: admin,
      admin_note: [payout.admin_note, note].compact.join("\n").presence
    )
    DealerPayoutNotificationService.status_updated!(payout.reload, actor: admin) rescue nil
  end

  def mark_paid!(payout:, admin:, payment_reference:, payment_mode:, note: nil, penalty: 0, adjusted_cod_payout_ids: [])
    raise StandardError, "Only pending, approved or processing payouts can be paid" unless payout.status.in?(%w[pending approved processing])

    penalty_val = BigDecimal(penalty.to_s).round(2)
    penalty_val = 0.to_d if penalty_val.negative?

    Dealer.transaction do
      locked_payout = DealerPayout.lock.find(payout.id)
      # Re-check under the row lock: the pre-lock check above can be stale when two requests
      # (admin double-click, admin + Cashfree webhook) race, which would debit the ledger twice.
      unless locked_payout.status.in?(%w[pending approved processing])
        raise StandardError, "Only pending, approved or processing payouts can be paid"
      end

      locked_dealer = Dealer.lock.find(locked_payout.dealer_id)

      adjusted_cod_total = 0.to_d
      adjusted_cod_payouts = []

      if adjusted_cod_payout_ids.present?
        cod_ids = Array(adjusted_cod_payout_ids).map(&:to_i).reject(&:zero?).uniq - [locked_payout.id]
        adjusted_cod_payouts = locked_dealer.dealer_payouts.lock.where(id: cod_ids, status: %w[pending approved processing]).to_a
        
        adjusted_cod_payouts.each do |cod_p|
          adjusted_cod_total += cod_p.amount.to_d
        end
      end

      gross_payout_amount = locked_payout.amount.to_d
      final_amount = [gross_payout_amount - penalty_val - adjusted_cod_total, 0.to_d].max.round(2)

      disburse_desc = "Payout disbursed for request #{locked_payout.request_number}"
      disburse_desc += " (Penalty deducted: ₹#{penalty_val})" if penalty_val.positive?
      disburse_desc += " (COD Platform Fee Adjusted: ₹#{adjusted_cod_total})" if adjusted_cod_total.positive?

      # Earned-money credit first (same transaction + dealer row lock), so the disbursement debit below
      # nets to zero instead of driving settlement_balance negative. Idempotent per payout; COD fee
      # payouts are never credited. LEDGER_CREDIT_ON_PAYOUT=false restores the old behaviour exactly.
      credit_ledger_for_payout!(locked_payout, locked_dealer, final_amount)

      DealerLedgerService.debit!(
        dealer: locked_dealer,
        amount: final_amount,
        entry_type: "payout_disbursement",
        description: disburse_desc,
        order: locked_payout.requestable.is_a?(Order) ? locked_payout.requestable : nil,
        metadata: payout_ledger_metadata(locked_payout).merge(
          payment_reference: payment_reference,
          payment_mode: payment_mode,
          admin_id: admin.id,
          penalty: penalty_val.to_f,
          cod_adjustment_total: adjusted_cod_total.to_f,
          adjusted_cod_payout_ids: adjusted_cod_payouts.map(&:id)
        )
      )

      combined_note = [
        locked_payout.admin_note,
        note,
        (adjusted_cod_total.positive? ? "Adjusted ₹#{adjusted_cod_total.to_f} from #{adjusted_cod_payouts.length} COD Platform Fee request(s) against this payout." : nil)
      ].compact.join("\n").presence

      locked_payout.update!(
        amount: final_amount,
        status: "paid",
        paid_at: Time.current,
        processing_at: locked_payout.processing_at || Time.current,
        processed_by_admin: admin,
        payment_reference: payment_reference,
        payment_mode: payment_mode,
        admin_note: combined_note,
        metadata: locked_payout.metadata.merge(
          "penalty" => penalty_val.to_f,
          "original_amount" => gross_payout_amount.to_f,
          "cod_adjusted_amount" => adjusted_cod_total.to_f,
          "adjusted_cod_payout_ids" => adjusted_cod_payouts.map(&:id)
        )
      )

      adjusted_cod_payouts.each do |cod_p|
        cod_p_note = [
          cod_p.admin_note,
          "Adjusted ₹#{cod_p.amount.to_f} against Online Payout #{locked_payout.request_number} (UTR: #{payment_reference})"
        ].compact.join("\n").presence

        cod_p.update!(
          status: "paid",
          paid_at: Time.current,
          processing_at: cod_p.processing_at || Time.current,
          processed_by_admin: admin,
          payment_reference: payment_reference.presence || "ADJ-#{locked_payout.request_number}",
          payment_mode: payment_mode.presence || "adjustment",
          admin_note: cod_p_note,
          metadata: (cod_p.metadata || {}).merge(
            "adjusted_against_payout_id" => locked_payout.id,
            "adjusted_against_request_number" => locked_payout.request_number,
            "adjusted_utr" => payment_reference
          )
        )

        DealerPayoutNotificationService.status_updated!(cod_p.reload, actor: admin) rescue nil
      end

      DealerPayoutNotificationService.status_updated!(locked_payout.reload, actor: admin) rescue nil
    end
  end

  def mark_failed!(payout:, admin:, note:)
    # A paid payout already debited the ledger; flipping it to failed here would orphan that debit
    # (and let the same orders be requested again), so only in-flight payouts may fail.
    DealerPayout.transaction do
      locked = DealerPayout.lock.find(payout.id)
      unless locked.status.in?(%w[pending approved processing])
        raise StandardError, "Only pending, approved or processing payouts can be marked failed"
      end

      locked.update!(
        status: "failed",
        processed_by_admin: admin,
        admin_note: [locked.admin_note, note].compact.join("\n").presence
      )
    end
    DealerPayoutNotificationService.status_updated!(payout.reload, actor: admin) rescue nil
  end

  def cancel!(payout:)
    raise StandardError, "Only pending payouts can be cancelled" unless payout.pending?

    payout.update!(
      status: "cancelled",
      cancelled_at: Time.current
    )
    DealerPayoutNotificationService.status_updated!(payout.reload, actor: @dealer) rescue nil
  end

  def calculate_order_financials(order)
    gross = gross_amount_for(order)

    if order.is_a?(B2bOrder)
      items = loaded_b2b_items(order)
      acc_items, non_acc_items = items.partition { |item| item_is_accessories?(item) }

      if acc_items.any? && non_acc_items.any?
        items_sum = items.sum { |i| i.total_price.to_d }
        acc_raw = acc_items.sum { |i| i.total_price.to_d }

        if items_sum.positive?
          acc_gross = (gross * acc_raw / items_sum).round(2)
          non_acc_gross = [gross - acc_gross, 0.to_d].max.round(2)
          acc_rate = accessories_rate_for(acc_gross)
          non_acc_rate = requestable_flow(order) == "wholesaler" ? COMMISSION_RATES[:wholesaler] : COMMISSION_RATES[:b2b]

          acc_base_fee = (acc_gross * acc_rate).round(2)
          non_acc_base_fee = (non_acc_gross * non_acc_rate).round(2)
          base_commission_fee = (acc_base_fee + non_acc_base_fee).round(2)
          commission_gst = (acc_base_fee * BigDecimal("0.18")).round(2)
          total_commission = base_commission_fee + commission_gst
          net_payout = [gross - total_commission, 0.to_d].max.round(2)
          effective_rate = gross.positive? ? (base_commission_fee / gross).round(4) : acc_rate

          return {
            gross_amount: gross,
            commission_rate: effective_rate,
            commission_fee: total_commission,
            base_commission_fee: base_commission_fee,
            commission_gst: commission_gst,
            net_payout_amount: net_payout,
            is_accessories: true
          }
        end
      end

      is_accessories = acc_items.any?
      rate = is_accessories ? accessories_rate_for(gross) : (requestable_flow(order) == "wholesaler" ? COMMISSION_RATES[:wholesaler] : COMMISSION_RATES[:b2b])
    else
      is_accessories = false
      rate = commission_rate_for(order, gross)
    end

    base_commission_fee = (gross * rate).round(2)
    commission_gst = is_accessories ? (base_commission_fee * BigDecimal("0.18")).round(2) : 0.to_d
    total_commission = base_commission_fee + commission_gst
    net_payout = [gross - total_commission, 0.to_d].max.round(2)

    {
      gross_amount: gross,
      commission_rate: rate,
      commission_fee: total_commission,
      base_commission_fee: base_commission_fee,
      commission_gst: commission_gst,
      net_payout_amount: net_payout,
      is_accessories: is_accessories
    }
  end

  LEDGER_CREDIT_KEY_PREFIX = "payout:".freeze

  def self.ledger_credit_on_payout?
    ENV.fetch("LEDGER_CREDIT_ON_PAYOUT", "true").to_s.strip.downcase != "false"
  end

  def self.ledger_credit_key_for(payout)
    "#{LEDGER_CREDIT_KEY_PREFIX}#{payout.id}"
  end

  # True when a settlement credit already exists for this payout.
  def ledger_credit_exists_for_payout?(payout)
    DealerLedgerEntry.where(
      dealer_id: payout.dealer_id,
      direction: "credit",
      entry_type: "order_settlement"
    ).where("metadata ->> 'settlement_credit_key' = ?", self.class.ledger_credit_key_for(payout)).exists?
  end

  # Amount to credit so the payout's debit nets to zero, minus anything OrderSettlementService already
  # credited for the payout's own B2C orders (guards against double-crediting those orders).
  def payout_settlement_credit_amount(payout, debit_amount)
    amount = BigDecimal(debit_amount.to_s).round(2)
    selected = (payout.metadata || {})["selected_orders"]
    order_ids =
      if selected.is_a?(Array) && selected.any?
        selected.filter_map do |item|
          otype = (item["order_type"] || item[:order_type] || "order").to_s.downcase
          next if otype.in?(%w[b2b b2b_order wholesale])

          (item["order_id"] || item[:order_id] || item["id"]).presence
        end
      elsif payout.requestable_type == "Order"
        [payout.requestable_id]
      else
        []
      end
    if order_ids.any?
      already = DealerLedgerEntry.where(
        dealer_id: payout.dealer_id, entry_type: "order_settlement", direction: "credit", order_id: order_ids
      ).where("metadata ->> 'settlement_credit_key' IS NULL").sum(:amount).to_d
      amount -= already
    end
    [amount, 0.to_d].max.round(2)
  end

  # Validates a payout that is about to be disbursed (Cashfree) against the same "live available"
  # figures request! validated it against (eligible order earnings), NOT against the ledger
  # settlement_balance (which is never credited for new orders, so it cannot back a payout).
  # Read-only: does not touch the ledger.
  def ensure_requestable_payout_amount!(payout:, dealer: nil)
    dealer ||= @dealer
    service = dealer == @dealer ? self : self.class.new(dealer: dealer)
    service.send(:validate_payout_amount_against_live_earnings!, payout)
    true
  end

  def claimed_order_keys
    keys = Set.new

    active_payouts = @dealer.dealer_payouts.where(status: ACTIVE_PAYOUT_STATUSES)
    active_payouts.each do |p|
      if p.requestable_id.present?
        type_key = p.requestable_type == "Order" ? "order" : "b2b_order"
        keys.add("#{type_key}:#{p.requestable_id}")
      end

      selected = (p.metadata || {})["selected_orders"]
      if selected.is_a?(Array)
        selected.each do |item|
          oid = item["order_id"] || item[:order_id] || item["id"]
          otype = (item["order_type"] || item[:order_type] || "order").to_s.downcase
          otype_key = otype.in?(%w[b2b b2b_order wholesale]) ? "b2b_order" : "order"
          keys.add("#{otype_key}:#{oid}") if oid.present?
        end
      end
    end

    keys
  end

  def find_active_payout_for_order(requestable)
    return nil if requestable.blank?

    oid = requestable.id
    otype = requestable.is_a?(Order) ? "order" : "b2b_order"
    full_type = requestable.class.name

    # 1. Direct polymorphic match
    direct = @dealer.dealer_payouts.where(
      requestable_type: full_type,
      requestable_id: oid,
      status: ACTIVE_PAYOUT_STATUSES
    ).first
    return direct if direct.present?

    # 2. Check JSONB metadata array of selected_orders
    json_candidates = @dealer.dealer_payouts.where(status: ACTIVE_PAYOUT_STATUSES)
                             .where("metadata -> 'selected_orders' IS NOT NULL")
    json_candidates.find do |p|
      orders = (p.metadata || {})["selected_orders"] || []
      orders.any? do |item|
        item_id = item["order_id"] || item[:order_id] || item["id"]
        item_type = (item["order_type"] || item[:order_type] || "order").to_s.downcase
        item_type_normalized = item_type.in?(%w[b2b b2b_order wholesale]) ? "b2b_order" : "order"

        item_id.to_i == oid.to_i && item_type_normalized == otype
      end
    end
  end

  def active_payout_exists_for?(requestable)
    find_active_payout_for_order(requestable).present?
  end

  def validate_requestable_eligibility!(requestable)
    eligibility = payout_eligibility_for(requestable)
    unless eligibility[:eligible]
      ref = request_reference(requestable)
      existing = find_active_payout_for_order(requestable)
      if existing.present?
        status_text = existing.status == "paid" ? "has already been paid" : "has already been requested in payout #{existing.request_number} (#{existing.status.upcase})"
        raise StandardError, "Order #{ref} #{status_text} and cannot be requested again."
      else
        raise StandardError, "Order #{ref} is not eligible for payout: #{eligibility[:reason]}"
      end
    end
  end

  private

  PAYOUT_AMOUNT_TOLERANCE = BigDecimal("0.01")

  def validate_payout_amount_against_live_earnings!(payout)
    amount = payout.amount.to_d.round(2)
    raise StandardError, "Payout amount must be greater than 0" unless amount.positive?
    raise StandardError, "COD platform fee payouts cannot be disbursed via Cashfree" if payout_is_cod?(payout)

    selected = (payout.metadata || {})["selected_orders"]
    if selected.is_a?(Array) && selected.any?
      # Order-based payout: amount was the net of the selected orders at request time.
      available = selected_orders_net_amount(selected)
    elsif payout.requestable.present?
      available = selected_orders_net_amount([{ "order_id" => payout.requestable_id, "order_type" => (payout.requestable.is_a?(Order) ? "order" : "b2b_order") }])
    else
      # Amount-only payout: same rule request! applies (eligible online net minus earlier amount-only requests).
      eligible_online_net = eligible_orders
        .select { |r| r[:payment_method].to_s.downcase != "cod" }
        .sum { |r| BigDecimal(r[:net_payout_amount].to_s) }
      other_requested = @dealer.dealer_payouts.where(status: ACTIVE_PAYOUT_STATUSES).where.not(id: payout.id).select do |p|
        p.requestable_id.blank? && !(p.metadata || {})["selected_orders"].is_a?(Array) && !payout_is_cod?(p)
      end.sum { |p| p.amount.to_d }
      available = [eligible_online_net, 0.to_d].max.round(2) - other_requested
    end

    if amount > available + PAYOUT_AMOUNT_TOLERANCE
      raise StandardError, "Dealer available payout amount is insufficient"
    end

    true
  end

  def selected_orders_net_amount(selected)
    total = 0.to_d
    selected.each do |item|
      item = item.respond_to?(:with_indifferent_access) ? item.with_indifferent_access : {}
      oid = item[:order_id] || item[:id]
      otype = (item[:order_type] || item[:type] || "order").to_s.downcase
      order = otype.in?(%w[b2b b2b_order wholesale]) ? B2bOrder.find_by(id: oid) : Order.find_by(id: oid)
      raise StandardError, "Order ##{oid} for this payout was not found" if order.blank?
      raise StandardError, "Order #{request_reference(order)} does not belong to this dealer" unless order.seller_dealer_id == @dealer.id
      raise StandardError, "Order #{request_reference(order)} is no longer payable" unless order.status.to_s.in?(PAYOUT_READY_ORDER_STATUSES) && order.payment_status.to_s.in?(PAYOUT_READY_PAYMENT_STATUSES)

      total += calculate_order_financials(order)[:net_payout_amount]
    end
    total.round(2)
  end

  def cleanup_duplicate_cod_deductions!
    entries = DealerLedgerEntry
      .where(dealer_id: @dealer.id, entry_type: "cod_commission_deduction")
      .order(:id)
      .to_a

    return if entries.empty?

    grouped = entries.group_by do |entry|
      meta = entry.metadata || {}
      ref = entry.order&.order_number || meta["reference_number"] || meta[:reference_number]
      oid = entry.order_id || meta["order_id"] || meta[:order_id]
      req_type = meta["requestable_type"] || meta[:requestable_type] || (entry.order_id.present? ? "Order" : "B2bOrder")
      "#{req_type}-#{oid}-#{ref}"
    end

    grouped.each do |_key, group_entries|
      next if group_entries.length <= 1

      duplicate_entries = group_entries[1..-1]

      duplicate_entries.each do |dup|
        amount_to_refund = dup.amount.to_d
        Dealer.transaction do
          locked_dealer = Dealer.lock.find(@dealer.id)
          # Re-check under the dealer lock: a concurrent GET may already have removed (and refunded)
          # this duplicate; without this the balance would be credited twice.
          locked_dup = DealerLedgerEntry.lock.find_by(id: dup.id)
          next if locked_dup.nil?

          new_balance = (locked_dealer.settlement_balance.to_d + amount_to_refund).round(2)
          locked_dealer.update!(settlement_balance: new_balance)
          locked_dup.destroy!
        end
      end
    end
  end

  def process_cod_commission_deductions!
    cod_orders = Order
      .where(seller_dealer_id: @dealer.id)
      .where(status: PAYOUT_READY_ORDER_STATUSES)
      .where(payment_method: "cod")
      .where("delivered_at IS NOT NULL")

    b2b_cod_orders = B2bOrder
      .where(seller_dealer_id: @dealer.id)
      .where(status: PAYOUT_READY_ORDER_STATUSES)
      .where(payment_method: "cod")
      .where("delivered_at IS NOT NULL")

    all_orders = cod_orders.to_a + b2b_cod_orders.to_a
    return if all_orders.empty?

    Dealer.transaction do
      locked_dealer = Dealer.lock.find(@dealer.id)

      all_orders.each do |order|
        ref = request_reference(order)
        already_deducted = DealerLedgerEntry.where(
          dealer_id: locked_dealer.id,
          entry_type: "cod_commission_deduction"
        ).where(
          "order_id = ? OR metadata ->> 'order_id' = ? OR metadata ->> 'reference_number' = ?",
          (order.is_a?(Order) ? order.id : nil),
          order.id.to_s,
          ref
        ).exists?

        next if already_deducted

        breakdown = calculate_order_financials(order)
        deduction_total = breakdown[:commission_fee]

        next if deduction_total <= 0

        DealerLedgerService.debit!(
          dealer: locked_dealer,
          amount: deduction_total,
          entry_type: "cod_commission_deduction",
          description: "COD Platform Commission deduction for order #{ref}",
          order: order.is_a?(Order) ? order : nil,
          metadata: {
            order_id: order.id,
            reference_number: ref,
            requestable_type: order.class.name,
            payment_method: "cod",
            gross_amount: breakdown[:gross_amount].to_f,
            commission_fee: breakdown[:commission_fee].to_f
          }
        )
      end
    end
  end

  def calculate_online_sales_totals
    online_orders = Order
      .where(seller_dealer_id: @dealer.id)
      .where(status: PAYOUT_READY_ORDER_STATUSES)
      .where(payment_status: PAYOUT_READY_PAYMENT_STATUSES)
      .where.not(payment_method: "cod")
      .where("delivered_at IS NOT NULL")

    b2b_orders = B2bOrder
      .where(seller_dealer_id: @dealer.id)
      .where(status: PAYOUT_READY_ORDER_STATUSES)
      .where(payment_status: PAYOUT_READY_PAYMENT_STATUSES)
      .where.not(payment_method: "cod")
      .where("delivered_at IS NOT NULL")

    net_total = 0.to_d
    comm_total = 0.to_d
    online_orders.each do |o|
      fin = calculate_order_financials(o)
      net_total += fin[:net_payout_amount]
      comm_total += fin[:commission_fee]
    end
    b2b_orders.includes(
      b2b_order_items: [
        { product_variant: { product: :category } },
        { dealer_product: { product: :category } },
        { wholesaler_post: { product: :category } }
      ]
    ).each do |o|
      fin = calculate_order_financials(o)
      net_total += fin[:net_payout_amount]
      comm_total += fin[:commission_fee]
    end
    [net_total.round(2), comm_total.round(2)]
  end

  def calculate_total_net_online_sales
    calculate_online_sales_totals.first
  end

  def calculate_total_cod_deductions
    cod_orders = Order
      .where(seller_dealer_id: @dealer.id)
      .where(status: PAYOUT_READY_ORDER_STATUSES)
      .where(payment_method: "cod")
      .where("delivered_at IS NOT NULL")

    b2b_cod_orders = B2bOrder
      .where(seller_dealer_id: @dealer.id)
      .where(status: PAYOUT_READY_ORDER_STATUSES)
      .where(payment_method: "cod")
      .where("delivered_at IS NOT NULL")

    total_comm = 0.to_d
    cod_orders.each { |o| total_comm += calculate_order_financials(o)[:commission_fee] }
    b2b_cod_orders.each { |o| total_comm += calculate_order_financials(o)[:commission_fee] }

    ledger_deductions = DealerLedgerEntry
      .where(dealer_id: @dealer.id, entry_type: "cod_commission_deduction")
      .sum(:amount).to_d

    [total_comm, ledger_deductions].max.round(2)
  end

  def append_eligible_order(collection, requestable, claimed_keys: nil)
    eligibility = payout_eligibility_for(requestable, claimed_keys: claimed_keys)
    return unless eligibility[:eligible]

    breakdown = calculate_order_financials(requestable)
    pm = requestable.try(:payment_method).to_s.presence || "online"

    collection << {
      order_id: requestable.id,
      order_type: requestable_type_param(requestable),
      requestable_type: requestable.class.name,
      reference_number: request_reference(requestable),
      flow_type: requestable_flow(requestable),
      buyer_name: buyer_name_for(requestable),
      payment_method: pm,
      is_cod: pm.downcase == "cod",
      gross_amount: breakdown[:gross_amount].to_f,
      commission_rate: (breakdown[:commission_rate] * 100).to_f,
      commission_fee: breakdown[:commission_fee].to_f,
      base_commission_fee: breakdown[:base_commission_fee].to_f,
      commission_gst: breakdown[:commission_gst].to_f,
      is_accessories: breakdown[:is_accessories],
      net_payout_amount: breakdown[:net_payout_amount].to_f,
      status: requestable.status,
      payment_status: requestable.payment_status,
      delivered_at: requestable.delivered_at&.iso8601 || requestable.created_at&.iso8601
    }
  end

  def payout_eligibility_for(requestable, claimed_keys: nil)
    return { eligible: false, reason: "Order not found" } if requestable.blank?
    return { eligible: false, reason: "Unauthorized seller" } unless requestable.try(:seller_dealer_id) == @dealer.id
    return { eligible: false, reason: "Order must be delivered or replacement delivered" } unless requestable.status.to_s.in?(PAYOUT_READY_ORDER_STATUSES)

    is_cod = requestable.try(:payment_method).to_s.downcase == "cod"
    if requestable.try(:refund_status).to_s == "completed" || requestable.payment_status.to_s == "refunded"
      return { eligible: false, reason: "Order has been refunded" }
    end
    unless is_cod || requestable.payment_status.to_s.in?(PAYOUT_READY_PAYMENT_STATUSES)
      return { eligible: false, reason: "Order payment must be verified as paid" }
    end

    return { eligible: false, reason: "Replacement request open" } if replacement_request_open?(requestable)

    if enforce_payout_hold_window?
      hold_until = payout_hold_until(requestable)
      if hold_until.present? && hold_until > Time.current
        return { eligible: false, reason: "Settlement hold period ends on #{hold_until.strftime('%d %b %Y')}" }
      end
    end

    order_key = "#{requestable.is_a?(Order) ? 'order' : 'b2b_order'}:#{requestable.id}"
    is_claimed = claimed_keys ? claimed_keys.include?(order_key) : active_payout_exists_for?(requestable)
    return { eligible: false, reason: "Payout request already exists or order already paid" } if is_claimed

    { eligible: true }
  end

  # Opt-in (ENFORCE_PAYOUT_HOLD_WINDOW=true): orders are payable only after the settlement hold /
  # return window has elapsed. Default (unset/false) keeps today's behaviour.
  def enforce_payout_hold_window?
    ENV["ENFORCE_PAYOUT_HOLD_WINDOW"].to_s.downcase == "true"
  end

  def payout_hold_until(requestable)
    candidates = [requestable.try(:settlement_due_at), requestable.try(:return_window_closes_at)].compact
    return candidates.max if candidates.any?

    delivered = requestable.try(:delivered_at)
    delivered.present? ? delivered + MarketplaceOrderFinancials.settlement_hold_days.days : nil
  end

  def calculate_total_gross_cod_sales
    cod_orders = Order
      .where(seller_dealer_id: @dealer.id)
      .where(status: PAYOUT_READY_ORDER_STATUSES)
      .where(payment_method: "cod")
      .where("delivered_at IS NOT NULL")

    b2b_cod_orders = B2bOrder
      .where(seller_dealer_id: @dealer.id)
      .where(status: PAYOUT_READY_ORDER_STATUSES)
      .where(payment_method: "cod")
      .where("delivered_at IS NOT NULL")

    total = 0.to_d
    cod_orders.each { |o| total += gross_amount_for(o) }
    b2b_cod_orders.each { |o| total += gross_amount_for(o) }
    total.round(2)
  end

  def gross_amount_for(requestable)
    case requestable
    when Order
      [requestable.total_amount.to_d - requestable.try(:refund_amount).to_d, 0.to_d].max.round(2)
    when B2bOrder
      requestable.total_amount.to_d.round(2)
    else
      0.to_d
    end
  end

  def accessories_rate_for(gross)
    if gross < 500
      BigDecimal("0.10")
    elsif gross <= 2000
      BigDecimal("0.07")
    elsif gross <= 7000
      BigDecimal("0.05")
    else
      BigDecimal("0.03")
    end
  end

  def loaded_b2b_items(requestable)
    return [] unless requestable.is_a?(B2bOrder)

    if requestable.b2b_order_items.loaded? || requestable.b2b_order_items.target.any?
      requestable.b2b_order_items.target
    else
      requestable.b2b_order_items.includes(
        product_variant: { product: :category },
        dealer_product: { product: :category },
        wholesaler_post: { product: :category }
      ).to_a
    end
  end

  def commission_rate_for(requestable, gross_val = nil)
    case requestable
    when Order
      requestable.dealer_offer_id.present? ? COMMISSION_RATES[:offer_mart] : COMMISSION_RATES[:b2c]
    when B2bOrder
      if b2b_accessories_order?(requestable)
        gross = gross_val || gross_amount_for(requestable)
        accessories_rate_for(gross)
      else
        flow = requestable_flow(requestable)
        flow == "wholesaler" ? COMMISSION_RATES[:wholesaler] : COMMISSION_RATES[:b2b]
      end
    else
      COMMISSION_RATES[:b2c]
    end
  end

  def b2b_accessories_order?(requestable)
    loaded_b2b_items(requestable).any? { |item| item_is_accessories?(item) }
  end

  def item_is_accessories?(item)
    cat = item.product_variant&.product&.category ||
          item.dealer_product&.product&.category ||
          item.wholesaler_post&.product&.category ||
          item.wholesaler_post&.dealer_product&.product&.category

    return false unless cat

    cat_name = cat.name.to_s.downcase
    cat_slug = cat.slug.to_s.downcase
    cat_name.include?("accessori") || cat_slug.include?("accessori")
  end

  def replacement_request_open?(requestable)
    requestable.return_requests.where(request_type: "replacement", status: ReturnRequest::ACTIVE_STATUSES).exists?
  end

  def find_requestable(order_id:, order_type:)
    return nil if order_id.blank? || order_type.blank?

    case order_type.to_s.downcase
    when "order", "b2c", "retail"
      Order.find_by(id: order_id, seller_dealer_id: @dealer.id)
    when "b2b", "wholesale", "b2b_order"
      B2bOrder.find_by(id: order_id, seller_dealer_id: @dealer.id)
    else
      raise StandardError, "Unsupported order type: #{order_type}"
    end
  end

  def requestable_type_param(requestable)
    requestable.is_a?(Order) ? "order" : "b2b_order"
  end

  def request_reference(requestable)
    case requestable
    when Order then requestable.order_number
    when B2bOrder then requestable.reference_number
    else "N/A"
    end
  end

  def requestable_flow(requestable)
    case requestable
    when Order
      "b2c"
    when B2bOrder
      (requestable.respond_to?(:wholesaler_post_id) && requestable.wholesaler_post_id.present?) || requestable.try(:source_type) == "WholesalerPost" ? "wholesaler" : "b2b"
    else
      "general"
    end
  end

  def buyer_name_for(requestable)
    case requestable
    when Order
      requestable.buyer&.full_name || "Customer"
    when B2bOrder
      requestable.buyer_dealer&.dealer_profile&.business_name || requestable.buyer_dealer&.full_name || "Dealer"
    else
      "Customer"
    end
  end

  def payout_metadata(profile, requestable, invoice_number, note)
    default_address = @dealer.try(:addresses)&.find_by(is_default: true) || @dealer.try(:addresses)&.first
    dealer_city = default_address&.city.presence
    dealer_pincode = @dealer.try(:pincode).presence || default_address&.postal_code.presence

    {
      "dealer_id" => @dealer.id,
      "dealer_code" => @dealer.dealer_code,
      "dealer_name" => @dealer.full_name,
      "dealer_email" => @dealer.email,
      "dealer_phone" => @dealer.phone,
      "business_name" => profile&.business_name,
      "business_email" => profile&.business_email,
      "business_contact_number" => profile&.business_contact_number,
      "city" => dealer_city,
      "pincode" => dealer_pincode,
      "bank_name" => profile&.bank_name,
      "bank_account_number" => profile&.bank_account_number,
      "ifsc_code" => profile&.ifsc_code,
      "account_holder_name" => profile&.account_holder_name.presence || @dealer.full_name.presence || profile&.business_name,
      "invoice_number" => invoice_number,
      "request_note" => note,
      "requestable_reference" => requestable ? request_reference(requestable) : nil,
      "request_flow" => requestable ? requestable_flow(requestable) : "general"
    }.compact
  end

  def credit_ledger_for_payout!(locked_payout, locked_dealer, debit_amount)
    return unless self.class.ledger_credit_on_payout?
    return if payout_is_cod?(locked_payout)
    return if ledger_credit_exists_for_payout?(locked_payout)

    credit_amount = payout_settlement_credit_amount(locked_payout, debit_amount)
    return unless credit_amount.positive?

    DealerLedgerService.credit!(
      dealer: locked_dealer,
      amount: credit_amount,
      entry_type: "order_settlement",
      description: "Settlement credit for payout request #{locked_payout.request_number}",
      order: locked_payout.requestable.is_a?(Order) ? locked_payout.requestable : nil,
      metadata: ledger_credit_metadata(locked_payout, "forward")
    )
  end

  def ledger_credit_metadata(payout, source)
    {
      settlement_credit_key: self.class.ledger_credit_key_for(payout),
      settlement_credit_source: source,
      payout_id: payout.id,
      request_number: payout.request_number
    }
  end

  def payout_ledger_metadata(payout)
    profile = @dealer.dealer_profile
    {
      payout_id: payout.id,
      request_number: payout.request_number,
      dealer_id: @dealer.id,
      dealer_code: @dealer.dealer_code,
      dealer_name: @dealer.full_name,
      dealer_email: @dealer.email,
      dealer_phone: @dealer.phone,
      business_name: profile&.business_name,
      business_contact_number: profile&.business_contact_number,
      amount: payout.amount.to_f,
      bank_name: payout.bank_name,
      bank_account_number: payout.bank_account_number,
      ifsc_code: payout.ifsc_code,
      account_holder_name: payout.account_holder_name
    }.compact
  end
end

