class AddUniqueIndexToActivityRecordsOnUserIdAndStartedAt < ActiveRecord::Migration[8.1]
  def change
    add_index :activity_records, %i[user_id started_at], unique: true
  end
end
