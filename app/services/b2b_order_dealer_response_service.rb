class B2bOrderDealerResponseService
  include Rails.application.routes.url_helpers

  def initialize(order:, dealer:, requested_ids: nil, offer: nil, reason: nil)
    @order = order
    @dealer = dealer
    @requested_ids = Array(requested_ids).map(&:to_i).uniq
    @offer = offer
    @reject_reason = reason.to_s.strip.presence
  end

  def accept!
    result = nil
    ActiveRecord::Base.transaction do
      if @order.is_a?(Order)
        lock_order = Order.lock.find(@order.id)
        result = accept_b2c_order!(lock_order)
      elsif @order.is_a?(B2bOrder)
        lock_order = B2bOrder.lock.find(@order.id)
        result =
          if lock_order.is_direct_buy?
            accept_direct_buy!(lock_order)
          else
            accept_b2b_broadcast!(lock_order)
          end
      else
        raise StandardError, "Invalid order type"
      end
    end

    send_accept_notifications(result)
    PushNotificationService.cancel_ring(result, except_dealer_id: @dealer&.id)

    result
  end

  def reject!
     result = nil
    ActiveRecord::Base.transaction do
      if @order.is_a?(Order)
        lock_order = Order.lock.find(@order.id)
        result = reject_b2c_order!(lock_order)
      elsif @order.is_a?(B2bOrder)
        lock_order = B2bOrder.lock.find(@order.id)
        result = 
          if lock_order.is_direct_buy?
            reject_direct_buy!(lock_order)
          else
            reject_b2b_broadcast!(lock_order)
          end
      else
        raise StandardError, "Invalid order type"
      end
    end

    refund_rejected_order_after_commit!
    send_reject_notifications(result)
    PushNotificationService.cancel_ring(result) if result.respond_to?(:status) && result.status.to_s == "cancelled"

    result
  end

  private

  def accept_b2c_order!(order)
    offer = lock_b2c_request_offer!(order: order)
    ensure_b2c_order_can_be_accepted!(order)

    order.order_items.each do |item|
      deduct_b2c_stock!(item)
    end

    order.update!(
      seller_dealer_id: @dealer.id,
      status: "processing",
      status_note: "Accepted by Salespoint dealer #{@dealer.dealer_code}",
      accepted_at: Time.current
    )

    offer.update!(status: "accepted", responded_at: Time.current, whatsapp_status: "replied")
    close_other_b2c_offers!(order)

    order
  end

  def reject_b2c_order!(order)
    offer = lock_b2c_request_offer!(order: order)
    ensure_b2c_order_can_be_accepted!(order)

    offer.update!(status: "rejected", responded_at: Time.current, whatsapp_status: "replied", delivery_payload: payload_with_reject_reason(offer))

    tracker = OrderBroadcastTracker.find_by(order: order, dealer: @dealer)
    tracker&.update!(status: "rejected")

    answerable_offers = order.order_offers
                             .where(status: "open")
                             .where("expires_at IS NULL OR expires_at > ?", Time.current)

    if order.seller_dealer_id.blank? && !answerable_offers.exists?
      order.update!(
        status: "cancelled",
        status_note: "All sellers rejected the order"
      )
      @refund_after_commit = order
    end

    order
  end

  def payload_with_reject_reason(offer)
    payload = offer.delivery_payload.is_a?(Hash) ? offer.delivery_payload : {}
    return payload if @reject_reason.blank?

    payload.merge("reject_reason" => @reject_reason.first(300), "rejected_by_dealer_id" => @dealer&.id)
  end

  def refund_rejected_order_after_commit!
    order = @refund_after_commit
    @refund_after_commit = nil
    return unless order

    InstantOrderRefundService.process_refund!(order: order, reason: "All sellers rejected the B2C order request")
  rescue StandardError => e
    Rails.logger.error("[B2bOrderDealerResponseService] refund after rejection failed for Order ##{order&.id}: #{e.message}")
  end

  def lock_b2c_request_offer!(order:)
    offer = @offer.present? ? OrderOffer.lock.find(@offer.id) :
            OrderOffer.lock.find_by(order: order, dealer: @dealer, status: "open")
    
    raise StandardError, "You are not authorized to respond" unless offer
    raise StandardError, "This request has already been closed" unless offer.status == "open"
    raise StandardError, "This request has expired" if offer.expired?
    
    offer
  end

  def ensure_b2c_order_can_be_accepted!(order)
    raise StandardError, "Order request expired" if order.expires_at.present? && Time.current > order.expires_at
    raise StandardError, "Order already processed" unless order.status == "pending"
    unless order.payment_method.to_s.downcase == "cod"
      raise StandardError, "Payment not completed" unless order.payment_status == "paid"
    end
    raise StandardError, "Order already has a seller assigned" if order.seller_dealer_id.present?
  end

  def close_other_b2c_offers!(order)
    order.order_offers
         .where.not(id: @offer&.id || 0)
         .where(status: "open")
         .update_all(
           status: "cancelled",
           responded_at: Time.current
         )
    
    order.order_broadcast_trackers
         .where.not(dealer_id: @dealer.id)
         .where(status: "pending")
         .update_all(status: "expired")
  end

  def send_b2c_order_accept_to_seller(order)
    seller = order.seller_dealer
    return if seller.blank?

    buyer = order.buyer
    delivery_location, latitude, longitude = resolve_b2c_delivery_details(order, buyer)

    offer = order.order_offers.find_by(dealer: order.seller_dealer, status: "accepted")
    shipped_token = offer&.shipped_token

    total_amount = order.order_items.sum(:total_price).to_f.round(2).to_s
    phone = buyer.phone.presence || order.shipping_address&.dig("phone")
    buyer_name = buyer.full_name.presence || "Customer"

    MetaWhatsappCloudService.new.send_order_accept(
      to: formatted_phone_for(seller),
      dealer_code: buyer_name,
      phone: formatted_phone(phone, buyer.country_code) || "N/A",
      address: delivery_location,
      order_id: order.order_number,
      payment_mode: order.payment_method.to_s.upcase,
      total_amount: total_amount,
      latitude: latitude.to_s,
      longitude: longitude.to_s,
      location_name: buyer_name,
      shipped_token: shipped_token
    )
  end

  def send_b2c_payment_success_to_buyer(order)
    buyer = order.buyer
    items = order.order_items
    first_item = items.first
    variant = first_item&.product_variant
    product = variant&.product
    phone = buyer.phone.presence || order.shipping_address&.dig("phone")

    MetaWhatsappCloudService.new.send_payment_success(
      to: formatted_phone(phone, buyer.country_code),
      product: product&.name || "Product",
      variant: variant&.variant_sku || "Standard",
      quantity: items.sum(&:quantity).to_s,
      unit_price: first_item&.unit_price.to_f.round(2).to_s,
      total_paid: order.total_amount.to_f.round(2).to_s,
      payment_id: order.payment_method.to_s.upcase,
      order_id: order.order_number
    )
  end

  def create_b2c_buyer_notification(order)
    NotificationService.deliver(
      recipient: order.buyer,
      actor: order.seller_dealer,
      notifiable: order,
      kind: "b2c_order_confirmed",
      title: "✅ Order Confirmed!",
      message: "Your order ##{order.order_number} has been confirmed.",
      visible_in_app: true,
      delivery_channels: { push: true, whatsapp: false, sms: false, email: true, in_app: true },
      payload: {
        order_id: order.order_number,
        seller_dealer_id: order.seller_dealer_id,
        total_amount: order.total_amount.to_f
      }
    )
  end

  def create_b2c_seller_notification(order)
    NotificationService.deliver(
      recipient: order.seller_dealer,
      actor: order.buyer,
      notifiable: order,
      kind: "b2c_order_acceptance_seller",
      title: "✅ You Accepted This Order",
      message: "You accepted order ##{order.order_number} from #{order.buyer.full_name}.",
      visible_in_app: true,
      delivery_channels: { push: true, whatsapp: false, sms: false, email: true, in_app: true },
      payload: {
        order_id: order.order_number,
        buyer_id: order.buyer_id,
        total_amount: order.total_amount.to_f
      }
    )
  end

  def notify_admin_b2c_order_confirmed(order)
    AdminUser.where(is_super_admin: true).find_each do |admin|
      NotificationService.deliver(
        recipient: admin,
        actor: order.buyer,
        notifiable: order,
        kind: "admin_b2c_order_confirmed",
        title: "📦 New B2C Order Confirmed",
        message: "B2C Order ##{order.order_number} confirmed by #{order.buyer.full_name}. Amount: ₹#{order.total_amount}",
        visible_in_app: true,
        delivery_channels: { push: true, whatsapp: false, sms: false, email: true, in_app: true },
        payload: {
          order_id: order.order_number,
          buyer_id: order.buyer_id,
          seller_dealer_id: order.seller_dealer_id,
          total_amount: order.total_amount.to_f
        }
      )
    end
  end

  def notify_b2c_buyer_of_rejection(order)
    buyer = order.buyer
    phone = buyer.phone.presence || order.shipping_address&.dig("phone")
    MetaWhatsappCloudService.new.send_text_message(
      to: formatted_phone(phone, buyer.country_code),
      body: "❌ Your order ##{order.order_number} was rejected. You can try again."
    )
  end

  def accept_b2b_broadcast!(order)
    if order.accepted?
      raise StandardError, "This request has already been accepted by another dealer"
    end

    offer = lock_b2b_request_offer!(order: order)
    ensure_order_can_be_accepted!(order: order)

    open_items = order.b2b_order_items.open_items
    raise StandardError, "No open items available" if open_items.empty?

    @quote_unit_price = order.quote_unit_price_override
    @open_sourcing = order.open_sourcing?
    updated_items = resolve_all_items_for_seller(open_items)
    raise StandardError, "You don't have enough stock to fulfill this order" if updated_items.blank?

    updated_items.each do |item, source, pricing|
      # source is nil when the dealer accepts an open-sourcing request without holding the stock.
      dealer_product_id = source.is_a?(WholesalerPost) ? source.dealer_product_id : source&.id

      item.update!(
        dealer_product_id: dealer_product_id,
        status: "accepted",
        responded_at: Time.current,
        unit_price: pricing[:unit_price],
        total_price: pricing[:subtotal]
      )
    end

    order.mark_accepted!(@dealer)
    order.recalculate_totals!

    accepted_tracker = DealerBroadcastTracker.find_by!(b2b_order: order, dealer: @dealer)

    accepted_tracker.mark_accepted!
    DealerBroadcastTracker
      .for_order(order.id)
      .pending
      .where.not(id: accepted_tracker.id)
      .update_all(status: "expired")
    # DealerBroadcastTracker.for_order(order.id).update_all(status: "accepted")
    close_other_b2b_offers!(order)

    offer.update!(status: "accepted", responded_at: Time.current, whatsapp_status: "replied")

    order
  end

  def reject_b2b_broadcast!(order)
    offer = lock_b2b_request_offer!(order: order)

    if order.accepted?
      raise StandardError, "This request has already been accepted by another dealer"
    end

    ensure_order_can_be_accepted!(order: order)

    offer.update!(
      status: "rejected",
      responded_at: Time.current,
      whatsapp_status: "replied",
      delivery_payload: payload_with_reject_reason(offer)
    )

    tracker = DealerBroadcastTracker.find_by(b2b_order: order, dealer: @dealer)
    tracker&.update!(status: "rejected")

    trackers = DealerBroadcastTracker.for_order(order.id)
    nobody_left = trackers.exists? && !trackers.pending.exists?
    widest_radius_reached = order.current_broadcast_radius.to_f >= B2bOrderBroadcastService::MAX_RADIUS

    if nobody_left && widest_radius_reached
      order.update!(
        request_status: "rejected_request",
        status: "cancelled",
        rejected_at: Time.current
      )

      close_other_b2b_offers!(order)
      InstantOrderRefundService.process_refund!(order: order, reason: "All sellers rejected the B2B order request")
    end

    order
  end

  def accept_direct_buy!(order)
    offer = lock_b2b_request_offer!(order: order)
    ensure_order_can_be_accepted!(order: order)
    raise StandardError, "Order is not in pending request" unless order.pending_request?

    order = B2bOrder.lock.find(order.id)

    order.b2b_order_items.each do |item|
      deduct_b2b_stock!(item)

      item.update!(
        status: "accepted",
        responded_at: Time.current
      )
    end

    order.update!(
      status: "confirmed",
      request_status: "accepted_request",
      confirmed_at: Time.current,
      accepted_at: Time.current
    )

    offer.reload
    offer.update!(status: "accepted", responded_at: Time.current, whatsapp_status: "replied")
    close_other_b2b_offers!(order)

    order.reload

    order
  end

  def reject_direct_buy!(order)
    offer = lock_b2b_request_offer!(order: order)
    ensure_order_can_be_accepted!(order: order)

    raise StandardError, "Order is not in pending request state" unless order.pending_request?
    order.update!(status: "cancelled", request_status: "rejected_request", rejected_at: Time.current)
    offer.update!(status: "rejected", responded_at: Time.current, whatsapp_status: "replied", delivery_payload: payload_with_reject_reason(offer))

    InstantOrderRefundService.process_refund!(order: order, reason: "Seller rejected direct buy order request")
    order
  end

  def lock_b2b_request_offer!(order:)
    offer = @offer.present? ? B2bOrderOffer.lock.find(@offer.id) :
            B2bOrderOffer.lock.find_by(b2b_order: order, dealer: @dealer, status: "open")

    raise StandardError, "You are not authorized to respond" unless offer
    raise StandardError, "This request has already been closed" unless offer.status == "open"
    raise StandardError, "This request has expired" if offer.expired?

    offer
  end

  def ensure_order_can_be_accepted!(order:)
    raise StandardError, "Order request expired" if order.expires_at.present? && Time.current > order.expires_at
    raise StandardError, "Cannot respond to your own request" if order.buyer_dealer_id == @dealer.id
    raise StandardError, "Order already processed" unless order.pending_request?
  end

  def resolve_all_items_for_seller(items_scope)
    resolved = []

    items_scope.each do |item|
      if item.wholesaler_post_id.present?
        wholesaler_post = WholesalerPost.lock.find(item.wholesaler_post_id)
        dealer_product = wholesaler_post.dealer_product

        unless dealer_product
          Rails.logger.warn "Dealer product missing for wholesaler post #{wholesaler_post.id}"
          return nil
        end

        unless dealer_product&.sellable_in_b2b?
          Rails.logger.warn "Dealer product #{wholesaler_post.dealer_product_id} is not enabled for B2B sale"
          return nil
        end

        unless wholesaler_post.stock_quantity.to_i >= item.quantity.to_i
          Rails.logger.warn "Wholesaler post #{wholesaler_post.id} has insufficient stock"
          return nil
        end

        pricing = Pricing::PriceCalculator.new(
          variant: dealer_product.product_variant,
          quantity: item.quantity,
          user_type: :dealer,
          unit_price_override: @quote_unit_price
        ).call

        resolved << [item, wholesaler_post, pricing]
      else
        dealer_product = @dealer.dealer_products.live.for_b2b.find_by(
          product_variant_id: item.product_variant_id
        )

        stocked = dealer_product.present? && dealer_product.stock_quantity.to_i >= item.quantity.to_i &&
                  (item.product_variant_color_id.blank? || dealer_product.color_stock_for(item.product_variant_color_id) >= item.quantity.to_i)

        if !stocked && @open_sourcing
          # Open sourcing: the dealer arranges this item themselves, so no inventory is linked or deducted.
          resolved << [item, nil, Pricing::PriceCalculator.new(
            variant: item.product_variant,
            quantity: item.quantity,
            user_type: :dealer,
            unit_price_override: @quote_unit_price
          ).call]
          next
        end

        unless dealer_product
          Rails.logger.warn "Dealer #{@dealer.id} doesn't have product variant #{item.product_variant_id}"
          return nil
        end

        unless dealer_product.stock_quantity.to_i >= item.quantity.to_i
          Rails.logger.warn "Dealer #{@dealer.id} doesn't have enough stock for variant #{item.product_variant_id}"
          return nil
        end

        item.update!(
          dealer_product_id: dealer_product.id
        )

        pricing = Pricing::PriceCalculator.new(
          variant: dealer_product.product_variant,
          quantity: item.quantity,
          user_type: :dealer,
          unit_price_override: @quote_unit_price
        ).call

        resolved << [item, dealer_product, pricing]
      end
    end

    resolved
  end

  def close_other_b2b_offers!(order)
    order.b2b_order_offers
         .where.not(id: @offer&.id || 0)
         .where(status: "open")
         .update_all(
           status: "cancelled",
           responded_at: Time.current
         )
  end

  def send_payment_request_template(order)
    buyer = order.buyer_dealer
    items = order.b2b_order_items.accepted_items
    first_item = items.first
    variant = first_item&.product_variant
    product = variant&.product
    
    payment_url = "#{order.payment_token}"
    phone = buyer.phone.presence || order.shipping_address&.dig("phone")
    
    MetaWhatsappCloudService.new.send_payment_request(
      to: formatted_phone(phone, buyer.country_code),
      product: product&.name || "Product",
      variant: variant&.variant_sku || "Standard",
      unit_price: first_item&.unit_price.to_f.round(2).to_s,
      quantity: items.sum(&:quantity).to_s,
      total_amount: order.total_amount.to_f.round(2).to_s,
      payment_url: payment_url
    )

    order.update!(payment_link_sent_at: Time.current)
  end

  def create_buyer_notification(order, status)
    buyer = order.is_a?(B2bOrder) ? order.buyer_dealer : order.buyer
    return unless buyer.present?

    ref_num = order.respond_to?(:reference_number) && order.reference_number.present? ? order.reference_number : order.try(:order_number)

    if status == "accepted"
      title = "✅ Request Accepted!"
      message = "Your request has been accepted. Please complete payment."
      kind = order.is_a?(B2bOrder) ? "b2b_order_accepted" : "b2c_order_accepted"
    else
      title = "❌ Request Rejected"
      message = "Your request has been rejected."
      kind = order.is_a?(B2bOrder) ? "b2b_order_rejected" : "b2c_order_rejected"
    end

    NotificationService.deliver(
      recipient: buyer,
      actor: @dealer,
      notifiable: order,
      kind: kind,
      title: title,
      message: message,
      visible_in_app: true,
      delivery_channels: { push: true, whatsapp: false, sms: false, email: true, in_app: true },
      payload: {
        order_id: ref_num,
        dealer_id: @dealer.id,
        status: status,
        total_amount: order.total_amount.to_f
      }
    )
  end

  def create_seller_acceptance_notification(order)
    NotificationService.deliver(
      recipient: @dealer,
      actor: @dealer,
      notifiable: order,
      kind: "b2b_order_acceptance_confirmation",
      title: "✅ You Accepted This Request",
      message: "You have accepted the request from #{order.buyer_dealer.dealer_code}. Waiting for buyer to complete payment.",
      visible_in_app: true,
      delivery_channels: { push: true, whatsapp: false, sms: false, email: true, in_app: true },
      payload: {
        order_id: order.reference_number,
        buyer_dealer_id: order.buyer_dealer_id,
        total_amount: order.total_amount.to_f
      }
    )
  end

  def notify_buyer_of_rejection(order)
    buyer = order.is_a?(B2bOrder) ? order.buyer_dealer : order.buyer
    phone = buyer.try(:phone).presence || order.shipping_address&.dig("phone") || order.shipping_address&.dig("phone_number")
    return if phone.blank?

    country_code = buyer.try(:country_code) || "+91"
    order_num = order.respond_to?(:reference_number) && order.reference_number.present? ? order.reference_number : order.try(:order_number)

    message = "❌ Your order ##{order_num} has been rejected by the seller. You can try placing a new request."

    MetaWhatsappCloudService.new.send_text_message(
      to: formatted_phone(phone, country_code),
      body: message
    )
  rescue StandardError => e
    Rails.logger.error "notify_buyer_of_rejection failed: #{e.message}"
  end

  def send_payment_success_to_buyer(order)
    B2bOrderPaymentService.new(order_id: order.id, payment_method: order.payment_method)
                          .send(:send_payment_success_to_buyer, order)
  end

  def send_order_accept_to_seller(order)
    seller = order.seller_dealer
    return if seller.blank?

    buyer = order.buyer_dealer
    latitude, longitude, location_name, address = resolve_b2b_delivery_details(order, buyer)

    offer = order.b2b_order_offers.find_by(dealer: order.seller_dealer, status: "accepted")
    shipped_token = offer&.shipped_token

    total_amount = order.b2b_order_items.sum(:total_price).to_f.round(2).to_s
    phone = buyer.phone.presence || order.shipping_address&.dig("phone")
    
    MetaWhatsappCloudService.new.send_order_accept(
      to: formatted_phone_for(seller),
      dealer_code: buyer.dealer_code.to_s,
      phone: formatted_phone(phone, buyer.country_code) || "N/A",
      address: address,
      order_id: order.reference_number,
      payment_mode: order.payment_method.to_s.upcase,
      total_amount: total_amount,
      latitude: latitude.to_s,
      longitude: longitude.to_s,
      location_name: location_name,
      shipped_token: shipped_token
    )
  end

  def create_buyer_acceptance_notification(order)
    NotificationService.deliver(
      recipient: order.buyer_dealer,
      actor: order.seller_dealer,
      notifiable: order,
      kind: "b2b_order_accepted_buyer",
      title: "✅ Order Accepted!",
      message: "Your order #{order.reference_number} has been accepted. Amount: ₹#{order.total_amount}",
      visible_in_app: true,
      delivery_channels: { push: true, whatsapp: false, sms: false, email: true, in_app: true },
      payload: {
        order_id: order.reference_number,
        seller_dealer_id: order.seller_dealer_id,
        total_amount: order.total_amount.to_f
      }
    )
  end

  def notify_admin_order_confirmed(order)
    AdminUser.where(is_super_admin: true).find_each do |admin|
      NotificationService.deliver(
        recipient: admin,
        actor: order.buyer_dealer,
        notifiable: order,
        kind: "admin_b2b_order_confirmed",
        title: "📦 New B2B Order Confirmed",
        message: "B2B Order ##{order.reference_number} confirmed by #{order.buyer_dealer.dealer_code}. Amount: ₹#{order.total_amount}",
        visible_in_app: true,
        delivery_channels: { push: true, whatsapp: false, sms: false, email: true, in_app: true },
        payload: {
          order_id: order.reference_number,
          buyer_dealer_id: order.buyer_dealer_id,
          seller_dealer_id: order.seller_dealer_id,
          total_amount: order.total_amount.to_f,
          payment_method: order.payment_method.to_s.upcase
        }
      )
    end
  end

  def resolve_b2b_delivery_details(order, buyer)
    location_name = "Salespoints Dealer Point #{buyer&.dealer_code.presence || 'N/A'}"
    
    if order.shipping_address.present?
      full_addr = format_address(order.shipping_address)
      if full_addr.present? && full_addr != "Address not available"
        coords = if order.latitude.present? && order.longitude.present?
                   { latitude: order.latitude.to_f, longitude: order.longitude.to_f }
                 else
                   resolve_coordinates_for(order.shipping_address, full_addr)
                 end
        lat = coords&.dig(:latitude) || 28.6139
        lng = coords&.dig(:longitude) || 77.2090
        return [lat.to_f, lng.to_f, location_name, full_addr]
      end
    end

    business_addr = buyer&.dealer_profile&.business_address.presence || "Address not available"
    loc = buyer&.dealer_location
    if loc&.latitude.present? && loc&.longitude.present?
      [loc.latitude.to_f, loc.longitude.to_f, location_name, business_addr]
    else
      coords = (business_addr != "Address not available") ? (GoogleMapsService.instance.geocode(business_addr) rescue nil) : nil
      lat = coords&.dig(:latitude) || 28.6139
      lng = coords&.dig(:longitude) || 77.2090
      [lat.to_f, lng.to_f, location_name, business_addr]
    end
  end

  def resolve_b2c_delivery_details(order, buyer)
    address = order.shipping_address
    
    if address.present?
      full_addr = format_address(address)
      if full_addr.present? && full_addr != "Address not available"
        coords = resolve_coordinates_for(address, full_addr)
        lat = coords&.dig(:latitude) || 28.6139
        lng = coords&.dig(:longitude) || 77.2090
        return [full_addr, lat.to_f, lng.to_f]
      end
    end

    if buyer.respond_to?(:addresses)
      default_address = buyer.addresses.find_by(is_default: true)
      if default_address.present?
        full_addr = [
          default_address.address_line1,
          default_address.city,
          default_address.state,
          default_address.postal_code,
          default_address.country
        ].compact.reject(&:blank?).join(", ")
        
        coords = resolve_coordinates_for(default_address, full_addr)
        lat = coords&.dig(:latitude) || 28.6139
        lng = coords&.dig(:longitude) || 77.2090
        return [full_addr, lat.to_f, lng.to_f]
      end
    end

    ["Customer Location", 28.6139, 77.2090]
  end

  def resolve_coordinates_for(address_obj, full_text)
    lat = address_obj["latitude"].presence || address_obj[:latitude] rescue nil
    lng = address_obj["longitude"].presence || address_obj[:longitude] rescue nil
    return { latitude: lat.to_f, longitude: lng.to_f } if lat.present? && lng.present?

    pincode = address_obj["postal_code"].presence || address_obj[:postal_code] rescue nil
    if pincode.present?
      coords = B2bPincodeAvailabilityService.geocode_pincode(pincode)
      return { latitude: coords[:latitude].to_f, longitude: coords[:longitude].to_f } if coords.present?
    end

    if full_text.present?
      results = Geocoder.search(full_text) rescue []
      if results.any? && results.first.latitude.present?
        return { latitude: results.first.latitude.to_f, longitude: results.first.longitude.to_f }
      end
    end

    nil
  end

  def get_buyer_location(dealer)
    return [28.6139, 77.2090, "Default Location", "Address not available"] if dealer.blank?
    
    location = dealer.dealer_location
    profile = dealer.dealer_profile
    address = profile&.business_address.presence || "Address not available"
    
    if location.present? && location.latitude.present? && location.longitude.present?
      name = "Salespoints Dealer Point #{dealer&.dealer_code.presence || 'N/A'}"
      [location.latitude.to_f, location.longitude.to_f, name, address]
    else
      if address.present? && address != "Address not available"
        results = Geocoder.search(address) rescue []
        if results.any?
          name = "Salespoints Dealer Point #{dealer&.dealer_code.presence || 'N/A'}"
          return [results.first.latitude, results.first.longitude, name, address]
        end
      end
      [28.6139, 77.2090, "Default Location", address]
    end
  end

  def formatted_phone_for(dealer)
    return nil if dealer.phone.blank?
    cc = dealer.country_code.presence || "+91"
    "#{cc}#{dealer.phone}".gsub(/\s+/, "")
  end

  def formatted_phone(phone, country_code = "+91")
    return nil if phone.blank?
    "#{country_code.presence || '+91'}#{phone}".gsub(/\s+/, "")
  end

  def deduct_b2b_stock!(item)
    if item.wholesaler_post_id.present?
      wholesaler_post = WholesalerPost.lock.find(item.wholesaler_post_id)
      wholesaler_post.reserve_stock!(item.quantity)

      if item.dealer_product_id.present?
        dealer_product = DealerProduct.lock.find_by(id: item.dealer_product_id)
        if dealer_product.present?
          if item.product_variant_color_id.present?
            dealer_product.deduct_color_stock!(item.product_variant_color_id, item.quantity)
          elsif dealer_product.stock_quantity.to_i >= item.quantity.to_i
            dealer_product.update!(stock_quantity: dealer_product.stock_quantity - item.quantity)
          end
        end
      end
    elsif item.dealer_product_id.present?
      dealer_product = DealerProduct.lock.find(item.dealer_product_id)
      if item.product_variant_color_id.present?
        dealer_product.deduct_color_stock!(item.product_variant_color_id, item.quantity)
      else
        if dealer_product.stock_quantity.to_i < item.quantity.to_i
          raise StandardError, "Insufficient stock for dealer product #{dealer_product.id}"
        end
        dealer_product.update!(
          stock_quantity: dealer_product.stock_quantity - item.quantity
        )
      end
    else
      raise StandardError, "Cannot deduct stock: no source found for item #{item.id}"
    end
    
    item
  end

  # Row-locks the seller's listing so two orders accepted at once cannot oversell it, and
  # records which listing fulfilled the item (used by settlements, returns and reviews).
  def deduct_b2c_stock!(item)
    dealer_product =
      if item.dealer_product_id.present?
        DealerProduct.lock.find_by(id: item.dealer_product_id, dealer_id: @dealer.id)
      end
    dealer_product ||= DealerProduct.lock
                                    .where(dealer_id: @dealer.id, product_variant_id: item.product_variant_id,
                                           is_active: true, approve_status: "approved", sell_in_b2c: true)
                                    .order(stock_quantity: :desc)
                                    .first

    raise StandardError, "You don't have this product listed for retail sale" unless dealer_product

    if item.product_variant_color_id.present?
      dealer_product.deduct_color_stock!(item.product_variant_color_id, item.quantity)
    else
      if dealer_product.stock_quantity.to_i < item.quantity.to_i
        raise StandardError, "Insufficient stock for this item"
      end
      dealer_product.update!(stock_quantity: dealer_product.stock_quantity - item.quantity)
    end

    item.update!(dealer_product_id: dealer_product.id) if item.dealer_product_id != dealer_product.id
    item
  end

  def format_address(address)
    return "Address not available" if address.blank?
    
    if address.is_a?(Hash) || address.is_a?(ActionController::Parameters)
      parts = []
      parts << address["address_line1"].presence || address[:address_line1]
      parts << address["address_line2"].presence || address[:address_line2]
      parts << address["city"].presence || address[:city]
      parts << address["state"].presence || address[:state]
      parts << address["postal_code"].presence || address[:postal_code]
      parts << address["country"].presence || address[:country]
      return parts.compact.reject(&:blank?).join(", ") if parts.any?
    end
    
    address.to_s
  end

  def send_accept_notifications(order)
    return unless order

    if order.is_a?(Order)

      send_b2c_order_accept_to_seller(order)
      send_b2c_payment_success_to_buyer(order)
      create_b2c_buyer_notification(order)
      create_b2c_seller_notification(order)
      notify_admin_b2c_order_confirmed(order)
      EmailDispatcherService.retail_order_accepted(order)

    elsif order.is_a?(B2bOrder)

      if order.is_direct_buy?

        send_order_accept_to_seller(order)
        send_payment_success_to_buyer(order)
        create_seller_acceptance_notification(order)
        create_buyer_acceptance_notification(order)
        notify_admin_order_confirmed(order)
        if order.payment_status.to_s == "paid"
          EmailDispatcherService.b2b_payment_done(order)
        else
          EmailDispatcherService.b2b_request_accepted(order)
        end

      else

        send_payment_request_template(order)
        create_buyer_notification(order, "accepted")
        create_seller_acceptance_notification(order)
        EmailDispatcherService.b2b_request_accepted(order)

      end
    end
  end

  def send_reject_notifications(order)
    return unless order

    if order.is_a?(Order)

      return unless order.status.to_s == "cancelled"

      notify_buyer_of_rejection(order)
      create_buyer_notification(order, "rejected")
      EmailDispatcherService.retail_order_terminated(order, "rejected")

    elsif order.is_a?(B2bOrder)

      return unless order.status.to_s == "cancelled"

      notify_buyer_of_rejection(order)
      create_buyer_notification(order, "rejected")
      EmailDispatcherService.b2b_order_terminated(order, "rejected")

    end
  end
end
