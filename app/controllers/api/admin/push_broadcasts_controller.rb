module Api
  module Admin
    # Push announcements to all mobile users. Super Admin only - no other staff role can see or call this.
    class PushBroadcastsController < Api::ApplicationController
      before_action :require_super_admin!
      before_action :set_broadcast, only: [:show, :update, :cancel, :destroy]

      # GET /api/admin/push_broadcasts
      def index
        scope = PushBroadcast.includes(:created_by).recent
        scope = scope.where(status: params[:status]) if PushBroadcast::STATUSES.include?(params[:status].to_s)
        page = [params[:page].to_i, 1].max
        per_page = params[:per_page].to_i.clamp(1, 100)
        per_page = 20 if params[:per_page].blank?
        total = scope.count

        render json: {
          data: scope.offset((page - 1) * per_page).limit(per_page).map { |b| payload(b) },
          meta: { page: page, per_page: per_page, total: total, total_pages: (total.to_f / per_page).ceil },
          stats: {
            sent: PushBroadcast.where(status: "sent").count,
            scheduled: PushBroadcast.where(status: "scheduled").count,
            failed: PushBroadcast.where(status: "failed").count
          }
        }, status: :ok
      end

      def show
        render json: { data: payload(@broadcast) }, status: :ok
      end

      # GET /api/admin/push_broadcasts/preview?audience=&platform=  -> how many devices would receive it
      def preview
        draft = PushBroadcast.new(audience: params[:audience].presence || "all", platform: params[:platform].presence || "all")
        unless PushBroadcast::AUDIENCES.include?(draft.audience) && PushBroadcast::PLATFORMS.include?(draft.platform)
          return render json: { error: "Invalid audience or platform" }, status: :unprocessable_entity
        end

        render json: { data: { devices: draft.estimated_recipients } }, status: :ok
      end

      # POST /api/admin/push_broadcasts   (send_now: true => immediately, else scheduled_at is required)
      def create
        broadcast = PushBroadcast.new(broadcast_params)
        broadcast.created_by = current_admin
        send_now = ActiveModel::Type::Boolean.new.cast(params.dig(:push_broadcast, :send_now))
        broadcast.scheduled_at = Time.current if send_now
        broadcast.status = "scheduled"

        if broadcast.scheduled_at.present? && !send_now && broadcast.scheduled_at < 1.minute.ago
          return render json: { error: "Schedule time must be in the future" }, status: :unprocessable_entity
        end
        if PushBroadcast.where(title: broadcast.title, body: broadcast.body).where("created_at > ?", 2.minutes.ago).where.not(status: "cancelled").exists?
          return render json: { error: "The same announcement was just created. Please wait a couple of minutes before repeating it." }, status: :unprocessable_entity
        end

        if broadcast.save
          SendPushBroadcastJob.perform_later(broadcast.id) if send_now
          render json: { data: payload(broadcast), message: send_now ? "Announcement is being sent" : "Announcement scheduled" }, status: :created
        else
          render json: { error: broadcast.errors.full_messages }, status: :unprocessable_entity
        end
      end

      # PATCH/PUT /api/admin/push_broadcasts/:id  (only while still scheduled)
      def update
        return render json: { error: "Only scheduled announcements can be edited" }, status: :unprocessable_entity unless @broadcast.editable?

        attrs = broadcast_params
        if attrs[:scheduled_at].present? && Time.zone.parse(attrs[:scheduled_at].to_s).to_f < 1.minute.ago.to_f
          return render json: { error: "Schedule time must be in the future" }, status: :unprocessable_entity
        end

        if @broadcast.update(attrs)
          render json: { data: payload(@broadcast), message: "Announcement updated" }, status: :ok
        else
          render json: { error: @broadcast.errors.full_messages }, status: :unprocessable_entity
        end
      end

      # PATCH /api/admin/push_broadcasts/:id/cancel
      def cancel
        updated = PushBroadcast.where(id: @broadcast.id, status: "scheduled").update_all(status: "cancelled", updated_at: Time.current)
        return render json: { error: "Only scheduled announcements can be cancelled (it may have just started sending)" }, status: :unprocessable_entity if updated.zero?

        render json: { data: payload(@broadcast.reload), message: "Announcement cancelled" }, status: :ok
      end

      # DELETE /api/admin/push_broadcasts/:id  (history cleanup; not while sending)
      def destroy
        return render json: { error: "Cannot delete an announcement that is being sent" }, status: :unprocessable_entity if @broadcast.status == "sending"

        @broadcast.destroy
        render json: { message: "Announcement deleted" }, status: :ok
      end

      private

      def require_super_admin!
        return if current_admin&.super_admin?

        render json: { error: "Access denied. Only Super Admin can send push announcements." }, status: :forbidden
      end

      def set_broadcast
        @broadcast = PushBroadcast.find(params[:id])
      end

      def broadcast_params
        params.require(:push_broadcast).permit(:title, :body, :image_url, :audience, :platform, :save_to_inbox, :scheduled_at)
      end

      def payload(b)
        {
          id: b.id, title: b.title, body: b.body, image_url: b.image_url, audience: b.audience, platform: b.platform,
          save_to_inbox: b.save_to_inbox, status: b.status, scheduled_at: b.scheduled_at, started_at: b.started_at,
          completed_at: b.completed_at, total_recipients: b.total_recipients, success_count: b.success_count,
          failure_count: b.failure_count, error_message: b.error_message, editable: b.editable?,
          created_by: b.created_by ? "#{b.created_by.first_name} #{b.created_by.last_name}".strip.presence || b.created_by.email : nil,
          created_at: b.created_at
        }
      end
    end
  end
end
