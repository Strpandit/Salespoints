# In-app + push + email notifications for the distributor "My Products" flow.
class DistributorProductNotificationService
  CHANNELS = { push: true, in_app: true, email: true, whatsapp: false, sms: false }.freeze

  class << self
    # Distributor published a product: confirm to the distributor, tell admins, and tell matching dealers.
    def notify_published!(post)
      notify_owner!(post, kind: "distributor_product_published", title: "Product Published",
                    message: "Your product \"#{post.title}\" is now live for dealers in your serviceable pincodes.",
                    theme: "success", cta_text: "View My Products")
      notify_admins!(post, kind: "distributor_product_published_admin", title: "Distributor Published a Product",
                     message: "#{dealer_label(post.dealer)} published \"#{post.title}\". Review it and unpublish with a note if anything looks suspicious.",
                     theme: "info", cta_path: "/admin/distributor-products", cta_text: "Review Product", route: "AdminDistributorProducts")
      notify_matching_dealers!(post)
    rescue StandardError => e
      Rails.logger.error("[DistributorProductNotificationService] notify_published! failed: #{e.message}")
    end

    def notify_created_draft!(post)
      notify_owner!(post, kind: "distributor_product_created", title: "Product Saved as Draft",
                    message: "Your product \"#{post.title}\" was saved as a draft. Publish it when you are ready.",
                    theme: "info", cta_text: "Open My Products")
      notify_admins!(post, kind: "distributor_product_created_admin", title: "Distributor Added a Product",
                     message: "#{dealer_label(post.dealer)} added \"#{post.title}\" as a draft.",
                     theme: "info", cta_path: "/admin/distributor-products", cta_text: "Open", route: "AdminDistributorProducts")
    rescue StandardError => e
      Rails.logger.error("[DistributorProductNotificationService] notify_created_draft! failed: #{e.message}")
    end

    def notify_updated!(post)
      live = post.published? ? " It is live, so dealers see the changes now." : ""
      notify_owner!(post, kind: "distributor_product_updated", title: "Product Updated",
                    message: "Your product \"#{post.title}\" was updated.#{live}",
                    theme: "info", cta_text: "Open My Products")
      notify_admins!(post, kind: "distributor_product_updated_admin", title: "Distributor Updated a Product",
                     message: "#{dealer_label(post.dealer)} updated \"#{post.title}\" (#{post.approve_status}).",
                     theme: "info", cta_path: "/admin/distributor-products", cta_text: "Open", route: "AdminDistributorProducts")
    rescue StandardError => e
      Rails.logger.error("[DistributorProductNotificationService] notify_updated! failed: #{e.message}")
    end

    def notify_deleted!(post)
      notify_owner!(post, kind: "distributor_product_deleted", title: "Product Deleted",
                    message: "Your product \"#{post.title}\" was deleted and is no longer visible to anyone.",
                    theme: "warning", cta_text: "Open My Products")
      notify_admins!(post, kind: "distributor_product_deleted_admin", title: "Distributor Deleted a Product",
                     message: "#{dealer_label(post.dealer)} deleted \"#{post.title}\".",
                     theme: "warning", cta_path: "/admin/distributor-products", cta_text: "Open", route: "AdminDistributorProducts")
    rescue StandardError => e
      Rails.logger.error("[DistributorProductNotificationService] notify_deleted! failed: #{e.message}")
    end

    def notify_unpublished_by_owner!(post)
      notify_owner!(post, kind: "distributor_product_unpublished", title: "Product Unpublished",
                    message: "Your product \"#{post.title}\" is no longer visible to dealers. You can publish it again anytime.",
                    theme: "warning", cta_text: "Open My Products")
      notify_admins!(post, kind: "distributor_product_unpublished_admin", title: "Distributor Unpublished a Product",
                     message: "#{dealer_label(post.dealer)} unpublished \"#{post.title}\".",
                     theme: "warning", cta_path: "/admin/distributor-products", cta_text: "Open", route: "AdminDistributorProducts")
    rescue StandardError => e
      Rails.logger.error("[DistributorProductNotificationService] notify_unpublished_by_owner! failed: #{e.message}")
    end

    def notify_suspended!(post, admin)
      note = post.rejection_reason.to_s
      notify_owner!(post, kind: "distributor_product_suspended", title: "Product Unpublished by Admin",
                    message: "Your product \"#{post.title}\" was taken down by the admin team. Reason: #{note}", actor: admin,
                    theme: "danger", cta_text: "View Details")
      # Other admins who can review get a copy of what was done and why.
      notify_admins!(post, kind: "distributor_product_suspended_admin", title: "Distributor Product Suspended",
                     message: "\"#{post.title}\" by #{dealer_label(post.dealer)} was unpublished by #{admin&.email || 'an admin'}. Note: #{note}",
                     theme: "danger", cta_path: "/admin/distributor-products", cta_text: "Open", route: "AdminDistributorProducts",
                     actor: admin, skip: admin)
    rescue StandardError => e
      Rails.logger.error("[DistributorProductNotificationService] notify_suspended! failed: #{e.message}")
    end

    def notify_restored!(post, admin)
      notify_owner!(post, kind: "distributor_product_restored", title: "Product Restored by Admin",
                    message: "The admin team lifted the suspension on \"#{post.title}\". It is saved as a draft - publish it when you are ready.",
                    actor: admin, theme: "success", cta_text: "Open My Products")
      notify_admins!(post, kind: "distributor_product_restored_admin", title: "Distributor Product Restored",
                     message: "\"#{post.title}\" by #{dealer_label(post.dealer)} was restored by #{admin&.email || 'an admin'}.",
                     theme: "success", cta_path: "/admin/distributor-products", cta_text: "Open", route: "AdminDistributorProducts",
                     actor: admin, skip: admin)
    rescue StandardError => e
      Rails.logger.error("[DistributorProductNotificationService] notify_restored! failed: #{e.message}")
    end

    private

    def notify_owner!(post, kind:, title:, message:, theme:, cta_text:, actor: nil)
      dealer = post.dealer
      return unless dealer

      NotificationService.deliver(
        recipient: dealer, actor: actor || dealer, notifiable: post, kind: kind, title: title, message: message,
        payload: payload_for(post, route: "DealerMyProducts", path: "/dealer/my-products", screen: "DealerMyProducts", app_params: {}),
        delivery_channels: CHANNELS
      )
      DistributorProductMailer.notice(post.id, dealer.email, title, message, theme, "/dealer/my-products", cta_text).deliver_later if dealer.email.present?
    end

    def notify_admins!(post, kind:, title:, message:, theme:, cta_path:, cta_text:, route:, actor: nil, skip: nil)
      admin_recipients(post).each do |admin|
        next if skip && admin.id == skip.id

        NotificationService.deliver(
          recipient: admin, actor: actor || post.dealer, notifiable: post, kind: kind, title: title, message: message,
          payload: payload_for(post, route: route, path: cta_path, screen: "AdminDistributorProducts", app_params: {}), delivery_channels: CHANNELS
        )
        DistributorProductMailer.notice(post.id, admin.email, title, message, theme, cta_path, cta_text).deliver_later if admin.email.present?
      end
    end

    # Same targeting as bulk deals: active dealers whose pincode is one of the product's serviceable pincodes.
    def notify_matching_dealers!(post)
      target_pincodes = Array(post.pincodes).map(&:to_s).reject(&:blank?)
      return if target_pincodes.empty?

      price_text = post.price.present? ? "at ₹#{post.price.to_f.round(2)}" : ""
      title = "📦 New Distributor Product Live!"
      message = "#{post.title} #{price_text} is now available from a distributor. Check it out in B2B Products > Distributor Products.".squish

      Dealer.where(status: "active", deleted_at: nil, pincode: target_pincodes).where.not(id: post.dealer_id).find_each do |target|
        NotificationService.deliver(
          recipient: target, actor: post.dealer, notifiable: post, kind: "new_distributor_product", title: title, message: message,
          payload: payload_for(post, route: "DealerB2BProducts", path: "/dealer/b2b/shop?tab=distributor&post_id=#{post.id}",
                               screen: "DealerTabs", app_params: { screen: "DealerB2BProducts", tab: "distributor", postId: post.id }),
          delivery_channels: CHANNELS
        )
        DistributorProductMailer.notice(post.id, target.email, title, message, "info",
                                        "/dealer/b2b/shop?tab=distributor&post_id=#{post.id}", "View Product").deliver_later if target.email.present?
      end
    end

    # `screen` + `params` are what the mobile app opens on tap; `path` is what the website opens.
    def payload_for(post, route:, path:, screen: nil, app_params: {})
      data = {
        post_id: post.id, title: post.title, price: post.price.to_f,
        approve_status: post.approve_status, seller_code: "Salespoints India",
        path: path, url: path, link: path, route: route
      }
      data[:screen] = screen if screen
      data[:params] = app_params if screen
      data
    end

    # Only super admins and the admin(s) assigned to the product's pincodes are told, never every admin.
    def admin_recipients(post)
      recipients = AdminUser.where(is_super_admin: true, status: "active").to_a
      recipients += AdminUser.joins(:roles).where(status: "active", roles: { name: "super_admin" }).to_a
      if post.pincodes.present?
        recipients += AdminUser.where(status: "active").where("pincodes && ARRAY[?]::varchar[]", post.pincodes).to_a
      end
      recipients.uniq(&:id)
    end

    def dealer_label(dealer)
      return "A distributor" unless dealer

      dealer.dealer_profile&.business_name.presence || dealer.full_name.presence || dealer.dealer_code.presence || "A distributor"
    end
  end
end
