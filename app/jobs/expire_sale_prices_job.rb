# frozen_string_literal: true

# Turns off a home's sale once its end date has passed (Vehicle.expire_sales!),
# and starts and ends storewide sales on their days (StorewideSale).
class ExpireSalePricesJob < ApplicationJob
  queue_as :low

  def perform
    Vehicle.expire_sales!
    StorewideSale.refresh_all!
  end
end
