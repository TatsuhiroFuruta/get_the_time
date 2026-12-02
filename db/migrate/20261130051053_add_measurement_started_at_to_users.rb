class AddMeasurementStartedAtToUsers < ActiveRecord::Migration[8.1]
  def change
    add_column :users, :measurement_started_at, :datetime
  end
end
