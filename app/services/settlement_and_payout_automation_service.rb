class SettlementAndPayoutAutomationService
  # Process payout through Cashfree
  def process_cashfree_payout!(payout:, admin:)
    Dealer.transaction do
      payout = DealerPayout.lock.includes(:dealer).find(payout.id)
      dealer = payout.dealer
      profile = dealer.dealer_profile
      
      raise StandardError, "Payout is not in approved status" unless payout.approved?
      raise StandardError, "Dealer bank account is not verified" unless profile&.bank_verified?

      DealerPayoutService.new(dealer: dealer).ensure_requestable_payout_amount!(payout: payout, dealer: dealer)

      # Step 1: Ensure beneficiary is onboarded
      ensure_beneficiary_onboarded!(dealer)

      # Step 2: Request transfer
      transfer_id = "TRANSFER-#{payout.id}-#{SecureRandom.hex(4).upcase}"
      idempotency_key = "PAYOUT-#{payout.id}-#{Time.current.to_i}"

      transfer_response = CashfreeService.new.request_transfer(
        dealer: dealer,
        amount: payout.amount,
        transfer_id: transfer_id,
        idempotency_key: idempotency_key
      )

      payout.update!(
        status: "processing",
        processing_at: Time.current,
        payment_reference: transfer_id,
        payment_mode: "NEFT",
        processed_by_admin: admin,
        metadata: payout.metadata.merge({
          transfer_response: transfer_response,
          processing_started_at: Time.current.iso8601
        })
      )

      DealerPayoutNotificationService.status_updated!(payout.reload, actor: admin)

      # Step 3: Schedule status check
      CheckPayoutTransferStatusJob.set(wait: 2.minutes).perform_later(payout.id)

      payout.reload
    end
  rescue StandardError => e
    Rails.logger.error("Cashfree payout processing error: #{e.message}")
    raise
  end

  # Check transfer status and update payout
  def check_transfer_status!(payout:)
    payout = DealerPayout.lock.find(payout.id) if payout.is_a?(Integer)
    
    transfer_id = payout.payment_reference
    raise StandardError, "No transfer ID found for payout" unless transfer_id.present?

    status_response = CashfreeService.new.get_transfer_status(transfer_id: transfer_id)
    transfer_status = status_response["transfer_status"].to_s.upcase

    case transfer_status
    when "SUCCESS"
      mark_payout_as_paid!(payout, status_response)
    when "FAILED"
      mark_payout_as_failed!(payout, status_response)
    when "PENDING"
      # Schedule another check
      CheckPayoutTransferStatusJob.set(wait: 5.minutes).perform_later(payout.id) if payout.updated_at < 30.minutes.ago
    end

    payout.reload
  rescue StandardError => e
    Rails.logger.error("Transfer status check error: #{e.message}")
    raise
  end

  private

  def ensure_beneficiary_onboarded!(dealer)
    return unless cashfree_payout_enabled?

    # Check if beneficiary exists in Cashfree
    begin
      CashfreeService.new.get_beneficiary(dealer: dealer)
    rescue StandardError => e
      # Beneficiary doesn't exist, create one
      onboard_to_cashfree!(dealer)
    end
  end

  def onboard_to_cashfree!(dealer)
    return unless cashfree_payout_enabled?

    idempotency_key = "ONBOARD-#{dealer.id}-#{Time.current.to_i}"
    CashfreeService.new.add_beneficiary(
      dealer: dealer,
      idempotency_key: idempotency_key
    )

    dealer.update!(
      metadata: (dealer.metadata || {}).merge({
        cashfree_onboarded_at: Time.current.iso8601,
        cashfree_beneficiary_id: "DEAL-#{dealer.id}-#{dealer.dealer_code.presence || 'SELLER'}"
      })
    )
  end

  def mark_payout_as_paid!(payout, transfer_response)
    DealerPayoutService.new(dealer: payout.dealer).mark_paid!(
      payout: payout,
      admin: payout.processed_by_admin,
      payment_reference: payout.payment_reference,
      payment_mode: payout.payment_mode.presence || "NEFT",
      note: transfer_response["message"].presence
    )

    payout.update!(
      metadata: payout.metadata.merge({
        transfer_success_response: transfer_response,
        paid_at: Time.current.iso8601
      })
    )
  end

  def mark_payout_as_failed!(payout, transfer_response)
    payout.update!(
      status: "failed",
      processed_by_admin: payout.processed_by_admin,
      admin_note: [payout.admin_note, transfer_response["message"].presence || "Transfer failed"].compact.join("\n").presence,
      metadata: payout.metadata.merge({
        transfer_failure_response: transfer_response,
        failure_reason: transfer_response["message"].presence || "Transfer failed"
      })
    )

    DealerPayoutNotificationService.status_updated!(payout.reload, actor: payout.processed_by_admin)
  end

  def cashfree_payout_enabled?
    ENV["CASHFREE_PAYOUT_CLIENT_ID"].present? && ENV["CASHFREE_PAYOUT_CLIENT_SECRET"].present?
  end
end
