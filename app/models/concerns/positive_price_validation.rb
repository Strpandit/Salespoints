# Prices must be strictly greater than zero (no zero, no negatives) on every model that carries one.
# Only enforced when the record is new or the price is being changed, so old rows that already hold a
# bad value can still be saved for unrelated edits (ratings, stock, status ...).
module PositivePriceValidation
  extend ActiveSupport::Concern

  class_methods do
    def validates_positive_price(*attrs, required: false)
      attrs.each do |attr|
        validates attr,
                  presence: required,
                  numericality: { greater_than: 0, message: "must be greater than 0" },
                  allow_nil: !required,
                  if: -> { new_record? || will_save_change_to_attribute?(attr) }
      end
    end
  end
end
