class AddGstEnabledToWholesalerPosts < ActiveRecord::Migration[8.0]
  def up
    # Deals that already exist were priced with 18% GST included, so keep them as they are.
    add_column :wholesaler_posts, :gst_enabled, :boolean, default: true, null: false
    # From now on a new bulk deal has GST OFF unless the seller turns it on.
    change_column_default :wholesaler_posts, :gst_enabled, from: true, to: false
  end

  def down
    remove_column :wholesaler_posts, :gst_enabled
  end
end
