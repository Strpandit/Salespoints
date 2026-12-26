class CreateIdempotencyKeys < ActiveRecord::Migration[8.0]
  def change
    create_table :idempotency_keys do |t|
      t.string :owner, null: false
      t.string :endpoint, null: false
      t.string :key, null: false
      t.integer :response_status
      t.text :response_body
      t.timestamps
    end
    add_index :idempotency_keys, [ :owner, :endpoint, :key ], unique: true
    add_index :idempotency_keys, :created_at
  end
end
