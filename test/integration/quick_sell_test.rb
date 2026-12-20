require "test_helper"
require "minitest/mock"

# "Sell": a dealer offers stock to every dealer in range with a ringing alert; the first to accept buys it all,
# otherwise the post becomes a normal bulk deal waiting for admin review.
class QuickSellTest < ActionDispatch::IntegrationTest
  class FakeWhatsapp
    def method_missing(*) = true
    def respond_to_missing?(*) = true
  end

  setup do
    @seq = SecureRandom.hex(3)
    @seller = make_dealer("seller", "9500000001", 28.6139, 77.2090, radius: 10)
    @near = make_dealer("near", "9500000002", 28.6200, 77.2100)
    @near2 = make_dealer("near2", "9500000003", 28.6150, 77.2000)
    @far = make_dealer("far", "9500000004", 19.0760, 72.8777)
    @super = AdminUser.create!(email: "su-#{@seq}@example.com", is_super_admin: true, status: "active", approval_status: "approved", first_name: "Su", last_name: "Per")
    @area = AdminUser.create!(email: "area-#{@seq}@example.com", is_super_admin: false, status: "active", approval_status: "approved", first_name: "Area", last_name: "Admin", pincodes: ["110001"])
    @elsewhere = AdminUser.create!(email: "else-#{@seq}@example.com", is_super_admin: false, status: "active", approval_status: "approved", first_name: "Else", last_name: "Where", pincodes: ["400001"])
  end

  def make_dealer(name, phone, lat, lng, radius: 25)
    dealer = Dealer.create!(email: "#{name}-#{@seq}@example.com", phone: phone, first_name: name, last_name: "T", pincode: "110001",
                            status: "active", password: "Password@123", country_code: "+91")
    DealerProfile.new(dealer: dealer, business_name: "#{name} Co", business_type: ["retailer"], business_address: "Delhi").save!(validate: false)
    DealerLocation.create!(dealer: dealer, latitude: lat, longitude: lng, service_radius_km: radius, is_active: true)
    dealer
  end

  def headers_for(user)
    { "Authorization" => "Bearer #{JsonWebToken.issue_for(user)}" }
  end

  def image
    Rack::Test::UploadedFile.new(StringIO.new("\x89PNG\r\n\x1a\n" + "0" * 40), "image/png", original_filename: "p.png")
  end

  def sell_params(extra = {})
    { wholesaler_post: { title: "Router #{@seq}", price: "500", stock_quantity: "20", min_order_quantity: "1", live_days: "7",
                         modal_no: "R-1", pincodes: ["110001"], media: [image] }.merge(extra) }
  end

  def sell(extra = {}, as: @seller)
    post "/api/wholesaler_posts/quick_sell", params: sell_params(extra), headers: headers_for(as)
  end

  def data
    JSON.parse(response.body)["data"]
  end

  def error
    JSON.parse(response.body)["error"]
  end

  def alerts_for(dealer)
    Notification.where(receiver: dealer, notification_type: QuickSellService::ALERT_KIND)
  end

  def accept(post_id, as:)
    MetaWhatsappCloudService.stub(:new, ->(*) { FakeWhatsapp.new }) do
      post "/api/wholesaler_posts/#{post_id}/accept_quick_sell", headers: headers_for(as)
    end
  end

  test "Sell rings every dealer in range, not the seller or far dealers, and tells the admins at once" do
    sell
    assert_response :created, response.body
    post_record = WholesalerPost.find(data["id"])
    assert_equal "broadcasting", post_record.approve_status
    assert post_record.quick_sell_expires_at > Time.current
    assert_equal 2, JSON.parse(response.body)["quick_sell"]["recipients_count"]

    assert_equal 1, alerts_for(@near).count
    assert_equal 1, alerts_for(@near2).count
    assert_empty alerts_for(@far)
    assert_empty alerts_for(@seller)
    note = alerts_for(@near).last
    assert_equal 20, note.payload["quantity"]
    assert_equal 500.0, note.payload["price"]
    assert_equal 30, note.payload["ring_seconds"]
    assert_equal "Salespoints India", note.payload["seller_code"]
    assert_not_includes note.payload.to_json, @seller.email

    assert_equal 1, Notification.where(receiver: @super, notification_type: "wholesaler_quick_sell_created").count
    assert_equal 1, Notification.where(receiver: @area, notification_type: "wholesaler_quick_sell_created").count
    assert_empty Notification.where(receiver: @elsewhere)
  end

  test "a ringing Sell is hidden from the marketplace and from the admin review list" do
    sell
    id = data["id"]
    get "/api/wholesaler_posts", params: { feed: "others" }, headers: headers_for(@near)
    assert_not_includes JSON.parse(response.body)["data"].map { |p| p["id"] }, id
    get "/api/wholesaler_posts", headers: headers_for(@super)
    assert_not_includes JSON.parse(response.body)["data"].map { |p| p["id"] }, id
    patch "/api/wholesaler_posts/#{id}/approve", headers: headers_for(@super)
    assert_response :not_found
    assert_equal "broadcasting", WholesalerPost.find(id).approve_status
  end

  test "the details are validated" do
    sell({ pincodes: [] })
    assert_response :unprocessable_entity
    sell({ price: "0" })
    assert_response :unprocessable_entity
    sell({ price: "-5" })
    assert_response :unprocessable_entity
    sell({ stock_quantity: "0" })
    assert_response :unprocessable_entity
    assert_equal "Stock must be at least 1 unit", error
    DealerLocation.where(dealer: @seller).delete_all
    sell
    assert_response :unprocessable_entity
    assert_match(/business location/, error)
    assert_equal 0, WholesalerPost.where(dealer: @seller).count
  end

  test "the first dealer to accept buys the whole stock; the second is refused; the flow continues as a normal bulk-deal order" do
    sell
    id = data["id"]

    accept(id, as: @near)
    assert_response :created, response.body
    order = B2bOrder.find(JSON.parse(response.body)["data"]["id"])
    assert_equal @near.id, order.buyer_dealer_id
    assert_equal @seller.id, order.seller_dealer_id
    assert_equal "WholesalerPost", order.source_type
    assert order.is_direct_buy
    assert_equal 20, order.b2b_order_items.first.quantity
    assert_equal 10_000, order.total_amount
    assert_equal "pending_request", order.status
    assert_equal 1, order.b2b_order_offers.where(dealer: @seller, status: "open").count

    post_record = WholesalerPost.find(id)
    assert_equal "sold", post_record.approve_status
    assert_equal order.id, post_record.quick_sell_order_id

    accept(id, as: @near2)
    assert_response :unprocessable_entity
    assert_match(/already accepted/, error)
    assert_equal 1, B2bOrder.where(source_type: "WholesalerPost", source_id: id).count

    assert_equal 1, Notification.where(receiver: @seller, notification_type: "wholesaler_quick_sell_accepted").count
    assert_equal 1, Notification.where(receiver: @super, notification_type: "wholesaler_quick_sell_accepted_admin").count

    # a sold post cannot be edited or approved back into the marketplace
    patch "/api/wholesaler_posts/#{id}", params: { wholesaler_post: { title: "x" } }, headers: headers_for(@seller)
    assert_response :unprocessable_entity
    patch "/api/wholesaler_posts/#{id}/approve", headers: headers_for(@super)
    assert_response :not_found
    assert_equal "sold", WholesalerPost.find(id).approve_status
  end

  test "an accepted Sell that is never paid expires and can be re-uploaded" do
    sell
    id = data["id"]
    accept(id, as: @near)
    order = B2bOrder.find(JSON.parse(response.body)["data"]["id"])

    order.update!(status: "cancelled", request_status: "expired_request")
    post_record = WholesalerPost.find(id)
    assert_equal "approved", post_record.approve_status
    assert post_record.is_expired?
    assert post_record.can_reupload?
    assert_equal 1, Notification.where(receiver: @seller, notification_type: "wholesaler_quick_sell_expired").count

    post "/api/wholesaler_posts/#{id}/reupload", headers: headers_for(@seller)
    assert_response :success, response.body
    assert_equal "pending", WholesalerPost.find(id).approve_status
  end

  test "only a dealer who was alerted can accept, never the seller, and never after the ring ended" do
    sell
    id = data["id"]
    accept(id, as: @far)
    assert_response :unprocessable_entity
    assert_match(/not sent to you/, error)
    accept(id, as: @seller)
    assert_response :unprocessable_entity
    assert_match(/own offer/, error)

    travel_to 40.seconds.from_now do
      accept(id, as: @near)
      assert_response :unprocessable_entity
      assert_match(/expired/, error)
    end
    assert_equal "broadcasting", WholesalerPost.find(id).approve_status
  end

  test "if nobody accepts, the post becomes a normal pending bulk deal for admin review" do
    sell
    id = data["id"]
    QuickSellService.settle!(id)
    assert_equal "broadcasting", WholesalerPost.find(id).approve_status, "still ringing, nothing happens early"

    travel_to 40.seconds.from_now do
      QuickSellExpiryJob.perform_now(id)
      post_record = WholesalerPost.find(id)
      assert_equal "pending", post_record.approve_status
      assert_equal 1, Notification.where(receiver: @super, notification_type: "wholesaler_post_created").count
      assert_equal 1, Notification.where(receiver: @seller, notification_type: "wholesaler_quick_sell_unclaimed").count

      get "/api/wholesaler_posts/pending", headers: headers_for(@super)
      assert_includes JSON.parse(response.body)["data"].map { |p| p["id"] }, id

      QuickSellExpiryJob.perform_now(id)
      assert_equal 1, Notification.where(receiver: @super, notification_type: "wholesaler_post_created").count, "settling twice must not notify twice"

      accept(id, as: @near)
      assert_response :unprocessable_entity
      assert_match(/ended/, error)
    end

    patch "/api/wholesaler_posts/#{id}/approve", headers: headers_for(@super)
    assert_response :success
    get "/api/wholesaler_posts", params: { feed: "others" }, headers: headers_for(@near)
    assert_includes JSON.parse(response.body)["data"].map { |p| p["id"] }, id
  end

  test "the sweeper settles Sells whose job was lost" do
    sell
    id = data["id"]
    travel_to 60.seconds.from_now do
      QuickSellExpiryJob.perform_now
      assert_equal "pending", WholesalerPost.find(id).approve_status
    end
  end

  test "with nobody in range the post goes straight to admin review" do
    DealerLocation.where(dealer: [@near, @near2]).update_all(latitude: 19.0, longitude: 72.8)
    sell
    assert_response :created
    assert_equal "pending", WholesalerPost.find(data["id"]).approve_status
    assert_match(/No dealers were found nearby/, JSON.parse(response.body)["message"])
  end

  test "one Sell at a time; a ringing post cannot be edited or deleted" do
    sell
    id = data["id"]
    sell
    assert_response :unprocessable_entity
    assert_match(/still ringing/, error)
    patch "/api/wholesaler_posts/#{id}", params: { wholesaler_post: { title: "x" } }, headers: headers_for(@seller)
    assert_response :unprocessable_entity
    delete "/api/wholesaler_posts/#{id}", headers: headers_for(@seller)
    assert_response :unprocessable_entity
    assert_equal "broadcasting", WholesalerPost.find(id).approve_status
  end

  test "normal bulk-deal posting is unchanged" do
    post "/api/wholesaler_posts", params: sell_params, headers: headers_for(@seller)
    assert_response :created, response.body
    assert_equal "pending", WholesalerPost.find(data["id"]).approve_status
    assert_empty alerts_for(@near)
  end
end
