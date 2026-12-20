class AddOpenSourcingToB2bOrders < ActiveRecord::Migration[8.0]
  def change
    # New B2B buy-now requests are open to every dealer in range: a dealer may accept without holding the stock
    # (nothing is deducted or restored for them). Existing orders keep the old stock-based rules (default false).
    add_column :b2b_orders, :open_sourcing, :boolean, default: false, null: false
  end
end
