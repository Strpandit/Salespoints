class AddBatchAndCatalogLinkToWholesalerPosts < ActiveRecord::Migration[8.0]
  def change
    # Posts created together ("add-on" posts) share a batch_id so the feed keeps them side by side.
    add_column :wholesaler_posts, :batch_id, :string
    add_column :wholesaler_posts, :batch_position, :integer, default: 0, null: false
    # A post can be linked to any active catalog model (product variant), not only to the dealer's own inventory.
    add_column :wholesaler_posts, :product_variant_id, :bigint
    add_index :wholesaler_posts, :batch_id
    add_index :wholesaler_posts, :product_variant_id
    add_foreign_key :wholesaler_posts, :product_variants
  end
end
