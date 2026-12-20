class AddKindToWholesalerPosts < ActiveRecord::Migration[8.0]
  def change
    # "bulk_deal" = the existing time-boxed bulk deal posts, "distributor" = a distributor's own always-on product listing
    add_column :wholesaler_posts, :kind, :string, default: "bulk_deal", null: false
    add_column :wholesaler_posts, :published_at, :datetime
    add_index :wholesaler_posts, [:kind, :approve_status]
  end
end
