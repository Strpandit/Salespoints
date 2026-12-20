# Moves a "Sell" that nobody accepted into admin review. Called with a post id right after the ring ends, and with
# no argument by the recurring sweeper (a safety net if a delayed job was ever lost).
class QuickSellExpiryJob < ApplicationJob
  queue_as :broadcast

  def perform(post_id = nil)
    if post_id
      QuickSellService.settle!(post_id)
    else
      WholesalerPost.quick_sell_open.where("quick_sell_expires_at <= ?", Time.current).pluck(:id).each do |id|
        QuickSellService.settle!(id)
      end
    end
  end
end
