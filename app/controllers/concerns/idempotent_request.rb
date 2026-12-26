# Use as `around_action :ensure_idempotent, only: :create_like_action`. Requests without an
# Idempotency-Key header (older app versions) behave as before.
module IdempotentRequest
  extend ActiveSupport::Concern

  private

  def ensure_idempotent
    key = request.headers["Idempotency-Key"].to_s.first(100)
    owner = current_dealer || current_account
    return yield if key.blank? || owner.nil?

    attributes = { owner: "#{owner.class.name}:#{owner.id}", endpoint: "#{controller_path}##{action_name}", key: key }
    IdempotencyKey.where(attributes.merge(response_status: nil))
                  .where(created_at: ...IdempotencyKey::STALE_AFTER.ago).delete_all
    record = claim_idempotency_key(attributes)
    return replay_idempotent_response(IdempotencyKey.find_by(attributes)) if record.nil?

    begin
      yield
    ensure
      # Only a successful result is remembered; after a failure the same key may be tried again.
      if performed? && response.successful?
        record.update!(response_status: response.status, response_body: response.body)
      else
        record.destroy
      end
    end
  end

  def claim_idempotency_key(attributes)
    IdempotencyKey.transaction(requires_new: true) { IdempotencyKey.create!(attributes) }
  rescue ActiveRecord::RecordNotUnique
    nil
  end

  def replay_idempotent_response(record)
    if record&.response_status
      render body: record.response_body, status: record.response_status, content_type: "application/json"
    else
      render json: { error: "This order is already being placed. Please wait a moment." }, status: :conflict
    end
  end
end
