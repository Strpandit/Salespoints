# Lets the buyer of a still-open B2B request raise the per-unit price they quoted. The new price must sit
# strictly above their current offer and no higher than the listed selling price. Open dealers are told again.
class B2bOrderQuoteService
  def initialize(order:, buyer:, price:)
    @order = order
    @buyer = buyer
    @raw_price = price
  end

  def call
    price = parse_price!

    @order.with_lock do
      validate_order!
      validate_price!(price)
      apply!(price)
    end

    notified = B2bOrderBroadcastService.new(order: @order, actor: @buyer).quote_update_broadcast!
    [@order.reload, notified]
  end

  private

  def parse_price!
    BigDecimal(@raw_price.to_s.strip).round(2)
  rescue ArgumentError, TypeError
    raise StandardError, "Please enter a valid price."
  end

  def validate_order!
    raise StandardError, "Request not found." unless @order.buyer_dealer_id == @buyer.id
    raise StandardError, "This request was placed at the listed price, so there is no offer to increase." unless @order.quote_active?
    raise StandardError, "This request has expired. Please place a new request." if @order.expired?
    raise StandardError, "This request is no longer open, so the price can't be changed." unless @order.pending_request?
    raise StandardError, "You are already offering the full listed price." unless @order.quote_can_increase?
  end

  def validate_price!(price)
    raise StandardError, "Your price must be greater than zero." unless price.positive?
    current = @order.quoted_unit_price
    sell = @order.quote_sell_price
    raise StandardError, "Please enter a price higher than your current offer of ₹#{money(current)}." if price <= current
    raise StandardError, "Your price cannot be higher than the listed price of ₹#{money(sell)}." if price > sell
    raise StandardError, "Your price cannot be lower than ₹#{money(@order.quote_base_price)}." if price < @order.quote_base_price
  end

  def apply!(price)
    subtotal = 0.to_d
    tax = 0.to_d

    @order.b2b_order_items.each do |item|
      pricing = Pricing::PriceCalculator.new(
        variant: item.product_variant,
        quantity: item.quantity,
        user_type: :dealer,
        unit_price_override: price
      ).call
      item.update!(unit_price: pricing[:unit_price], total_price: pricing[:subtotal])
      subtotal += pricing[:subtotal]
      tax += pricing[:gst_amount]
    end

    @order.update!(
      quoted_unit_price: price,
      quote_round: @order.quote_round + 1,
      quote_updated_at: Time.current,
      subtotal_amount: subtotal,
      tax_amount: tax,
      total_amount: subtotal - @order.discount_amount.to_d
    )
  end

  def money(value)
    format("%.2f", value)
  end
end
