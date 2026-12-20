class AddPriceQuoteToB2bOrders < ActiveRecord::Migration[8.0]
  def change
    # Buyer-quoted price negotiation for B2B buy-now requests.
    # quote_base_price / quote_sell_price freeze the allowed range at request time; quoted_unit_price is the
    # buyer's current offer per unit (nil = the buyer simply pays the listed price, as before).
    add_column :b2b_orders, :quoted_unit_price, :decimal, precision: 12, scale: 2
    add_column :b2b_orders, :quote_base_price, :decimal, precision: 12, scale: 2
    add_column :b2b_orders, :quote_sell_price, :decimal, precision: 12, scale: 2
    add_column :b2b_orders, :quote_round, :integer, default: 0, null: false
    add_column :b2b_orders, :quote_updated_at, :datetime
  end
end
