module Api
  # GET /api/product_history/:kind/:id - purchase/sell history of one listing (owner dealer or admin).
  class ProductHistoryController < ApplicationController
    def show
      klass = ProductHistoryService::KINDS[params[:kind].to_s]
      return render json: { error: "Unknown history type" }, status: :not_found unless klass

      record = klass.find_by(id: params[:id])
      return render json: { error: "Not found" }, status: :not_found unless record
      return render json: { error: "Access denied" }, status: :forbidden unless allowed?(record)

      service = ProductHistoryService.new(record, admin: current_admin.present?)
      status = params[:status].to_s
      rows = status.present? && status != "all" ? service.rows.select { |r| r[:status].to_s == status } : service.rows
      per_page = (params[:per_page] || 20).to_i.clamp(1, 100)
      page = [ params[:page].to_i, 1 ].max
      total_pages = [ (rows.size / per_page.to_f).ceil, 1 ].max

      render json: {
        subject: service.subject,
        data: rows.slice((page - 1) * per_page, per_page) || [],
        meta: { current_page: page, total_pages: total_pages, total_count: rows.size, summary: service.summary }
      }, status: :ok
    end

    private

    def allowed?(record)
      if current_admin.present?
        return admin_allowed?(record)
      end

      current_dealer.present? && owner_id(record) == current_dealer.id
    end

    def owner_id(record)
      record.dealer_id
    end

    def admin_allowed?(record)
      return true if current_admin.super_admin?

      case record
      when WholesalerPost
        current_admin.can_access?(:wholesaler_posts, :read) && current_admin.accessible_wholesale_posts(WholesalerPost.where(id: record.id)).exists?
      when DealerOffer
        current_admin.can_access?(:dealer_offers, :read) && current_admin.accessible_dealer_offers(DealerOffer.where(id: record.id)).exists?
      when DealerProduct
        current_admin.can_access?(:dealer_products, :read) && current_admin.accessible_dealers(Dealer.where(id: record.dealer_id)).exists?
      else
        false
      end
    end
  end
end
