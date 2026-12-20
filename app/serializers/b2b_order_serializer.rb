class B2bOrderSerializer < ApplicationSerializer
  attributes :reference_number, :status, :coupon_code, :requested_radius_km, :accepted_at, :cancelled_at,
             :expires_at, :created_at, :buyer_dealer_id, :seller_dealer_id,
             :subtotal_amount, :taxable_amount, :tax_amount, :discount_amount, :total_amount, :total_items,
             :buyer_name, :seller_name, :open_items_count, :accepted_items_count, :latitude, :longitude,
             :payment_method, :payment_status, :request_status, :source_type, :is_direct_buy,
             :payment_link_sent_at, :confirmed_at, :payment_confirmed_at, :shipped_at, :delivered_at,
             :status_note, :payment_token, :billing_address, :shipping_address, :can_cancel, :quote

  has_many :b2b_order_items
  has_one :delivery_confirmation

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

  def total_amount
    object.total_amount.to_f
  end

  def total_items
    object.b2b_order_items.sum(:quantity)
  end

  def buyer_name
    object.buyer_dealer&.dealer_code
  end

  def seller_name
    object.seller_dealer&.dealer_code
  end

  def can_cancel
    return false unless options[:viewer] == :dealer && options[:viewer_id].present?
    return false unless object.buyer_dealer_id == options[:viewer_id]

    BuyerOrderCancellationService.b2b_cancellable?(object)
  end

  # Price-offer details. Only the buyer sees the allowed range (dealer cost .. listed price); sellers only see the offer.
  def quote
    return nil unless object.quote_active?

    base = {
      active: true,
      quoted_price: object.quoted_unit_price.to_f,
      listed_price: object.quote_sell_price.to_f,
      round: object.quote_round,
      updated_at: object.quote_updated_at
    }
    return base unless options[:viewer] == :dealer && options[:viewer_id] == object.buyer_dealer_id

    base.merge(
      min_price: object.quoted_unit_price.to_f,
      max_price: object.quote_sell_price.to_f,
      base_price: object.quote_base_price.to_f,
      can_increase: object.quote_can_increase?
    )
  end

  def open_items_count
    object.b2b_order_items.count { |item| item.status == "open" }
  end

  def accepted_items_count
    object.b2b_order_items.count { |item| item.status == "accepted" }
  end
end
