require "test_helper"
require "minitest/mock"

# B2B buy-now price quote: the buyer offers a per-unit price between the dealer cost and the listed price,
# every dealer in the radius is alerted (stock or not), and the buyer can raise the offer until someone accepts.
class B2bPriceQuoteTest < ActionDispatch::IntegrationTest
  class FakeWhatsapp
    def method_missing(*) = true
    def respond_to_missing?(*) = true
  end

  setup do
    @seq = SecureRandom.hex(3)
    @category = Category.create!(name: "Cat #{@seq}", slug: "cat-#{@seq}")
    @brand = Brand.new(name: "Brand #{@seq}", slug: "brand-#{@seq}").tap { |b| b.save!(validate: false) }
    @product = Product.new(name: "Router #{@seq}", slug: "router-#{@seq}", category: @category, brand: @brand, price: 100, selling_price: 100,
                           dealer_price: 80, dealer_selling_price: 100, is_active: true).tap { |p| p.save!(validate: false) }
    # base (dealer cost) 80, sell 100
    @pv = ProductVariant.create!(product: @product, variant_sku: "SKU-#{@seq}", price: 120, selling_price: 120, dealer_price: 80, dealer_selling_price: 100)
    @flat_pv = ProductVariant.create!(product: @product, variant_sku: "FLAT-#{@seq}", price: 120, selling_price: 120, dealer_price: 100, dealer_selling_price: 100)

    @buyer = make_dealer("buyer", "9400000001", 28.6139, 77.2090)
    @stocked = make_dealer("stocked", "9400000002", 28.6200, 77.2100)
    @nostock = make_dealer("nostock", "9400000003", 28.6150, 77.2000)
    @far = make_dealer("far", "9400000004", 19.0760, 72.8777)
    DealerProduct.create!(dealer: @stocked, product: @product, product_variant: @pv, is_active: true, approve_status: :approved, stock_quantity: 10)

    GoogleMapsService.instance.define_singleton_method(:driving_distance) { |*_| nil }
  end

  teardown do
    GoogleMapsService.instance.singleton_class.send(:remove_method, :driving_distance)
  end

  def make_dealer(name, phone, lat, lng)
    dealer = Dealer.create!(email: "#{name}-#{@seq}@example.com", phone: phone, first_name: name, last_name: "T", pincode: "110001",
                            status: "active", password: "Password@123", country_code: "+91")
    DealerProfile.new(dealer: dealer, business_name: "#{name} Co", business_type: ["retailer"], business_address: "Delhi").save!(validate: false)
    DealerLocation.create!(dealer: dealer, latitude: lat, longitude: lng, service_radius_km: 25, is_active: true)
    dealer
  end

  def headers_for(user)
    { "Authorization" => "Bearer #{JsonWebToken.issue_for(user)}" }
  end

  def place(variant: @pv, quoted: nil, quantity: 2)
    params = { product_id: @product.id, product_variant_id: variant.id, quantity: quantity, pincode: "110001", use_business_address: "true" }
    params[:quoted_price] = quoted unless quoted.nil?
    MetaWhatsappCloudService.stub(:new, ->(*) { FakeWhatsapp.new }) do
      post "/api/b2b_orders/place_direct", params: params, headers: headers_for(@buyer)
    end
  end

  def data
    JSON.parse(response.body)["data"]
  end

  def error
    JSON.parse(response.body)["error"]
  end

  def increase(order, price, as: @buyer)
    MetaWhatsappCloudService.stub(:new, ->(*) { FakeWhatsapp.new }) do
      post "/api/b2b_orders/#{order.id}/increase_quote", params: { quoted_price: price }, headers: headers_for(as)
    end
  end

  test "without a quote the request is priced at the listed price exactly as before" do
    place
    assert_response :created, response.body
    order = B2bOrder.find(data["id"])
    assert_nil order.quoted_unit_price
    assert_equal 100, order.b2b_order_items.first.unit_price
    assert_equal 200, order.total_amount
    assert_nil data["quote"]
  end

  test "a quote between base and sell prices the whole request at the quoted unit price" do
    place(quoted: "90")
    assert_response :created, response.body
    order = B2bOrder.find(data["id"])
    assert_equal 90, order.quoted_unit_price
    assert_equal 90, order.b2b_order_items.first.unit_price
    assert_equal 180, order.total_amount
    assert_equal 80, order.quote_base_price
    assert_equal 100, order.quote_sell_price
    quote = data["quote"]
    assert_equal true, quote["can_increase"]
    assert_equal 90.0, quote["min_price"]
    assert_equal 100.0, quote["max_price"]
  end

  test "quoting the listed price is a normal request; below base, above sell and garbage are refused" do
    place(quoted: "100")
    assert_response :created
    assert_nil B2bOrder.find(data["id"]).quoted_unit_price

    place(quoted: "79.99")
    assert_response :unprocessable_entity
    assert_match(/lower than ₹80\.00/, error)

    place(quoted: "100.01")
    assert_response :unprocessable_entity
    assert_match(/higher than the listed price/, error)

    place(quoted: "abc")
    assert_response :unprocessable_entity
    assert_equal "Please enter a valid price.", error

    place(quoted: "-5")
    assert_response :unprocessable_entity

    place(quoted: "0")
    assert_response :unprocessable_entity
    assert_empty B2bOrder.where.not(id: nil).where.not(quoted_unit_price: nil).where("quoted_unit_price <= 0")
  end

  test "a product without a base-to-sell range cannot be negotiated" do
    place(variant: @flat_pv, quoted: "90")
    assert_response :unprocessable_entity
    assert_match(/not available for this product/, error)
  end

  test "every active dealer inside the radius is alerted, with or without stock; far dealers and the buyer are not" do
    place(quoted: "90")
    assert_response :created, response.body
    order = B2bOrder.find(data["id"])

    offered = order.b2b_order_offers.pluck(:dealer_id)
    assert_includes offered, @stocked.id
    assert_includes offered, @nostock.id
    assert_not_includes offered, @far.id
    assert_not_includes offered, @buyer.id

    note = Notification.where(receiver: @nostock, notification_type: "b2b_order_request").last
    assert note, "the dealer without stock must still get the alert"
    assert_equal true, note.payload["price_offer"]
    assert_equal 90.0, note.payload["quoted_unit_price"]
    assert_equal 100.0, note.payload["listed_unit_price"]
    assert_not_includes note.payload.keys, "base_price"
    assert_no_match(/(?<![\d.])80\.0(?!\d)/, note.payload.to_json)
  end

  test "the buyer can raise the offer; open dealers are alerted again and the totals follow" do
    place(quoted: "90")
    order = B2bOrder.find(data["id"])
    before = Notification.where(notification_type: "b2b_order_request", notifiable: order).count

    increase(order, "95")
    assert_response :success, response.body
    order.reload
    assert_equal 95, order.quoted_unit_price
    assert_equal 2, order.quote_round
    assert_equal 95, order.b2b_order_items.first.unit_price
    assert_equal 190, order.total_amount
    assert_equal before + order.b2b_order_offers.open_state.count, Notification.where(notification_type: "b2b_order_request", notifiable: order).count
    assert_equal 95.0, data["quote"]["min_price"]

    note = Notification.where(receiver: @nostock, notification_type: "b2b_order_request", notifiable: order).order(:id).last
    assert_equal true, note.payload["price_updated"]
    assert_equal 95.0, note.payload["quoted_unit_price"]
  end

  test "raising the offer is validated: higher than current, not above sell, only by the buyer, only while open" do
    place(quoted: "90")
    order = B2bOrder.find(data["id"])

    increase(order, "90")
    assert_response :unprocessable_entity
    assert_match(/higher than your current offer of ₹90\.00/, error)

    increase(order, "85")
    assert_response :unprocessable_entity

    increase(order, "100.5")
    assert_response :unprocessable_entity
    assert_match(/higher than the listed price/, error)

    increase(order, "xyz")
    assert_response :unprocessable_entity

    increase(order, "95", as: @stocked)
    assert_response :not_found
    assert_equal 90, order.reload.quoted_unit_price

    increase(order, "100")
    assert_response :success
    assert_equal false, data["quote"]["can_increase"]
    increase(order, "100")
    assert_response :unprocessable_entity

    order.update!(request_status: "cancelled_request", status: "cancelled")
    increase(order, "99")
    assert_response :unprocessable_entity
  end

  test "a request placed at the listed price has no offer to raise" do
    place
    order = B2bOrder.find(data["id"])
    increase(order, "95")
    assert_response :unprocessable_entity
    assert_match(/listed price/, error)
  end

  def accept_as(dealer, order)
    MetaWhatsappCloudService.stub(:new, ->(*) { FakeWhatsapp.new }) do
      post "/api/b2b_orders/#{order.id}/accept", params: { order_type: "b2b" }, headers: headers_for(dealer)
    end
  end

  def pay_cod(order)
    MetaWhatsappCloudService.stub(:new, ->(*) { FakeWhatsapp.new }) do
      post "/api/b2b_orders/payment", params: { payment_token: order.payment_token, payment_method: "cod" }
    end
  end

  test "a dealer with stock accepts at the quoted price and the stock is deducted at payment, as before" do
    place(quoted: "90")
    order = B2bOrder.find(data["id"])

    accept_as(@stocked, order)
    assert_response :success, response.body
    order.reload
    assert_equal @stocked.id, order.seller_dealer_id
    assert_equal 90, order.b2b_order_items.first.unit_price
    assert_equal 180, order.total_amount
    assert_equal "pending_payment", order.status
    assert order.b2b_order_items.first.dealer_product_id.present?

    pay_cod(order)
    assert_response :success, response.body
    assert_equal "confirmed", order.reload.status
    assert_equal 8, DealerProduct.find_by(dealer: @stocked, product_variant: @pv).stock_quantity
  end

  test "a dealer without stock can accept; payment, history and seller name work and no inventory is touched" do
    place(quoted: "90")
    order = B2bOrder.find(data["id"])
    assert order.open_sourcing?

    accept_as(@nostock, order)
    assert_response :success, response.body
    order.reload
    assert_equal @nostock.id, order.seller_dealer_id
    item = order.b2b_order_items.first
    assert_nil item.dealer_product_id
    assert_equal "accepted", item.status
    assert_equal 90, item.unit_price
    assert_equal 180, order.total_amount

    pay_cod(order)
    assert_response :success, response.body
    assert_equal "confirmed", order.reload.status
    assert_equal 0, DealerProduct.where(dealer: @nostock).count, "no inventory row may be created or changed"
    assert_equal 10, DealerProduct.find_by(dealer: @stocked, product_variant: @pv).stock_quantity

    # Buyer and seller both see the order with the product, price and seller name
    [@buyer, @nostock].each do |viewer|
      get "/api/b2b_orders/#{order.id}", headers: headers_for(viewer)
      assert_response :success, response.body
      row = JSON.parse(response.body)["data"]["b2b_order_items"].first
      assert_equal "Router #{@seq}", row["product_name"]
      assert_equal @nostock.dealer_code, row["assigned_dealer_name"]
      assert_equal 90.0, row["unit_price"].to_f
    end
  end

  test "only the first dealer to accept gets the order" do
    place(quoted: "90")
    order = B2bOrder.find(data["id"])
    accept_as(@nostock, order)
    assert_response :success
    accept_as(@stocked, order)
    assert_response :not_found
    assert_equal @nostock.id, order.reload.seller_dealer_id
  end

  test "orders placed before open sourcing keep the old rules: only stocked dealers are alerted and stock is required" do
    place(quoted: "90")
    order = B2bOrder.find(data["id"])
    order.update!(open_sourcing: false)
    order.b2b_order_offers.destroy_all
    DealerBroadcastTracker.where(b2b_order_id: order.id).delete_all

    MetaWhatsappCloudService.stub(:new, ->(*) { FakeWhatsapp.new }) do
      B2bOrderBroadcastService.new(order: order, actor: @buyer, current_radius: 10).initial_broadcast!
    end
    assert_equal [@stocked.id], B2bOrderOffer.where(b2b_order_id: order.id).pluck(:dealer_id)
  end
end
