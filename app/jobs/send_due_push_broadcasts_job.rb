# Runs every minute and starts every scheduled announcement whose time has come.
class SendDuePushBroadcastsJob < ApplicationJob
  queue_as :broadcast

  def perform
    PushBroadcast.due.order(:scheduled_at).limit(20).pluck(:id).each do |id|
      SendPushBroadcastJob.perform_later(id)
    end
  end
end
