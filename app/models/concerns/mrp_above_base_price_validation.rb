# The MRP is the higher price and the Base Price the lower one, for both B2C and B2B:
#   B2C: price = MRP,                  selling_price = Base Price
#   B2B: dealer_selling_price = MRP,   dealer_price  = Base Price
# Only checked when one of the pair is new or being changed, so old rows that already break the rule
# can still be saved for unrelated edits (stock, status ...).
module MrpAboveBasePriceValidation
  extend ActiveSupport::Concern

  PRICE_PAIRS = { selling_price: :price, dealer_price: :dealer_selling_price }.freeze

  included do
    validate :base_price_not_above_mrp
  end

  private

  def base_price_not_above_mrp
    PRICE_PAIRS.each do |base_attr, mrp_attr|
      next unless new_record? || will_save_change_to_attribute?(base_attr) || will_save_change_to_attribute?(mrp_attr)

      base = self[base_attr]
      mrp = self[mrp_attr]
      next if base.blank? || mrp.blank? || base <= mrp

      errors.add(base_attr, "cannot be higher than the #{self.class.human_attribute_name(mrp_attr)}")
    end
  end
end
