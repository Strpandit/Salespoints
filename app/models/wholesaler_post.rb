class WholesalerPost < ApplicationRecord
  include AttachableMediaValidations
  include LiveDuration
  include PositivePriceValidation

  belongs_to :dealer
  belongs_to :dealer_product, optional: true
  belongs_to :product_variant, optional: true
  belongs_to :reviewed_by_admin, class_name: "AdminUser", optional: true
  has_many :wholesaler_post_ratings, dependent: :destroy
  has_many :b2b_order_items, dependent: :restrict_with_error
  has_many_attached :media

  KINDS = %w[bulk_deal distributor].freeze
  # distributor listings: draft (not live), approved (= published/live), suspended (taken down by an admin)
  # broadcasting = a "Sell" ringing every dealer in range (see QuickSellService); sold = a dealer accepted it and the
  # stock went into an order. Neither shows in the marketplace (only "approved" posts do) nor in admin review.
  APPROVE_STATUSES = %w[pending approved rejected draft suspended deleted broadcasting sold].freeze
  DISTRIBUTOR_LIVE_DAYS = 36_500 # distributor products have no live window, they stay up until unpublished

  validates :title, presence: true
  validates :approve_status, inclusion: { in: APPROVE_STATUSES }
  validates :kind, inclusion: { in: KINDS }
  validate :distributor_kind_requires_distributor_dealer, if: -> { distributor? && (new_record? || will_save_change_to_kind?) }
  validate :distributor_cannot_publish_without_pincodes, if: -> { distributor? && approve_status == "approved" }
  validates_positive_price :price, required: true
  validates :stock_quantity, numericality: { greater_than_or_equal_to: 0 }
  validates :rating, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 5 }, allow_nil: true
  validates :rating_count, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validates :min_order_quantity, numericality: { only_integer: true, greater_than_or_equal_to: 1, message: "must be a whole number of at least 1" }
  validate :min_order_quantity_within_stock, if: :listing_edit
  validate :media_files_valid
  validate :validate_pincodes_format
  validate :seller_gst_details_present, if: -> { gst_enabled? && (new_record? || will_save_change_to_gst_enabled?) }

  attr_accessor :listing_edit
  after_save { self.listing_edit = false }

  before_validation :set_default_mf_year, on: :create
  before_validation :apply_distributor_defaults
  before_validation :set_slug, on: :create
  LIVE_UNTIL_SQL = "(COALESCE(wholesaler_posts.reuploaded_at, wholesaler_posts.created_at) + (wholesaler_posts.live_days * INTERVAL '1 day'))".freeze

  scope :visible_to_marketplace, -> {
    joins(:dealer)
      .where(dealers: { deleted_at: nil, status: "active" })
      .where(approve_status: "approved")
      .where("#{LIVE_UNTIL_SQL} > ?", Time.current)
  }
  scope :live_window_open, -> { where("#{LIVE_UNTIL_SQL} > ?", Time.current) }
  scope :live_window_closed, -> { where("#{LIVE_UNTIL_SQL} <= ?", Time.current) }
  scope :by_pincode, ->(pincode) { where("? = ANY(pincodes)", pincode) }
  scope :by_pincodes, ->(pincodes) { where("pincodes && ARRAY[?]::varchar[]", pincodes) }
  scope :approved_and_live, -> { where(approve_status: "approved") }
  scope :not_deleted, -> { where.not(approve_status: "deleted") }
  scope :not_broadcasting, -> { where.not(approve_status: "broadcasting") }
  scope :quick_sell_open, -> { where(approve_status: "broadcasting") }
  scope :in_batch, ->(batch_id) { where(batch_id: batch_id) }
  scope :bulk_deals, -> { where(kind: "bulk_deal") }
  scope :distributor_products, -> { where(kind: "distributor") }
  
  # Take stock for an order. Call inside a lock.
  def reserve_stock!(quantity)
    qty = quantity.to_i
    raise StandardError, "Insufficient stock" if stock_quantity.to_i < qty

    update!(stock_quantity: stock_quantity.to_i - qty)
  end

  # Put stock back (cancelled/returned order).
  def release_stock!(quantity)
    update!(stock_quantity: stock_quantity.to_i + quantity.to_i)
  end

  def distributor?
    kind == "distributor"
  end

  def broadcasting?
    approve_status == "broadcasting"
  end

  def deleted?
    approve_status == "deleted"
  end

  # A post that already has orders cannot be erased (orders point at it), so "delete" just sets its status to
  # "deleted": it is hidden from other dealers and can never be published again.
  def mark_deleted!
    update_columns(approve_status: "deleted", updated_at: Time.current)
  end

  def published?
    approve_status == "approved"
  end

  def live_duration_label
    distributor? ? "Always live" : super
  end

  # Distributor listings have no live window, so they are never "expired" or re-uploadable.
  def live_days_allowed
    return if distributor?

    super
  end

  def to_param
    slug.presence || id.to_s
  end

  def self.find_by_slug_or_id(value)
    q = value.to_s.strip
    return nil if q.blank?

    find_by(slug: q) || (q.match?(/\A\d+\z/) ? find_by(id: q) : nil)
  end

  def display_media_attachments
    return media if media.attached?
    return dealer_product.display_media_attachments if dealer_product.present?
    return product_variant.display_media_attachments if product_variant.present?

    []
  end

  # First image/video of the post as a blob, wherever it comes from (own upload, inventory or catalog model).
  def primary_media_blob
    file = display_media_attachments.first
    file.respond_to?(:blob) ? file.blob : file
  end

  def display_primary_blob_id
    if media.attached?
      media.first&.blob_id
    elsif dealer_product.present?
      dealer_product.display_primary_blob_id
    elsif product_variant.present?
      product_variant.display_primary_blob_id
    end
  end

  def effective_hsn_code
    return hsn_code if hsn_code.present?
    return dealer_product&.effective_hsn_code if dealer_product.present?
    return product_variant&.effective_hsn_code if product_variant.present?
    nil
  end
  
  def visible_to_others?
    approve_status == "approved" && !is_expired?
  end

  def visible_until
    base_date = reuploaded_at.presence || created_at
    base_date&.+(live_duration)
  end

  def effective_min_order_quantity
    moq = [ min_order_quantity.to_i, 1 ].max
    stock = stock_quantity.to_i
    stock.positive? && stock < moq ? stock : moq
  end

  def can_reupload?
   approve_status == "approved" && is_expired?
  end

  def reupload!(new_live_days: nil)
    return false unless can_reupload?

    self.live_days = new_live_days.to_i if new_live_days.present?

    update!(
      approve_status: 'pending',
      reviewed_at: nil,
      rejection_reason: nil,
      reviewed_by_admin: nil,
      updated_at: Time.current,
      reuploaded_at: Time.current
    )
  end

  def is_expired?
    visible_until.present? && visible_until <= Time.current
  end

  private

  def apply_distributor_defaults
    self.live_days = DISTRIBUTOR_LIVE_DAYS if distributor?
  end

  def distributor_kind_requires_distributor_dealer
    return if dealer&.distributor?

    errors.add(:base, "Only dealers registered as a Distributor can list their own products")
  end

  def distributor_cannot_publish_without_pincodes
    errors.add(:pincodes, "must have at least one serviceable pincode to publish") if pincodes.blank?
  end

  def set_slug
    return if slug.present?

    base = title.to_s.parameterize.presence || (distributor? ? "product" : "bulk-deal")
    candidate = base
    candidate = "#{base}-#{SecureRandom.hex(3)}" while WholesalerPost.exists?(slug: candidate)
    self.slug = candidate
  end

  def set_default_mf_year
    self.mf_year = Time.current.strftime("%m/%Y") if mf_year.blank?
  end

  def min_order_quantity_within_stock
    return if min_order_quantity.blank? || stock_quantity.to_i <= 0
    return if min_order_quantity.to_i <= stock_quantity.to_i

    errors.add(:base, "Minimum order quantity (#{min_order_quantity}) cannot be more than available stock (#{stock_quantity.to_i})")
  end

  def media_files_valid
    validate_attachment_set(:media)
  end

  # GST is optional on a deal, but a seller charging it must have GST details on file.
  def seller_gst_details_present
    profile = dealer&.dealer_profile
    return if profile&.gst_number.present?

    errors.add(:base, "Add your GST number in your profile before enabling GST on a bulk deal")
  end

  def validate_pincodes_format
    return if pincodes.blank?
    invalid = pincodes.reject { |p| p.to_s.match?(/\A[1-9][0-9]{5}\z/) }
    if invalid.present?
      errors.add(:pincodes, "contain invalid pincodes: #{invalid.join(', ')}")
    end
  end
end
