class AddWebhookLookupIndexes < ActiveRecord::Migration[8.0]
  # Columns the WhatsApp and Cashfree webhooks look records up by. Built concurrently so live orders are not locked.
  disable_ddl_transaction!

  def change
    add_index :order_offers, :whatsapp_message_id, algorithm: :concurrently, if_not_exists: true
    add_index :b2b_order_offers, :whatsapp_message_id, algorithm: :concurrently, if_not_exists: true
    add_index :orders, :payment_session_id, algorithm: :concurrently, if_not_exists: true
  end
end
