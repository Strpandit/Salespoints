require "test_helper"

# "Add-on" posts (several bulk deals created in one go, kept together in the feed) and linking a bulk deal to
# any active catalog model, not only to the dealer's own inventory.
class BulkDealBatchTest < ActionDispatch::IntegrationTest
  setup do
    @seq = SecureRandom.hex(3)
    @category = Category.create!(name: "Cat #{@seq}", slug: "cat-#{@seq}")
    @brand = Brand.new(name: "Brand #{@seq}", slug: "brand-#{@seq}").tap { |b| b.save!(validate: false) }
    @product = make_product("Phone #{@seq}")
    @pv = ProductVariant.create!(product: @product, variant_sku: "SKU-#{@seq}", price: 100, selling_price: 100, dealer_price: 80, dealer_selling_price: 85)
    @inactive_product = make_product("Hidden #{@seq}", is_active: false)
    @inactive_pv = ProductVariant.create!(product: @inactive_product, variant_sku: "OFF-#{@seq}", price: 10, selling_price: 10, dealer_price: 9, dealer_selling_price: 9)
    @off_pv = ProductVariant.create!(product: @product, variant_sku: "OFFV-#{@seq}", price: 10, selling_price: 10, dealer_price: 9, dealer_selling_price: 9, is_active: false)

    @seller = make_dealer("seller", "9200000001")
    @other = make_dealer("other", "9200000002")
    @buyer = make_dealer("buyer", "9200000003")
  end

  def make_product(name, is_active: true)
    Product.new(name: name, slug: name.parameterize, category: @category, brand: @brand, price: 100, selling_price: 100, dealer_price: 90,
                dealer_selling_price: 90, is_active: is_active).tap { |p| p.save!(validate: false) }
  end

  def make_dealer(name, phone)
    Dealer.create!(email: "#{name}-#{@seq}@example.com", phone: phone, first_name: name, last_name: "T", pincode: "110001",
                   status: "active", password: "Password@123", country_code: "+91")
  end

  def headers_for(user)
    { "Authorization" => "Bearer #{JsonWebToken.issue_for(user)}" }
  end

  def image
    Rack::Test::UploadedFile.new(StringIO.new("\x89PNG\r\n\x1a\n" + "0" * 40), "image/png", original_filename: "p.png")
  end

  def entry(title, extra = {})
    { title: title, price: "50", stock_quantity: "10", min_order_quantity: "1", live_days: "7", pincodes: ["110001"], media: [image] }.merge(extra)
  end

  def create_batch(entries, as: @seller, extra: {})
    post "/api/wholesaler_posts/batch", params: { posts: entries.each_with_index.to_h { |e, i| [i.to_s, e] } }.merge(extra), headers: headers_for(as)
  end

  test "add-on posts are created as separate posts that share one batch" do
    create_batch([entry("Alpha #{@seq}"), entry("Beta #{@seq}"), entry("Gamma #{@seq}")])
    assert_response :created, response.body
    posts = JSON.parse(response.body)["data"]
    assert_equal 3, posts.size
    assert_equal 1, posts.map { |p| p["batch_id"] }.uniq.size
    records = WholesalerPost.where(id: posts.map { |p| p["id"] }).order(:batch_position)
    assert_equal %w[pending pending pending], records.map(&:approve_status)
    assert_equal [0, 1, 2], records.map(&:batch_position)
    assert_equal ["Alpha #{@seq}", "Beta #{@seq}", "Gamma #{@seq}"], records.map(&:title)
  end

  test "one invalid post stops the whole batch and nothing is saved" do
    before = WholesalerPost.count
    create_batch([entry("Good #{@seq}"), entry("Bad #{@seq}", price: "0")])
    assert_response :unprocessable_entity
    assert_match(/Post 2/, JSON.parse(response.body)["error"].join(" "))
    assert_equal before, WholesalerPost.count
    create_batch([entry("Good #{@seq}"), entry("NoPin #{@seq}", pincodes: [])])
    assert_response :unprocessable_entity
    assert_equal before, WholesalerPost.count
  end

  test "batch size and role limits" do
    create_batch([])
    assert_response :unprocessable_entity
    create_batch(Array.new(11) { |i| entry("P#{i} #{@seq}") })
    assert_response :unprocessable_entity
    post "/api/wholesaler_posts/batch", params: { posts: { "0" => entry("x") } }
    assert_response :unauthorized
  end

  test "a single post through batch gets no shared group problems" do
    create_batch([entry("Solo #{@seq}")])
    assert_response :created
    assert_equal 1, JSON.parse(response.body)["data"].size
  end

  test "add-on posts can be attached to an existing post of the same dealer only" do
    create_batch([entry("First #{@seq}")])
    first_id = JSON.parse(response.body)["data"].first["id"]
    create_batch([entry("Second #{@seq}")], extra: { batch_with_post_id: first_id })
    assert_response :created, response.body
    first = WholesalerPost.find(first_id)
    second = WholesalerPost.find(JSON.parse(response.body)["data"].first["id"])
    assert first.batch_id.present?
    assert_equal first.batch_id, second.batch_id
    assert_operator second.batch_position, :>, first.batch_position

    create_batch([entry("Hijack #{@seq}")], as: @other, extra: { batch_with_post_id: first_id })
    assert_response :not_found
  end

  test "live posts of a batch stay side by side in the feed" do
    create_batch([entry("A1 #{@seq}"), entry("A2 #{@seq}"), entry("A3 #{@seq}")])
    ids = JSON.parse(response.body)["data"].map { |p| p["id"] }
    WholesalerPost.where(id: ids).update_all(approve_status: "approved")
    # A third party's posts created before, in between (by time) and after
    mk = ->(title, t) { @other.wholesaler_posts.new(title: title, price: 10, stock_quantity: 5, live_days: 7, approve_status: "approved", pincodes: ["110001"], created_at: t).tap { |w| w.listing_edit = true; w.save! } }
    mk.call("Other-old #{@seq}", 3.days.ago)
    mk.call("Other-new #{@seq}", 1.minute.from_now)
    # give the batch posts different ratings and times: they must still not be split up
    WholesalerPost.find(ids[1]).update_columns(rating: 4.5, created_at: 2.hours.ago)
    WholesalerPost.find(ids[2]).update_columns(rating: 1.0, created_at: 5.hours.ago)

    [nil, "newest"].each do |sort|
      get "/api/wholesaler_posts", params: { sort_by: sort, feed: "others" }.compact, headers: headers_for(@buyer)
      assert_response :success, response.body
      titles = JSON.parse(response.body)["data"].map { |p| p["title"] }
      positions = ids.map { |i| titles.index(WholesalerPost.find(i).title) }
      assert_not_includes positions, nil
      assert_equal positions.min..positions.max, positions.min..(positions.min + 2), "batch split apart with sort=#{sort.inspect}: #{titles.inspect}"
      assert_equal ["A1", "A2", "A3"].map { |t| "#{t} #{@seq}" }, titles[positions.min, 3], "batch keeps the order it was added in"
    end
  end

  test "dealer sees every active catalog model, in stock in inventory or not, with the B2B price" do
    get "/api/wholesaler_posts/catalog_variants", params: { search: "SKU-#{@seq}" }, headers: headers_for(@seller)
    assert_response :success, response.body
    rows = JSON.parse(response.body)["data"]
    assert_equal [@pv.id], rows.map { |r| r["id"] }
    assert_equal 85.0, rows.first["price"]
    assert_equal @product.name, rows.first["product_name"]

    get "/api/wholesaler_posts/catalog_variants", params: { per_page: 100 }, headers: headers_for(@seller)
    ids = JSON.parse(response.body)["data"].map { |r| r["id"] }
    assert_includes ids, @pv.id
    assert_not_includes ids, @inactive_pv.id, "model of a switched-off product must not be listed"
    assert_not_includes ids, @off_pv.id, "switched-off model must not be listed"

    get "/api/wholesaler_posts/catalog_variants", headers: headers_for(@buyer).merge("Authorization" => "Bearer bad")
    assert_response :unauthorized
  end

  test "a bulk deal can be linked to a catalog model that is not in the dealer's inventory" do
    assert_equal 0, @seller.dealer_products.count
    post "/api/wholesaler_posts", params: { wholesaler_post: entry("Linked #{@seq}", product_variant_id: @pv.id, media: nil).compact }, headers: headers_for(@seller)
    assert_response :created, response.body
    data = JSON.parse(response.body)["data"]
    assert_equal @pv.id, data["product_variant_id"]
    assert_equal 1, @seller.wholesaler_posts.where(product_variant_id: @pv.id).count
  end

  test "linking to an inactive or unknown model is rejected" do
    post "/api/wholesaler_posts", params: { wholesaler_post: entry("Bad #{@seq}", product_variant_id: @inactive_pv.id) }, headers: headers_for(@seller)
    assert_response :unprocessable_entity
    post "/api/wholesaler_posts", params: { wholesaler_post: entry("Bad2 #{@seq}", product_variant_id: 0) }, headers: headers_for(@seller)
    assert_response :unprocessable_entity
    create_batch([entry("Bad3 #{@seq}", product_variant_id: @off_pv.id)])
    assert_response :unprocessable_entity
  end

  test "other dealers do not see which catalog model a post is linked to" do
    post "/api/wholesaler_posts", params: { wholesaler_post: entry("Linked #{@seq}", product_variant_id: @pv.id) }, headers: headers_for(@seller)
    id = JSON.parse(response.body)["data"]["id"]
    WholesalerPost.find(id).update_columns(approve_status: "approved")
    get "/api/wholesaler_posts/#{id}", headers: headers_for(@buyer)
    assert_response :success
    assert_nil JSON.parse(response.body)["data"]["product_variant_id"]
    get "/api/wholesaler_posts/#{id}", headers: headers_for(@seller)
    assert_equal @pv.id, JSON.parse(response.body)["data"]["product_variant_id"]
  end
end
