# An admin-composed push announcement (new offers, notices...) sent to every mobile user of an audience.
# Created by a Super Admin from the web admin panel; delivered by SendPushBroadcastJob.
class PushBroadcast < ApplicationRecord
  AUDIENCES = %w[all customers dealers].freeze
  PLATFORMS = %w[all android ios].freeze
  STATUSES = %w[scheduled sending sent failed cancelled].freeze
  SUBSCRIBER_TYPES = { "customers" => %w[Account], "dealers" => %w[Dealer], "all" => %w[Account Dealer] }.freeze

  TITLE_MAX = 65
  BODY_MAX = 240
  MAX_SCHEDULE_AHEAD = 90.days

  belongs_to :created_by, class_name: "AdminUser", optional: true

  validates :title, presence: true, length: { maximum: TITLE_MAX }
  validates :body, presence: true, length: { maximum: BODY_MAX }
  validates :audience, inclusion: { in: AUDIENCES }
  validates :platform, inclusion: { in: PLATFORMS }
  validates :status, inclusion: { in: STATUSES }
  validates :scheduled_at, presence: true
  validates :image_url, format: { with: %r{\Ahttps://\S+\z}i, message: "must be a valid https:// link" }, length: { maximum: 1000 }, allow_blank: true
  validate :scheduled_at_in_range, on: :create

  before_validation :normalize_text

  scope :recent, -> { order(created_at: :desc) }
  scope :due, -> { where(status: "scheduled").where("scheduled_at <= ?", Time.current) }

  def editable?
    status == "scheduled"
  end

  def cancellable?
    status == "scheduled"
  end

  # Push tokens of the chosen audience (one entry per physical device token).
  def subscriptions
    scope = PushSubscription.where(subscriber_type: SUBSCRIBER_TYPES.fetch(audience))
    scope = scope.where("LOWER(platform) = ?", platform) unless platform == "all"
    scope
  end

  def audience_tokens
    subscriptions.distinct.pluck(:token)
  end

  def estimated_recipients
    subscriptions.distinct.count(:token)
  end

  private

  def normalize_text
    self.title = title.to_s.strip
    self.body = body.to_s.strip
    self.image_url = image_url.to_s.strip.presence
  end

  def scheduled_at_in_range
    return if scheduled_at.blank?

    errors.add(:scheduled_at, "is too far in the future (max 90 days)") if scheduled_at > MAX_SCHEDULE_AHEAD.from_now
  end
end
