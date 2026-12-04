class CreatePushBroadcasts < ActiveRecord::Migration[8.0]
  def change
    create_table :push_broadcasts do |t|
      t.string :title, null: false
      t.text :body, null: false
      t.string :image_url
      t.string :audience, null: false, default: "all"   # customers | dealers | all
      t.string :platform, null: false, default: "all"   # all | android | ios
      t.boolean :save_to_inbox, null: false, default: true
      t.string :status, null: false, default: "scheduled" # scheduled | sending | sent | failed | cancelled
      t.datetime :scheduled_at, null: false
      t.datetime :started_at
      t.datetime :completed_at
      t.integer :total_recipients, null: false, default: 0
      t.integer :success_count, null: false, default: 0
      t.integer :failure_count, null: false, default: 0
      t.text :error_message
      t.references :created_by, foreign_key: { to_table: :admin_users }
      t.timestamps
    end
    add_index :push_broadcasts, [:status, :scheduled_at]
  end
end
