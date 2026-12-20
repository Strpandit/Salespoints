class AddQuickSellToWholesalerPosts < ActiveRecord::Migration[8.0]
  def change
    # "Sell" broadcast: the post rings every dealer in range until quick_sell_expires_at. Whoever accepts first
    # gets the whole stock (quick_sell_order_id); otherwise the post drops into the normal admin review.
    add_column :wholesaler_posts, :quick_sell_expires_at, :datetime
    add_column :wholesaler_posts, :quick_sell_order_id, :bigint
    add_index :wholesaler_posts, :quick_sell_expires_at, where: "approve_status = 'broadcasting'", name: "index_wholesaler_posts_on_open_quick_sell"
  end
end
