class OrderSerializer < ApplicationSerializer
  attributes :order_number, :status, :created_at, :placed_at, :coupon_code,
             :payment_method, :payment_status, :billing_address, :shipping_address,
             :status_display, :total_items, :items_count, :subtotal, :subtotal_amount,
             :tax_amount, :shipping_amount, :discount_amount, :total_amount,
             :customer_name, :customer_email, :buyer_name,
             :commission_rate, :commission_amount, :marketplace_fee_amount,
             :seller_settlement_amount, :settlement_status, :settlement_due_at,
             :settled_at, :hold_released_at, :refund_status, :refund_amount,
             :refunded_at, :refund_reason, :return_window_closes_at, :payment_reference,
             :status_note, :shipped_at, :delivered_at, :can_cancel

  has_many :order_items
  has_many :return_requests
  has_one :delivery_confirmation

  def items_count
    items_quantity
  end

  def subtotal_amount
    object.subtotal_amount.to_f
  end

  def taxable_amount
    object.subtotal_amount.to_d - object.tax_amount.to_d
  end

  def tax_amount
    object.tax_amount.to_f
  end

  def discount_amount
    object.discount_amount.to_f
  end

  def shipping_amount
    0
  end

  def total_amount
    object.total_amount.to_f
  end

  def commission_rate
    return nil unless admin_viewer?

    stored = object.commission_rate.to_f
    stored.positive? ? stored : (live_financials ? (live_financials[:commission_rate].to_f * 100).round(2) : 0.0)
  end

  def commission_amount
    return nil unless admin_viewer?

    stored = object.commission_amount.to_f
    stored.positive? ? stored : (live_financials ? live_financials[:commission_fee].to_f : 0.0)
  end

  def marketplace_fee_amount
    admin_viewer? ? object.marketplace_fee_amount.to_f : nil
  end

  def seller_settlement_amount
    return nil unless admin_viewer?

    stored = object.seller_settlement_amount.to_f
    stored.positive? ? stored : (live_financials ? live_financials[:net_payout_amount].to_f : 0.0)
  end

  private

  def live_financials
    @live_financials_cache ||= {}
    key = object.object_id
    return @live_financials_cache[key] if @live_financials_cache.key?(key)

    @live_financials_cache[key] =
      if object.seller_dealer_id.present? && !object.cancelled? && object.payment_status != "failed" && object.refund_status != "completed"
        DealerPayoutService.new.calculate_order_financials(object)
      end
  end

  public

  def settlement_status
    admin_viewer? ? object.settlement_status : nil
  end

  def settlement_due_at
    admin_viewer? ? object.settlement_due_at : nil
  end

  def settled_at
    admin_viewer? ? object.settled_at : nil
  end

  def hold_released_at
    admin_viewer? ? object.hold_released_at : nil
  end

  def refund_amount
    object.refund_amount.to_f
  end

  def total_items
    items_quantity
  end

  def subtotal
    object.subtotal_amount.to_f
  end

  def customer_name
    if object.buyer.respond_to?(:full_name)
      object.buyer.full_name
    elsif object.buyer.respond_to?(:first_name)
      object.buyer.first_name
    else
      "Customer"
    end
  end

  def buyer_name
    buyer = object.buyer

    if buyer.respond_to?(:full_name)
      buyer.full_name
    else
      buyer&.first_name
    end
  end

  def customer_email
    return object.buyer&.email if admin_viewer? || options[:viewer] == :customer

    nil
  end

  def status_display
    object.status.titleize
  end

  # True only for the buyer looking at their own order while no seller has accepted it yet.
  def can_cancel
    viewer = options[:viewer]
    return false unless options[:viewer_id].present? && object.buyer_id == options[:viewer_id]
    return false unless (viewer == :customer && object.buyer_type == "Account") || (viewer == :dealer && object.buyer_type == "Dealer")

    BuyerOrderCancellationService.retail_cancellable?(object)
  end

  private

  # Sum in memory when the items were preloaded (avoids a SUM query per order); otherwise in SQL.
  def items_quantity
    items = object.order_items
    items.loaded? ? items.sum { |item| item.quantity.to_i } : items.sum(:quantity)
  end

  def admin_viewer?
    options[:viewer] == :admin
  end
end
