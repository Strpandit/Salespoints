# Purchase / sell history of one listing: who bought it, when, how many, at what price.
# Used for bulk deals / distributor products (WholesalerPost), Offer Mart offers (DealerOffer) and
# dealer inventory products (DealerProduct). Rows carry ids so clients can link buyer, product and order.
class ProductHistoryService
  KINDS = {
    "wholesaler_post" => WholesalerPost,
    "dealer_offer" => DealerOffer,
    "dealer_product" => DealerProduct
  }.freeze
  INACTIVE_STATUSES = %w[rejected cancelled expired].freeze

  def initialize(record, admin: false)
    @record = record
    @admin = admin
  end

  def self.kind_for(record)
    KINDS.key(record.class)
  end

  def rows
    @rows ||= build_rows.sort_by { |r| r[:ordered_at] || Time.at(0) }.reverse
  end

  def summary
    active = rows.reject { |r| INACTIVE_STATUSES.include?(r[:status].to_s) || r[:item_status].to_s == "rejected" }
    {
      orders: rows.size,
      active_orders: active.size,
      units_sold: active.sum { |r| r[:quantity].to_i },
      amount: active.sum { |r| r[:total_price].to_f }.round(2)
    }
  end

  def subject
    {
      kind: self.class.kind_for(@record),
      id: @record.id,
      title: subject_title,
      status: @record.try(:approve_status)
    }
  end

  private

  def subject_title
    case @record
    when WholesalerPost then @record.title
    when DealerOffer then @record.display_title
    when DealerProduct then [ @record.product&.name, @record.product_variant&.variant_sku ].compact.join(" - ")
    end
  end

  def build_rows
    case @record
    when WholesalerPost then b2b_rows(@record.b2b_order_items)
    when DealerProduct then b2b_rows(@record.b2b_order_items) + b2c_rows(OrderItem.where(dealer_product_id: @record.id))
    when DealerOffer then offer_rows
    else []
    end
  end

  def b2b_rows(items)
    items.includes(b2b_order: { buyer_dealer: :dealer_profile }).map do |item|
      order = item.b2b_order
      next unless order

      row(kind: "b2b", order: order, ref: order.reference_number, quantity: item.quantity, unit: item.unit_price,
          total: item.total_price, item_status: item.status, status: order.status, ordered: order.created_at,
          buyer: dealer_buyer(order.buyer_dealer), accepted: order.accepted_at)
    end.compact
  end

  def b2c_rows(items)
    items.includes(order: :buyer).map do |item|
      order = item.order
      next unless order

      row(kind: "b2c", order: order, ref: order.order_number, quantity: item.quantity, unit: item.unit_price,
          total: item.total_price, status: order.status, ordered: order.placed_at || order.created_at,
          buyer: order_buyer(order), accepted: order.accepted_at)
    end.compact
  end

  def offer_rows
    Order.where(dealer_offer_id: @record.id).includes(:order_items, :buyer).map do |order|
      qty = order.order_items.sum(&:quantity)
      unit = order.order_items.first&.unit_price || @record.offer_price
      row(kind: "offer_mart", order: order, ref: order.order_number, quantity: qty, unit: unit,
          total: order.total_amount, status: order.status, ordered: order.placed_at || order.created_at,
          buyer: order_buyer(order), accepted: order.accepted_at)
    end
  end

  def row(kind:, order:, ref:, quantity:, unit:, total:, status:, ordered:, buyer:, accepted: nil, item_status: nil)
    {
      kind: kind,
      order_id: order.id,
      reference_number: ref.presence || "##{order.id}",
      status: status,
      item_status: item_status,
      quantity: quantity.to_i,
      unit_price: unit.to_f,
      total_price: total.to_f,
      payment_method: order.payment_method,
      payment_status: order.payment_status,
      ordered_at: ordered,
      accepted_at: accepted,
      shipped_at: order.try(:shipped_at),
      delivered_at: order.try(:delivered_at),
      cancelled_at: order.try(:cancelled_at),
      buyer: buyer
    }
  end

  def dealer_buyer(dealer)
    return { type: "Dealer", id: nil, label: "Deleted dealer" } unless dealer

    info = { type: "Dealer", id: dealer.id, label: dealer.dealer_profile&.business_name.presence || dealer.dealer_code, dealer_code: dealer.dealer_code, pincode: dealer.pincode }
    contact(info, dealer)
  end

  def order_buyer(order)
    buyer = order.buyer
    return { type: order.buyer_type, id: nil, label: "Deleted user" } unless buyer
    return dealer_buyer(buyer) if buyer.is_a?(Dealer)

    contact({ type: "Account", id: buyer.id, label: buyer.full_name.presence || "Customer" }, buyer)
  end

  # Contact details are for admins only; dealers see business name, code and pincode.
  def contact(info, person)
    return info unless @admin

    info.merge(name: person.try(:full_name), email: person.try(:email), phone: person.try(:phone))
  end
end
