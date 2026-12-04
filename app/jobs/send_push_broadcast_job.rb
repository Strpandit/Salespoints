# Delivers a PushBroadcast to its whole audience. The row is claimed atomically (scheduled -> sending),
# so a job can never run twice for the same announcement, even if enqueued by both a click and the sweeper.
class SendPushBroadcastJob < ApplicationJob
  queue_as :broadcast

  INBOX_BATCH = 1000
  TOKEN_BATCH = 500

  def perform(broadcast_id)
    claimed = PushBroadcast.where(id: broadcast_id, status: "scheduled")
                           .where("scheduled_at <= ?", Time.current)
                           .update_all(status: "sending", started_at: Time.current, updated_at: Time.current)
    return if claimed.zero?

    broadcast = PushBroadcast.find(broadcast_id)
    tokens = broadcast.audience_tokens
    broadcast.update_columns(total_recipients: tokens.size)

    save_to_inbox(broadcast) if broadcast.save_to_inbox

    service = PushNotificationService.new
    success = failure = 0
    tokens.each_slice(TOKEN_BATCH) do |slice|
      result = service.deliver_broadcast(slice, title: broadcast.title, body: broadcast.body,
                                                image_url: broadcast.image_url, broadcast_id: broadcast.id)
      success += result[:success]
      failure += result[:failure]
      broadcast.update_columns(success_count: success, failure_count: failure)
    end

    broadcast.update_columns(status: "sent", completed_at: Time.current, success_count: success, failure_count: failure)
  rescue StandardError => e
    Rails.logger.error("[SendPushBroadcastJob] broadcast=#{broadcast_id} failed: #{e.class} #{e.message}")
    PushBroadcast.where(id: broadcast_id, status: "sending")
                 .update_all(status: "failed", error_message: e.message.to_s.truncate(500), completed_at: Time.current)
  end

  private

  # Adds the announcement to each user's in-app notification list (insert_all skips the per-row push callbacks).
  def save_to_inbox(broadcast)
    now = Time.current
    payload = { "broadcast_id" => broadcast.id, "screen" => "Notifications", "delivery_channels" => { "push" => false } }
    payload["image_url"] = broadcast.image_url if broadcast.image_url.present?

    PushBroadcast::SUBSCRIBER_TYPES.fetch(broadcast.audience).each do |type|
      scope = type.constantize.where(status: "active", deleted_at: nil)
      scope = scope.where(id: broadcast.subscriptions.where(subscriber_type: type).select(:subscriber_id)) unless broadcast.platform == "all"
      scope.in_batches(of: INBOX_BATCH) do |batch|
        rows = batch.pluck(:id).map do |id|
          { receiver_type: type, receiver_id: id, notification_type: "announcement", title: broadcast.title,
            body: broadcast.body, payload: payload, sent_at: now, created_at: now, updated_at: now }
        end
        Notification.insert_all(rows) if rows.any?
      end
    end
  rescue StandardError => e
    Rails.logger.warn("[SendPushBroadcastJob] inbox save failed for broadcast=#{broadcast.id}: #{e.message}")
  end
end
