class B2bDirectOrderService
  COD_LIMIT = PaymentLimits::COD_LIMIT
  INITIAL_RADIUS = 10

  def initialize(buyer:, product_id:, product_variant_id:, product_variant_color_id: nil, quantity:, payment_method: nil, payment_status: "pending", buyer_payment_attempt: nil, pincode: nil, delivery_address: nil, use_business_address: true, quoted_price: nil)
    @buyer = buyer
    @product_id = product_id
    @product_variant_id = product_variant_id
    @product_variant_color_id = product_variant_color_id
    @quantity = quantity.to_i.positive? ? quantity.to_i : 1
    @payment_method = payment_method
    @payment_status = payment_status.to_s.presence || "pending"
    @buyer_payment_attempt = buyer_payment_attempt
    @pincode = pincode.to_s.strip.presence
    @delivery_address = delivery_address
    @use_business_address = use_business_address
    @quoted_price = quoted_price
  end

  def call
    validate!

    delivery_coords = resolve_delivery_coordinates!
    buyer_coords = get_buyer_coordinates

    variant = ProductVariant.find_by(id: @product_variant_id)
    raise StandardError, "Product variant not found" unless variant

    listed_pricing = calculate_pricing(variant)
    quote = resolve_quote(variant, listed_pricing[:unit_price])
    pricing = quote ? calculate_pricing(variant, unit_price_override: quote[:price]) : listed_pricing
    if @payment_method.present? && @payment_method == "cod"
      check_cod_limit(pricing[:total])
    end

    order = nil

    ActiveRecord::Base.transaction do
      order = B2bOrder.create!(
        buyer_dealer_id: @buyer.id,
        seller_dealer_id: nil,
        request_status: "pending_request",
        status: "pending_request",
        requested_at: Time.current,
        requested_radius_km: INITIAL_RADIUS,
        current_broadcast_radius: INITIAL_RADIUS,
        broadcast_attempts: 0,
        latitude: delivery_coords[:latitude],
        longitude: delivery_coords[:longitude],
        subtotal_amount: pricing[:subtotal],
        tax_amount: pricing[:gst_amount],
        discount_amount: 0,
        total_amount: pricing[:total],
        expires_at: 4.hours.from_now,
        payment_method: @payment_method || "cod",
        payment_status: "pending",
        buyer_payment_attempt: @buyer_payment_attempt,
        is_direct_buy: false,
        source_type: "b2b",
        source_id: @product_id,
        open_sourcing: true,
        quoted_unit_price: quote&.dig(:price),
        quote_base_price: quote&.dig(:base),
        quote_sell_price: quote&.dig(:sell),
        quote_round: quote ? 1 : 0,
        quote_updated_at: quote ? Time.current : nil,
        shipping_address: @delivery_address.present? ? @delivery_address.attributes.slice("name", "address_line1", "address_line2", "city", "state", "country", "postal_code", "phone") : {}
      )

      item = B2bOrderItem.create!(
        b2b_order: order,
        product_variant_id: variant.id,
        product_variant_color_id: @product_variant_color_id,
        quantity: @quantity,
        unit_price: pricing[:unit_price],
        total_price: pricing[:subtotal],
        dealer_product_id: nil,
        status: "open"
      )

      broadcast_center = if @use_business_address
          :buyer
        else
          :delivery
        end

      B2bOrderBroadcastService.new(order: order, actor: @buyer, current_radius: INITIAL_RADIUS, broadcast_center: broadcast_center).initial_broadcast!

      BroadcastB2bOrderJob.set(wait: 1.minute).perform_later(order.id)
    end

    order
  end

  private

  def validate!
    raise StandardError, "Product variant is required" if @product_variant_id.blank?
  end

  def resolve_delivery_coordinates!
    if @delivery_address.present?
      latitude = @delivery_address.latitude.to_f
      longitude = @delivery_address.longitude.to_f
      return { latitude: latitude, longitude: longitude } unless latitude.zero? || longitude.zero?

      return geocode_delivery_pincode!(@delivery_address.postal_code)
    end

    location = @buyer.dealer_location
    if location&.latitude.present? && location&.longitude.present?
      return { latitude: location.latitude, longitude: location.longitude }
    end

    geocode_delivery_pincode!(@pincode || @buyer.pincode)
  end

  def geocode_delivery_pincode!(pincode)
    coords = B2bPincodeAvailabilityService.geocode_pincode(pincode)
    raise StandardError, "Unable to locate the delivery address. Please check the address and try again." if coords.blank?

    { latitude: coords[:latitude], longitude: coords[:longitude] }
  end

  def get_buyer_coordinates
    location = @buyer.dealer_location
    if location&.latitude.present? && location&.longitude.present?
      { latitude: location.latitude, longitude: location.longitude }
    else
      address = @buyer.dealer_profile&.business_address
      coords = GoogleMapsService.instance.geocode(address)
      { latitude: coords[:latitude], longitude: coords[:longitude] }
    end
  end

  def calculate_pricing(variant, unit_price_override: nil)
    Pricing::PriceCalculator.new(
      variant: variant,
      quantity: @quantity,
      user_type: :dealer,
      unit_price_override: unit_price_override
    ).call
  end

  # The buyer may quote their own per-unit price anywhere between the dealer cost (base) and the listed
  # selling price (sell). Returns nil when no quote applies (the buyer simply pays the listed price).
  def resolve_quote(variant, sell_price)
    return nil if @quoted_price.to_s.strip.blank?

    price = begin
      BigDecimal(@quoted_price.to_s.strip).round(2)
    rescue ArgumentError, TypeError
      raise StandardError, "Please enter a valid price."
    end
    raise StandardError, "Your price must be greater than zero." unless price.positive?

    sell = sell_price.to_d.round(2)
    base = variant.dealer_price.to_d.round(2)
    return nil if price == sell

    unless base.positive? && base < sell
      raise StandardError, "Price negotiation is not available for this product. Please buy at the MRP."
    end
    raise StandardError, "Your price cannot be lower than ₹#{format('%.2f', base)}." if price < base
    raise StandardError, "Your price cannot be higher than the MRP of ₹#{format('%.2f', sell)}." if price > sell

    { price: price, base: base, sell: sell }
  end

  def check_cod_limit(total)
    if @payment_method == "cod" && total > COD_LIMIT
      raise StandardError, "COD is allowed only up to #{PaymentLimits::COD_LIMIT_LABEL}"
    end
  end
end
