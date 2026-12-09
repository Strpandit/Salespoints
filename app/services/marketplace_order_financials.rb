class MarketplaceOrderFinancials
  class << self
    def return_window_days
      env_integer("ORDER_RETURN_WINDOW_DAYS", default: 7)
    end

    def settlement_hold_days
      env_integer("ORDER_SETTLEMENT_HOLD_DAYS", default: return_window_days)
    end

    private

    def env_integer(key, default:)
      value = ENV[key].presence
      value.present? ? value.to_i : default
    end
  end
end
