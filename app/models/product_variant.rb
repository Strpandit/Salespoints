class ProductVariant < ApplicationRecord
  include PositivePriceValidation
  include MrpAboveBasePriceValidation

  belongs_to :product

  has_many :dealer_products
  has_many :order_items

  validates :variant_sku, presence: true
  validates :selling_price, :dealer_selling_price, presence: true, numericality: true
  validates_positive_price :price, :dealer_price, :selling_price, :dealer_selling_price

  scope :active, -> { where(is_active: true, deleted_at: nil) }

  def effective_hsn_code
    hsn_code.presence || product&.hsn_code
  end

  def unit_price_for(user_type)
    case user_type.to_sym
    when :dealer
      dealer_selling_price.presence ||
        selling_price.presence ||
        dealer_price.presence ||
        price
    else
      selling_price.presence ||
        price
    end.to_d
  end

  def display_media_attachments
    product ? product.ordered_media_attachments.map(&:blob) : []
  end

  def display_primary_blob_id
    product&.primary_media_blob_id
  end

  def ordered_media_attachments
    product ? product.ordered_media_attachments : []
  end

  def primary_media_blob_id
    product&.primary_media_blob_id
  end

  def media
    product ? product.media : nil
  end

  def calculate_discount_percentage(user_type = :account)
    # A B2B buyer pays the B2B MRP (dealer_selling_price), so there is no discount off it. dealer_price is the
    # lower B2B Base Price (the floor of a price offer), never a struck-through "original" price.
    return 0 if user_type.to_sym == :dealer

    original_price, selling_price_value = [price, selling_price]

    return 0 if original_price.blank? ||
                selling_price_value.blank? ||
                original_price <= selling_price_value

    (((original_price.to_d - selling_price_value.to_d) / original_price.to_d) * 100).round
  end

  def deleted?
    !!deleted_at
  end

  def sellable?
    is_active && !deleted?
  end
end

