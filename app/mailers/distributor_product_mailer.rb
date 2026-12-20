class DistributorProductMailer < ApplicationMailer
  # One generic notice for every distributor-product event (published, unpublished, suspended, restored, new listing).
  def notice(post_id, to_email, headline, body_text, theme = "info", cta_path = "/dealer/my-products", cta_text = "Open")
    @post = WholesalerPost.includes(:dealer).find_by(id: post_id)
    return if @post.nil? || to_email.blank?

    @headline = headline
    @body_text = body_text
    @theme = theme.to_s.to_sym
    @cta_url = "#{ENV['FRONTEND_URL'] || 'https://salespoints.in'}#{cta_path}"
    @cta_text = cta_text
    mail(to: to_email, subject: "[SalesPoints] #{headline} - #{@post.title}")
  end
end
