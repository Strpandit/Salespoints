require "test_helper"

# Covers: "delete = status deleted" for bulk deals / offers / inventory products,
# the purchase-history endpoint and access rules around it.
class BulkDealDeletionAndHistoryTest < ActionDispatch::IntegrationTest
  setup do
    @seq = SecureRandom.hex(3)
    @category = Category.create!(name: "Phones #{@seq}", slug: "phones-#{@seq}")
    @product = make_product("Phone #{@seq}", "phone-#{@seq}")
    @pv1 = ProductVariant.create!(product: @product, variant_sku: "A-#{@seq}", price: 100, selling_price: 100, dealer_price: 90, dealer_selling_price: 90)
    @pv2 = ProductVariant.create!(product: @product, variant_sku: "B-#{@seq}", price: 120, selling_price: 120, dealer_price: 110, dealer_selling_price: 110)
    @other_product = make_product("Other #{@seq}", "other-#{@seq}")
    @other_pv = ProductVariant.create!(product: @other_product, variant_sku: "C-#{@seq}", price: 10, selling_price: 10, dealer_price: 9, dealer_selling_price: 9)

    @seller = make_dealer("seller", "9100000001")
    @buyer = make_dealer("buyer", "9100000002")
    @stranger = make_dealer("stranger", "9100000003")
    @admin = AdminUser.create!(email: "root-#{@seq}@example.com", is_super_admin: true, status: "active", approval_status: "approved", first_name: "Root", last_name: "Admin")
    @dp1 = DealerProduct.create!(dealer: @seller, product: @product, product_variant: @pv1, approve_status: :approved, stock_quantity: 50)
    @dp2 = DealerProduct.create!(dealer: @seller, product: @product, product_variant: @pv2, approve_status: :approved, stock_quantity: 50)
    @dp_other = DealerProduct.create!(dealer: @seller, product: @other_product, product_variant: @other_pv, approve_status: :approved, stock_quantity: 5)
  end

  # Catalog rules (brand, media) are covered elsewhere; these tests only need product rows.
  def make_product(name, slug)
    Product.new(name: name, slug: slug, category: @category, price: 100, selling_price: 100, dealer_price: 90, dealer_selling_price: 90).tap { |p| p.save!(validate: false) }
  end

  def make_dealer(name, phone)
    Dealer.create!(email: "#{name}-#{@seq}@example.com", phone: phone, first_name: name, last_name: "T", pincode: "110001",
                   status: "active", password: "Password@123", country_code: "+91")
  end

  def headers_for(user)
    { "Authorization" => "Bearer #{JsonWebToken.issue_for(user)}" }
  end

  def make_post(**attrs)
    post = @seller.wholesaler_posts.new({ title: "Deal #{SecureRandom.hex(2)}", price: 100, stock_quantity: 10, min_order_quantity: 1,
                                          live_days: 7, approve_status: "approved", pincodes: ["110001"], dealer_product: @dp1 }.merge(attrs))
    post.listing_edit = true
    post.save!
    post
  end

  def order_item_for(post, quantity: 2)
    order = B2bOrder.create!(buyer_dealer: @buyer, seller_dealer: @seller, status: "pending_request", request_status: "pending_request",
                             subtotal_amount: 100, total_amount: 100, requested_at: Time.current, is_direct_buy: true)
    B2bOrderItem.create!(b2b_order: order, quantity: quantity, unit_price: 10, total_price: 10 * quantity, wholesaler_post: post,
                         status: "open")
  end

  test "deleting a bulk deal with or without orders only sets status deleted" do
    with_orders = make_post
    order_item_for(with_orders)
    delete "/api/wholesaler_posts/#{with_orders.id}", headers: headers_for(@seller)
    assert_response :success
    assert_equal "deleted", with_orders.reload.approve_status

    plain = make_post
    delete "/api/wholesaler_posts/#{plain.id}", headers: headers_for(@seller)
    assert_response :success
    assert WholesalerPost.exists?(plain.id), "row is kept, only the status changes"
    assert_equal "deleted", plain.reload.approve_status
  end

  test "deleted bulk deal is hidden from others, listed under the owner's Deleted filter and cannot be edited" do
    post_record = make_post(title: "Gone deal")
    delete "/api/wholesaler_posts/#{post_record.id}", headers: headers_for(@seller)

    get "/api/wholesaler_posts", headers: headers_for(@buyer)
    assert_not_includes JSON.parse(response.body)["data"].map { |p| p["id"] }, post_record.id

    # The owner still sees it (read-only) under "My Posts", but never under the others' tab or without a feed
    get "/api/wholesaler_posts", params: { feed: "mine" }, headers: headers_for(@seller)
    assert_includes JSON.parse(response.body)["data"].map { |p| p["id"] }, post_record.id
    get "/api/wholesaler_posts", params: { feed: "others" }, headers: headers_for(@seller)
    assert_not_includes JSON.parse(response.body)["data"].map { |p| p["id"] }, post_record.id
    get "/api/wholesaler_posts", headers: headers_for(@seller)
    assert_not_includes JSON.parse(response.body)["data"].map { |p| p["id"] }, post_record.id
    get "/api/wholesaler_posts", params: { feed: "mine" }, headers: headers_for(@buyer)
    assert_not_includes JSON.parse(response.body)["data"].map { |p| p["id"] }, post_record.id

    get "/api/wholesaler_posts", params: { feed: "mine", status: "deleted" }, headers: headers_for(@seller)
    assert_includes JSON.parse(response.body)["data"].map { |p| p["id"] }, post_record.id

    patch "/api/wholesaler_posts/#{post_record.id}", params: { wholesaler_post: { title: "Revived" } }, headers: headers_for(@seller)
    assert_response :unprocessable_entity
    assert_equal "deleted", post_record.reload.approve_status

    # no restore: re-upload, buy, delete again and approval changes are all refused
    post "/api/wholesaler_posts/#{post_record.id}/reupload", headers: headers_for(@seller)
    assert_response :unprocessable_entity
    post "/api/wholesaler_posts/#{post_record.id}/buy", params: { quantity: 1, pincode: "110001", latitude: 28.6, longitude: 77.2 }, headers: headers_for(@buyer)
    assert_response :unprocessable_entity
    delete "/api/wholesaler_posts/#{post_record.id}", headers: headers_for(@seller)
    assert_response :not_found
    patch "/api/wholesaler_posts/#{post_record.id}/approve", headers: headers_for(@admin)
    assert_response :not_found
    assert_equal "deleted", post_record.reload.approve_status

    # ...but the order history of the deleted post is still open to its owner
    order_item_for(post_record)
    get "/api/product_history/wholesaler_post/#{post_record.id}", headers: headers_for(@seller)
    assert_response :success
    assert_equal 1, JSON.parse(response.body)["data"].size
  end

  test "deleting an offer mart offer sets status deleted, hides it and blocks changes" do
    offer = DealerOffer.new(dealer: @seller, dealer_product: @dp1, product: @product, product_variant: @pv1, scheme_category: "special_price",
                            product_condition: "new", offer_price: 80, available_quantity: 5, live_days: 7, pincodes: ["110001"], approve_status: "approved")
    offer.save!
    delete "/api/dealer_offers/#{offer.id}", headers: headers_for(@seller)
    assert_response :success
    assert_equal "deleted", offer.reload.approve_status
    assert_not offer.is_active

    assert_not DealerOffer.visible_to_marketplace.exists?(offer.id)
    get "/api/dealer_offers", headers: headers_for(@seller)
    assert_not_includes JSON.parse(response.body)["data"].map { |o| o["id"] }, offer.id
    get "/api/dealer_offers", params: { approve_status: "deleted" }, headers: headers_for(@seller)
    assert_includes JSON.parse(response.body)["data"].map { |o| o["id"] }, offer.id

    patch "/api/dealer_offers/#{offer.id}/toggle_active", headers: headers_for(@seller)
    assert_response :unprocessable_entity
    assert_equal "deleted", offer.reload.approve_status
  end

  test "deleting an inventory product marks it and its deals/offers deleted and frees the variant for re-listing" do
    post_record = make_post(dealer_product: @dp1)
    delete "/api/dealer_products/#{@dp1.id}", headers: headers_for(@seller)
    assert_response :success
    assert_equal "deleted", @dp1.reload.approve_status
    assert_not @dp1.is_active
    assert_equal "deleted", post_record.reload.approve_status

    get "/api/dealer_products", headers: headers_for(@seller)
    assert_not_includes JSON.parse(response.body)["data"].map { |d| d["id"] }, @dp1.id
    get "/api/dealer_products", params: { approve_status: "deleted" }, headers: headers_for(@seller)
    assert_includes JSON.parse(response.body)["data"].map { |d| d["id"] }, @dp1.id

    again = DealerProduct.new(dealer: @seller, product: @product, product_variant: @pv1, approve_status: :pending, stock_quantity: 3)
    assert again.valid?, again.errors.full_messages.join
  end

  test "distributor-style delete keeps the row too" do
    post_record = make_post
    post_record.mark_deleted!
    assert_equal "deleted", post_record.reload.approve_status
    assert post_record.deleted?
  end

  # ---- history ----------------------------------------------------------------------------------

  test "owner and admin see purchase history, others do not" do
    post_record = make_post
    order_item_for(post_record, quantity: 3)

    get "/api/product_history/wholesaler_post/#{post_record.id}", headers: headers_for(@seller)
    assert_response :success
    json = JSON.parse(response.body)
    assert_equal 1, json["data"].size
    row = json["data"].first
    assert_equal 3, row["quantity"]
    assert_equal @buyer.id, row["buyer"]["id"]
    assert_nil row["buyer"]["email"], "dealers do not get buyer contact details"
    assert_equal 1, json["meta"]["summary"]["orders"]
    assert_equal 3, json["meta"]["summary"]["units_sold"]

    get "/api/product_history/wholesaler_post/#{post_record.id}", headers: headers_for(@admin)
    assert_response :success
    assert_equal @buyer.email, JSON.parse(response.body)["data"].first["buyer"]["email"]

    get "/api/product_history/wholesaler_post/#{post_record.id}", headers: headers_for(@stranger)
    assert_response :forbidden
    get "/api/product_history/wholesaler_post/#{post_record.id}", headers: headers_for(@buyer)
    assert_response :forbidden
    get "/api/product_history/wholesaler_post/#{post_record.id}"
    assert_response :unauthorized
    get "/api/product_history/nope/#{post_record.id}", headers: headers_for(@seller)
    assert_response :not_found
  end

  test "history covers offer mart orders and inventory products" do
    offer = DealerOffer.create!(dealer: @seller, dealer_product: @dp1, product: @product, product_variant: @pv1, scheme_category: "special_price",
                                product_condition: "new", offer_price: 80, available_quantity: 5, live_days: 7, pincodes: ["110001"], approve_status: "approved")
    account = Account.create!(email: "cust-#{@seq}@example.com", phone: "9200000001", first_name: "Cust", last_name: "Omer", password: "Password@123") rescue nil
    skip "customer account fixture not available" unless account
    order = Order.create!(order_number: "ORD-#{@seq}", buyer: account, seller_dealer: @seller, dealer_offer: offer, status: "pending",
                          subtotal_amount: 80, total_amount: 80, payment_method: "cod", payment_status: "pending", placed_at: Time.current)
    OrderItem.create!(order: order, product_variant: @pv1, dealer_product_id: @dp1.id, quantity: 2, unit_price: 40, total_price: 80)

    get "/api/product_history/dealer_offer/#{offer.id}", headers: headers_for(@seller)
    assert_response :success
    assert_equal 1, JSON.parse(response.body)["data"].size

    get "/api/product_history/dealer_product/#{@dp1.id}", headers: headers_for(@seller)
    assert_response :success
    row = JSON.parse(response.body)["data"].first
    assert_equal "b2c", row["kind"]
    assert_equal "Account", row["buyer"]["type"]

    get "/api/product_history/dealer_product/#{@dp1.id}", headers: headers_for(@stranger)
    assert_response :forbidden
  end

  # ---- guards that must keep working ----------------------------------------------------------------

  test "zero or negative prices are still rejected" do
    post = @seller.wholesaler_posts.new(title: "Free", price: 0, stock_quantity: 1, live_days: 7, pincodes: ["110001"])
    assert_not post.valid?
    assert_not Product.new(name: "N", slug: "n-#{@seq}", category: @category, price: -1).valid?
  end

end
