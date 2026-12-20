class Dealer < ApplicationRecord
  include CrossActorUniqueness
  include TokenRevocable
  has_secure_password validations: false
  acts_as_paranoid

  has_one :dealer_profile, dependent: :destroy, inverse_of: :dealer
  has_one :dealer_location, dependent: :destroy, inverse_of: :dealer
  has_many :addresses, dependent: :destroy
  has_many :dealer_products, dependent: :nullify
  has_many :dealer_offers, dependent: :destroy
  has_many :coupons, foreign_key: :created_by_dealer_id, dependent: :nullify
  has_many :buyer_b2b_orders, class_name: "B2bOrder", foreign_key: :buyer_dealer_id
  has_many :seller_b2b_orders, class_name: "B2bOrder", foreign_key: :seller_dealer_id
  has_many :b2b_order_offers, dependent: :destroy
  has_many :notifications, as: :receiver, dependent: :destroy
  has_many :deletion_requests, as: :requestable
  has_many :push_subscriptions, as: :subscriber, dependent: :destroy
  has_many :report_audit_logs, as: :user, dependent: :destroy
  has_many :products, through: :dealer_products
  has_many :wholesaler_posts, dependent: :destroy
  has_many :wholesaler_post_ratings, dependent: :destroy
  has_many :orders, as: :buyer
  has_many :payment_attempts, as: :buyer
  has_many :sales_orders, class_name: "Order", foreign_key: :seller_dealer_id
  has_many :order_items, through: :sales_orders
  has_many :dealer_ledger_entries
  has_many :dealer_payouts
  has_many :support_tickets, foreign_key: "dealer_id", dependent: :destroy
  has_many :ticket_messages, foreign_key: "dealer_id", dependent: :destroy
  has_many :dealer_broadcast_trackers, dependent: :destroy
  belongs_to :deleted_by, class_name: "AdminUser", optional: true

  has_many :order_broadcast_trackers, dependent: :destroy
  has_many :order_offers, dependent: :destroy
  has_many :purchase_orders, class_name: 'Order', as: :buyer

  accepts_nested_attributes_for :dealer_profile, reject_if: :all_blank
  accepts_nested_attributes_for :dealer_location, reject_if: :all_blank

  enum :status, { pending: 'pending', active: 'active', inactive: 'inactive', banned: 'banned', rejected: 'rejected' }

  before_validation :normalize_phone
  before_validation :normalize_email
  before_validation :generate_dealer_code, on: :create
  before_destroy :deactivate_associated_records, prepend: true
  # before_validation :generate_password, on: :create

  scope :active, -> { where(status: "active") }

  validates :email,
    allow_blank: true,
    uniqueness: { case_sensitive: false, conditions: -> { where(deleted_at: nil) } },
    format: {
      with: /\A[a-zA-Z0-9.!#$%&'*+\/=?^_`{|}~-]+@
            [a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)*\.[a-zA-Z]{2,}\z/x
    }
  validates :phone, uniqueness: { conditions: -> { where(deleted_at: nil) } }, allow_blank: true
  validates_uniqueness_across_actors :email, :phone
  validates :dealer_code,
    uniqueness: { conditions: -> { where(deleted_at: nil) } },
    allow_nil: true,
    format: { with: /\ASPIN\d{4,}\z/, message: "must follow SPIN0001 format" }

  validates :pincode, presence: true, if: -> { new_record? || will_save_change_to_pincode? }
  validates :pincode, format: { with: /\A[1-9][0-9]{5}\z/, message: "must be valid 6-digit pincode" },
                      allow_blank: true, if: :will_save_change_to_pincode?
  validates :phone, format: { with: /\A[0-9]{10}\z/, message: "must be a 10-digit number" },
                    allow_blank: true, if: :will_save_change_to_phone?
  validate { errors.add(:phone, "must be a 10-digit number") if @phone_input_invalid }

  # Business category is a multi-select stored as JSON (array, or a plain string on old rows).
  def distributor?
    types = dealer_profile&.business_type
    types = JSON.parse(types) if types.is_a?(String) && types.strip.start_with?("[")
    Array(types).map { |t| t.to_s.downcase }.include?("distributor")
  rescue JSON::ParserError
    false
  end

  def full_name
    [first_name, last_name].compact.join(" ")
  end

  def generate_signup_token!
    token = SecureRandom.hex(20)
    pin = SecureRandom.random_number(100000..999999).to_s
    now = Time.current
    update!(
      signup_token: token,
      signup_token_sent_at: now,
      otp_pin: pin,
      otp_sent_at: now
    )
    token
  end

  def otp_valid?(otp)
    otp_pin.present? && otp_sent_at.present? && otp_sent_at > 10.minutes.ago &&
      ActiveSupport::SecurityUtils.secure_compare(otp_pin.to_s, otp.to_s.strip)
  end

  def token_valid?(token)
    signup_token.present? && signup_token.to_s == token.to_s && signup_token_sent_at.present? && signup_token_sent_at > 10.minutes.ago
  end

  def clear_otp!
    update!(
      otp_pin: nil,
      otp_sent_at: nil,
      signup_token: nil,
      signup_token_sent_at: nil
    )
  end

  def otp_verified?
    (password_digest.present? && otp_pin.blank?) || status == 'active'
  end

  def update_location_from_address!
    return false if dealer_profile.blank? || dealer_profile.business_address.blank?

    service = GoogleMapsService.instance
    result = service.geocode(dealer_profile.business_address)
    return false if result.blank?

    if dealer_location.present?
      dealer_location.update!(
        latitude: result[:latitude],
        longitude: result[:longitude]
      )
    else
      create_dealer_location!(
        latitude: result[:latitude],
        longitude: result[:longitude],
        service_radius_km: 5,
        is_active: true
      )
    end
    true
  end

  def driving_distance_from(lat, lng)
    return nil if dealer_location.blank?
    return nil if dealer_location.latitude.blank? || dealer_location.longitude.blank?

    dealer_location.driving_distance_to(lat, lng)
  end

  def serves_location?(lat, lng)
    return false if dealer_location.blank?
    dealer_location.serves_location?(lat, lng)
  end

  def self.nearby(lat, lng, radius_km: 10, limit: 20)
    DealerLocation.nearby_dealers(lat, lng, radius_km: radius_km, limit: limit)
  end
  private

  PHONE_ALLOWED_CHARS = /\A[0-9\s+\-()]*\z/

  def normalize_phone
    @phone_input_invalid = phone.to_s.present? && !phone.to_s.match?(PHONE_ALLOWED_CHARS)
    mobile = phone.to_s.gsub(/\D/, '').sub(/^0+/, '')
    mobile = mobile.delete_prefix("91") if mobile.length == 12 && mobile.start_with?("91")
    self.phone = mobile.presence
    if country_code.present?
      self.country_code = "+#{country_code.gsub(/\D/, '')}"
    end
  end

  def normalize_email
    self.email = email.to_s.strip.downcase.presence
  end

  def generate_dealer_code
    return if dealer_code.present?

    last_code = Dealer.where("dealer_code LIKE ?", "SPIN%")
                      .where(deleted_at: nil)
                      .order(Arel.sql("LENGTH(dealer_code) DESC"), dealer_code: :desc)
                      .pick(:dealer_code)

    last_number = last_code.to_s.delete_prefix("SPIN").to_i
    self.dealer_code = format("SPIN%04d", last_number + 1)
  end

  def deactivate_associated_records
    # approve_status is an enum without an "inactive" value (writing it stored NULL);
    # deactivating is enough to take the products off sale.
    dealer_products.update_all(is_active: false, updated_at: Time.current)
    
    # wholesaler_posts has no is_active column (writing it aborted every dealer deletion);
    # rejecting the posts is what hides them from the marketplace.
    wholesaler_posts.update_all(approve_status: 'rejected', updated_at: Time.current)
  end
end
