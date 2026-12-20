class B2bOrderItemSerializer < ApplicationSerializer
  attributes :dealer_product_id, :product_variant_id, :quantity, :status, :responded_at,
             :unit_price, :taxable_amount, :gst_percentage, :gst_amount, :total_price, :product_name, :variant_sku, :assigned_dealer_name,
             :media, :product_media, :variant_media, :color, :image_url

  def image_url
    blob = if object.wholesaler_post_id.present?
             object.wholesaler_post&.primary_media_blob
           elsif object.dealer_product_id.present?
             dp = object.dealer_product
             dp&.media&.first&.blob || dp&.product_variant&.media&.first&.blob || dp&.product&.media&.first&.blob
           elsif object.product_variant_id.present?
             pv = object.product_variant
             pv&.media&.first&.blob || pv&.product&.media&.first&.blob
           end
    return nil unless blob
    payload = file_payload(blob)
    payload ? payload[:url] : nil
  rescue => e
    nil
  end

  def pricing
    if object.product_variant.present?
      @pricing ||= Pricing::PriceCalculator.new(
        variant: object.product_variant,
        quantity: object.quantity,
        user_type: :dealer,
        unit_price_override: object.b2b_order&.quote_unit_price_override
      ).call
    elsif object.wholesaler_post&.gst_enabled?
      # Bulk deal with GST: the listed price already includes 18% GST.
      total = object.total_price.to_f
      gst = (total * 18.0 / 118.0).round(2)
      {
        unit_price: object.unit_price.to_f,
        taxable_amount: (total - gst).round(2),
        gst_percentage: 18.0,
        gst_amount: gst,
        total: total
      }
    else
      {
        unit_price: object.unit_price.to_f,
        taxable_amount: object.unit_price.to_f * object.quantity,
        gst_percentage: 0.0,
        gst_amount: 0,
        total: object.total_price.to_f
      }
    end
  end

  def unit_price
    pricing[:unit_price]
  end

  def taxable_amount
    pricing[:taxable_amount]
  end

  def gst_percentage
    pricing[:gst_percentage]
  end

  def gst_amount
    pricing[:gst_amount]
  end

  def total_price
    pricing[:total]
  end

  def product_name
    return object.wholesaler_post&.title if object.wholesaler_post_id.present?
    return object.dealer_product&.product&.name if object.dealer_product_id.present?
    return object.product_variant&.product&.name if object.product_variant_id.present?
  end

  def variant_sku
    return object.wholesaler_post&.modal_no if object.wholesaler_post_id.present?
    
    return object.product_variant&.variant_sku if object.product_variant_id.present?
    
    nil
  end

  def assigned_dealer_name
    return object.dealer_product&.dealer&.dealer_code if object.dealer_product_id.present?
    return object.wholesaler_post&.dealer&.dealer_code if object.wholesaler_post_id.present?
    # Accepted without an inventory link (open sourcing): the seller is the order's seller.
    return object.b2b_order&.seller_dealer&.dealer_code if object.accepted?

    nil
  end

  def media
    if object.wholesaler_post_id.present?
      return object.wholesaler_post&.media&.map { |file| file_payload(file) } || []
    end

    source = object.dealer_product || object.product_variant
    return [] unless source

    source.display_media_attachments.map { |file| file_payload(file) }
  end

  def product_media
    if object.wholesaler_post_id.present?
      return object.wholesaler_post&.media&.map { |file| file_payload(file) } || []
    end

    return [] unless object.product_variant_id.present?
    object.product_variant&.product&.media&.map { |file| file_payload(file) } || []
  end

  def variant_media
    if object.wholesaler_post_id.present?
      return object.wholesaler_post&.media&.map { |file| file_payload(file) } || []
    end
    
    return [] unless object.product_variant_id.present?
    object.product_variant&.media&.map { |file| file_payload(file) } || []
  end

  def color
    if object.product_variant_color.present?
      object.product_variant_color.color_name
    elsif object.ad_hoc_color.present?
      object.ad_hoc_color
    else
      "Standard"
    end
  end

  private

  def file_payload(file)
    host = options[:base_url] || Rails.application.config.active_storage.default_url_options&.dig(:host)
    BlobUrlHelper.attachment_payload(file, host: host)
  end
end
