# "Sell": a dealer offers stock to every active dealer inside their service radius with a ringing alert.
#   - The first dealer to accept within RING_SECONDS buys the WHOLE stock: a normal bulk-deal (wholesaler) order is
#     created for them and the usual flow (payment, seller confirmation, WhatsApp, delivery) takes over.
#   - If nobody accepts, the post becomes an ordinary pending bulk deal and goes to admin review.
class QuickSellService
  RING_SECONDS = 30
  CLAIM_GRACE_SECONDS = 3
  ALERT_KIND = "wholesaler_quick_sell".freeze

  class Error < StandardError; end

  class << self
    # Dealers who get the alert: active dealers (not the seller) whose business location is inside the seller's radius.
    def recipients(post)
      origin = post.dealer&.dealer_location
      return [] if origin&.latitude.blank? || origin&.longitude.blank?

      radius = origin.service_radius_km.to_f
      radius = 5.0 unless radius.positive?

      Dealer.active.where(deleted_at: nil).where.not(id: post.dealer_id)
            .joins(:dealer_location)
            .where(dealer_locations: { is_active: true })
            .where.not(dealer_locations: { latitude: nil })
            .where.not(dealer_locations: { longitude: nil })
            .includes(:dealer_location)
            .select do |dealer|
        loc = dealer.dealer_location
        DealerLocation.distance_km(origin.latitude.to_f, origin.longitude.to_f, loc.latitude.to_f, loc.longitude.to_f) <= radius
      end
    end

    # The post is already saved as "broadcasting". Rings everyone, tells the admins and schedules the fallback.
    def start!(post)
      dealers = recipients(post)
      dealers.each { |dealer| notify_recipient(post, dealer) }
      WholesalerPostNotificationService.notify_quick_sell_started!(post, dealers.size)

      if dealers.empty?
        settle!(post.id, force: true)
      else
        QuickSellExpiryJob.set(wait: (RING_SECONDS + CLAIM_GRACE_SECONDS + 1).seconds).perform_later(post.id)
      end
      dealers.size
    end

    # First dealer to accept wins; the row lock makes a second simultaneous accept fail cleanly.
    def claim!(post_id:, dealer:, latitude: nil, longitude: nil)
      order = nil
      post = nil

      ActiveRecord::Base.transaction do
        post = WholesalerPost.lock.find_by(id: post_id)
        raise Error, "This offer is no longer available." unless post
        raise Error, "You cannot accept your own offer." if post.dealer_id == dealer.id
        raise Error, "Another dealer has already accepted this offer." if post.approve_status == "sold"
        raise Error, "This offer has ended." unless post.broadcasting?
        if post.quick_sell_expires_at.blank? || post.quick_sell_expires_at < CLAIM_GRACE_SECONDS.seconds.ago
          raise Error, "This offer has expired."
        end
        unless Notification.exists?(receiver: dealer, notifiable: post, notification_type: ALERT_KIND)
          raise Error, "This offer was not sent to you."
        end

        lat, lng = resolve_coordinates(dealer, latitude, longitude)
        seller = post.dealer
        raise Error, "The seller is unavailable right now." unless seller&.status == "active"

        quantity = post.stock_quantity.to_i
        raise Error, "This offer has no stock left." unless quantity.positive?

        order = B2bWholesalerDirectOrderService.new(
          buyer: dealer,
          seller: seller,
          wholesaler_post: post,
          quantity: quantity,
          latitude: lat,
          longitude: lng,
          requested_radius_km: seller.dealer_location&.service_radius_km,
          payment_method: nil,
          payment_status: "pending"
        ).call

        post.update_columns(approve_status: "sold", quick_sell_order_id: order.id, updated_at: Time.current)
      end

      PushNotificationService.cancel_ring(post, except_dealer_id: dealer.id)
      notify_accepted(post, dealer, order)
      order
    end

    # Fallback when nobody accepted in time (also run by the sweeper if the delayed job was lost).
    def settle!(post_id, force: false)
      post = nil
      ActiveRecord::Base.transaction do
        post = WholesalerPost.lock.find_by(id: post_id)
        return unless post&.broadcasting?
        return if !force && post.quick_sell_expires_at.present? && post.quick_sell_expires_at > Time.current

        post.update!(approve_status: "pending", reviewed_at: nil, reviewed_by_admin: nil, rejection_reason: nil)
      end

      PushNotificationService.cancel_ring(post)
      WholesalerPostNotificationService.notify_created!(post)
      notify_unclaimed(post)
      post
    end

    # The dealer who accepted a Sell never paid (order expired / cancelled / rejected): the post becomes an expired
    # bulk deal again. The seller can re-upload it, which sends it to admin review like any expired post.
    def expire_post_for!(order)
      post = WholesalerPost.find_by(id: order.source_id, quick_sell_order_id: order.id, approve_status: "sold")
      return unless post
      return if order.payment_status == "paid"

      post.update_columns(
        approve_status: "approved",
        reuploaded_at: post.live_duration.ago - 1.minute,
        updated_at: Time.current
      )
      NotificationService.deliver(
        recipient: post.dealer,
        actor: post.dealer,
        notifiable: post,
        kind: "wholesaler_quick_sell_expired",
        title: "Your stock offer expired",
        message: "The dealer who accepted \"#{post.title}\" did not complete the order, so the post has expired. You can re-upload it to send it for review again.",
        visible_in_app: true,
        delivery_channels: { push: true, in_app: true, email: false, whatsapp: false, sms: false },
        payload: { wholesaler_post_id: post.id }
      )
    end

    private

    def resolve_coordinates(dealer, latitude, longitude)
      lat = latitude.presence&.to_f
      lng = longitude.presence&.to_f
      if lat.blank? || lng.blank? || lat.zero? || lng.zero?
        loc = dealer.dealer_location
        lat = loc&.latitude&.to_f
        lng = loc&.longitude&.to_f
      end
      raise Error, "Please set your business location to accept this offer." if lat.blank? || lng.blank? || lat.zero? || lng.zero?

      [lat, lng]
    end

    def notify_recipient(post, dealer)
      origin = post.dealer.dealer_location
      loc = dealer.dealer_location
      distance = DealerLocation.distance_km(origin.latitude.to_f, origin.longitude.to_f, loc.latitude.to_f, loc.longitude.to_f).round(1)
      qty = post.stock_quantity.to_i
      unit = post.price.to_f
      total = (unit * qty).round(2)
      price_text = format("%.2f", unit)

      NotificationService.deliver(
        recipient: dealer,
        actor: post.dealer,
        notifiable: post,
        kind: ALERT_KIND,
        title: "📦 Stock offer nearby",
        message: "#{post.title}: #{qty} unit(s) at ₹#{price_text} each (total ₹#{format('%.2f', total)}). Accept within #{RING_SECONDS} seconds.",
        visible_in_app: true,
        delivery_channels: { push: true, in_app: true, email: false, whatsapp: false, sms: false },
        payload: {
          wholesaler_post_id: post.id,
          post_id: post.id,
          item_name: post.title,
          variant_name: post.modal_no.presence,
          color_name: post.ad_hoc_color.presence,
          quantity: qty,
          price: unit,
          total_amount: total,
          pincode: Array(post.pincodes).first,
          distance_km: distance,
          ring_seconds: RING_SECONDS,
          expires_at: post.quick_sell_expires_at&.iso8601,
          seller_code: "Salespoints India"
        }.compact
      )
    rescue StandardError => e
      Rails.logger.warn("[QuickSellService] could not alert dealer #{dealer&.id} for post #{post&.id}: #{e.message}")
    end

    def notify_accepted(post, buyer, order)
      NotificationService.deliver(
        recipient: post.dealer,
        actor: buyer,
        notifiable: order,
        kind: "wholesaler_quick_sell_accepted",
        title: "✅ Your stock offer was accepted",
        message: "A dealer accepted \"#{post.title}\" (#{order.b2b_order_items.sum(:quantity)} unit(s)). Order ##{order.reference_number} will be confirmed once they complete payment.",
        visible_in_app: true,
        delivery_channels: { push: true, in_app: true, email: true, whatsapp: false, sms: false },
        payload: { order_id: order.reference_number, wholesaler_post_id: post.id, total_amount: order.total_amount.to_f }
      )
      WholesalerPostNotificationService.notify_quick_sell_accepted!(post, order)
    rescue StandardError => e
      Rails.logger.warn("[QuickSellService] accepted notifications failed for post #{post&.id}: #{e.message}")
    end

    def notify_unclaimed(post)
      NotificationService.deliver(
        recipient: post.dealer,
        actor: post.dealer,
        notifiable: post,
        kind: "wholesaler_quick_sell_unclaimed",
        title: "Your stock offer is now a bulk deal",
        message: "No dealer accepted \"#{post.title}\" in #{RING_SECONDS} seconds, so it was submitted for admin review. It goes live in Bulk Deals once approved.",
        visible_in_app: true,
        delivery_channels: { push: true, in_app: true, email: false, whatsapp: false, sms: false },
        payload: { wholesaler_post_id: post.id }
      )
    rescue StandardError => e
      Rails.logger.warn("[QuickSellService] unclaimed notification failed for post #{post&.id}: #{e.message}")
    end
  end
end
