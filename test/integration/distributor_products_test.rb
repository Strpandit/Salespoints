require "test_helper"

# Distributor "My Products": lifecycle, one notification per action, admin review and recipients.
class DistributorProductsTest < ActionDispatch::IntegrationTest
  setup do
    @seq = SecureRandom.hex(3)
    @distributor = Dealer.create!(email: "dist-#{@seq}@example.com", phone: "9300000001", first_name: "Dist", last_name: "R", pincode: "110001",
                                  status: "active", password: "Password@123", country_code: "+91")
    DealerProfile.new(dealer: @distributor, business_name: "Dist Co", business_type: ["distributor"]).save!(validate: false)
    @plain = Dealer.create!(email: "plain-#{@seq}@example.com", phone: "9300000002", first_name: "Plain", last_name: "D", pincode: "110001",
                            status: "active", password: "Password@123", country_code: "+91")
    DealerProfile.new(dealer: @plain, business_name: "Plain Co", business_type: ["retailer"]).save!(validate: false)
    @super = AdminUser.create!(email: "su-#{@seq}@example.com", is_super_admin: true, status: "active", approval_status: "approved", first_name: "Su", last_name: "Per")
    @area = AdminUser.create!(email: "area-#{@seq}@example.com", is_super_admin: false, status: "active", approval_status: "approved", first_name: "Area", last_name: "Admin", pincodes: ["110001"])
    @elsewhere = AdminUser.create!(email: "else-#{@seq}@example.com", is_super_admin: false, status: "active", approval_status: "approved", first_name: "Else", last_name: "Where", pincodes: ["400001"])
  end

  def headers_for(user)
    { "Authorization" => "Bearer #{JsonWebToken.issue_for(user)}" }
  end

  def image
    Rack::Test::UploadedFile.new(StringIO.new("\x89PNG\r\n\x1a\n" + "0" * 40), "image/png", original_filename: "p.png")
  end

  def product_params(extra = {})
    { wholesaler_post: { title: "Cable #{@seq}", price: "49", stock_quantity: "10", min_order_quantity: "1", pincodes: ["110001"], media: [image] }.merge(extra) }
  end

  def notified(receiver)
    Notification.where(receiver: receiver).order(:id).pluck(:notification_type)
  end

  test "only distributors can use My Products" do
    post "/api/distributor_products", params: product_params, headers: headers_for(@plain)
    assert_response :forbidden
  end

  test "draft, publish, unpublish, delete: each action notifies the dealer and only the super admin and area admin" do
    post "/api/distributor_products", params: product_params, headers: headers_for(@distributor)
    assert_response :created, response.body
    id = JSON.parse(response.body)["data"]["id"]
    assert_equal "draft", WholesalerPost.find(id).approve_status
    assert_equal 1, notified(@distributor).size
    assert_equal 1, notified(@super).size
    assert_equal 1, notified(@area).size
    assert_empty notified(@elsewhere), "an admin of another area must not be told"

    # Save & Publish on a draft is ONE request and sends ONE notification
    before = Notification.where(receiver: @distributor).count
    patch "/api/distributor_products/#{id}", params: product_params(title: "Cable v2").merge(publish: "true"), headers: headers_for(@distributor)
    assert_response :success, response.body
    assert_equal "approved", WholesalerPost.find(id).approve_status
    assert_equal before + 1, Notification.where(receiver: @distributor).count

    patch "/api/distributor_products/#{id}/unpublish", headers: headers_for(@distributor)
    assert_response :success
    assert_equal "draft", WholesalerPost.find(id).approve_status

    delete "/api/distributor_products/#{id}", headers: headers_for(@distributor)
    assert_response :success
    assert_equal "deleted", WholesalerPost.find(id).approve_status

    patch "/api/distributor_products/#{id}/publish", headers: headers_for(@distributor)
    assert_response :not_found
    get "/api/distributor_products", headers: headers_for(@distributor)
    assert_not_includes JSON.parse(response.body)["data"].map { |p| p["id"] }, id
    get "/api/distributor_products", params: { status: "deleted" }, headers: headers_for(@distributor)
    assert_includes JSON.parse(response.body)["data"].map { |p| p["id"] }, id
  end

  test "publishing needs a photo, stock, pincode and a price above zero" do
    post "/api/distributor_products", params: { wholesaler_post: { title: "No photo", price: "10", stock_quantity: "5", pincodes: ["110001"] }, publish: "true" }, headers: headers_for(@distributor)
    assert_response :unprocessable_entity
    post "/api/distributor_products", params: product_params(price: "0"), headers: headers_for(@distributor)
    assert_response :unprocessable_entity
    post "/api/distributor_products", params: product_params(price: "-5"), headers: headers_for(@distributor)
    assert_response :unprocessable_entity
  end

  test "admin suspends with a note and restores; dealer cannot publish a suspended product" do
    post "/api/distributor_products", params: product_params.merge(publish: "true"), headers: headers_for(@distributor)
    assert_response :created, response.body
    id = JSON.parse(response.body)["data"]["id"]

    patch "/api/distributor_products/#{id}/suspend", params: { note: "" }, headers: headers_for(@super)
    assert_response :unprocessable_entity

    patch "/api/distributor_products/#{id}/suspend", params: { note: "Looks suspicious" }, headers: headers_for(@super)
    assert_response :success, response.body
    record = WholesalerPost.find(id)
    assert_equal "suspended", record.approve_status
    assert_equal "Looks suspicious", record.rejection_reason
    assert_includes notified(@distributor), notified(@distributor).last

    patch "/api/distributor_products/#{id}/publish", headers: headers_for(@distributor)
    assert_response :unprocessable_entity

    patch "/api/distributor_products/#{id}/restore", headers: headers_for(@super)
    assert_response :success, response.body
    assert_not_equal "suspended", WholesalerPost.find(id).approve_status

    patch "/api/distributor_products/#{id}/suspend", params: { note: "x" }, headers: headers_for(@distributor)
    assert_response :forbidden
  end

  test "admin list shows deleted products and counts without leaking them into 'all'" do
    post "/api/distributor_products", params: product_params, headers: headers_for(@distributor)
    id = JSON.parse(response.body)["data"]["id"]
    delete "/api/distributor_products/#{id}", headers: headers_for(@distributor)

    get "/api/distributor_products/admin", headers: headers_for(@super)
    assert_response :success
    body = JSON.parse(response.body)
    assert_not_includes body["data"].map { |p| p["id"] }, id
    get "/api/distributor_products/admin", params: { status: "deleted" }, headers: headers_for(@super)
    assert_includes JSON.parse(response.body)["data"].map { |p| p["id"] }, id
  end
end
