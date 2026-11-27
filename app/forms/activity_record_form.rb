class ActivityRecordForm
  include ActiveModel::Model
  include ActiveModel::Attributes

  # ===== ActivityRecord =====
  attr_accessor :task, :comment

  # 保存時に付与した浄化タイマーの分数（コントローラのフラッシュ表示用）。
  # 付与計算は乱数を含むため、保存時に 1 回だけ算出した実値をここで公開する。
  attr_reader :granted_purification_minutes

  # ===== 他モデル =====
  attr_accessor :light_time_characteristic, :dark_time_characteristic

  # ===== バリデーション判定で整数型として用いるため、attributeで登録 =====
  attribute :started_at, :datetime
  attribute :ended_at, :datetime
  attribute :total_duration, :integer
  attribute :idle_duration, :integer
  attribute :satisfaction, :integer
  attribute :progress, :integer
  attribute :quality, :integer
  attribute :focus, :integer
  attribute :fatigue, :integer
  attribute :light_time_id, :integer

  # ===== バリデーション =====
  validates :idle_duration, numericality: { greater_than_or_equal_to: 0 }
  validate :idle_duration_cannot_exceed_total_duration

  validates :satisfaction, :progress, :quality, :focus, :fatigue, inclusion: { in: 1..5 }

  # ===== 保存処理 =====
  def save(user)
    @duplicate = false
    return false unless valid?

    ActiveRecord::Base.transaction do
      # find_by(is_current: true) をやめて、IDで直接取得
      light_time = user.light_times.find_by(id: light_time_id)

      # ActivityRecord 作成
      activity_record = user.activity_records.create!(
        started_at: started_at,
        ended_at: ended_at,
        task: task,
        total_duration: total_duration,
        idle_duration: idle_duration,
        satisfaction: satisfaction,
        progress: progress,
        quality: quality,
        focus: focus,
        fatigue: fatigue,
        comment: comment,
        light_time: light_time
      )

      # LightTime 更新
      user.light_times.find_by(id: light_time_id).update!(
        characteristic: light_time_characteristic
      )

      # DarkTime 更新
      user.dark_time&.update!(
        characteristic: dark_time_characteristic
      )

      # 浄化タイマーの付与（当日累計から算出。乱数を含むためここで 1 回だけ実行し、実値を保持）
      @granted_purification_minutes = PurificationReward.grant!(user, activity_record)
    end

    true
  rescue ActiveRecord::RecordInvalid => e
    Rails.logger.error e.full_message
    false
  rescue ActiveRecord::RecordNotUnique
    # (user_id, started_at) の一意索引に当たった = 同じ計測の二重登録（戻るボタンからの再送信など）。
    # トランザクションはロールバック済みなので、特徴量の更新も浄化タイマーの付与も行われていない。
    # 照合はロールバック後に行うので、同時送信で先に確定した側の記録が見える。
    raise unless already_recorded?(user)

    @duplicate = true
    false
  end

  # 直前の save が二重登録のために失敗したときだけ true
  def duplicate?
    @duplicate == true
  end

  # 同じ計測の記録がすでに保存されているか。
  # 登録フォームの hidden field は Time#to_s で秒未満を落として出力するため、画面経由の保存値は秒単位になる。
  # 一方フォームの URL（タイマーの toISOString()）はミリ秒付き。どちらの精度でも一致するよう、
  # 「同じ 1 秒の範囲」で照合する。
  def already_recorded?(user)
    return false if started_at.nil?

    second = started_at.change(usec: 0)
    user.activity_records.exists?(started_at: second...(second + 1.second))
  end

  private

  def idle_duration_cannot_exceed_total_duration
    return if idle_duration.blank? || total_duration.blank?

    if idle_duration > total_duration
      errors.add(:idle_duration, "は合計時間以下にしてください")
    end
  end
end
