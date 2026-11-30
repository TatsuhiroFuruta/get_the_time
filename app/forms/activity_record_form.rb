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
    @duplicate = @invalid_measurement = false
    @granted_purification_minutes = nil
    # raise ActiveRecord::Rollback は transaction が握りつぶして何事もなく抜けるため、
    # ブロックの最後まで到達したか（= 保存できたか）をこの変数で確かめる
    saved = false

    ActiveRecord::Base.transaction do
      # 照合に使う開始時刻は、ロック後に読み直した値を使う（lock! は reload する）。
      # ロック前に読むと、同時に届いた別の送信が消費した値を見てしまい、二重の登録を通してしまう。
      user.lock!

      # 照合はバリデーションより先に行う。照合に必ず失敗する送信を、422 のフォーム再表示で返さないため。
      unless matches_measurement?(user)
        @duplicate = already_recorded?(user)
        @invalid_measurement = !@duplicate
        raise ActiveRecord::Rollback
      end

      raise ActiveRecord::Rollback unless valid?

      # started_at は送信値ではなく、照合済みのサーバー側の値を保存する。
      # 値は一度使ったら消し、同じ計測での再登録を防ぐ。
      server_started_at = user.measurement_started_at
      user.update_column(:measurement_started_at, nil)

      # find_by(is_current: true) をやめて、IDで直接取得
      light_time = user.light_times.find_by(id: light_time_id)

      # ActivityRecord 作成
      activity_record = user.activity_records.create!(
        started_at: server_started_at,
        ended_at: measured_ended_at,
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
      saved = true
    end

    saved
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

  # 計測時間（分）。送信値ではなく、サーバーが記録した開始時刻との差から計算する。
  # 終了時刻が未来を指していても、現在時刻までしか数えない。
  def total_duration
    return if started_at.nil? || measured_ended_at.nil?

    # 保存される started_at はサーバー側の秒精度の値なので、同じ秒精度で計算する（URL の値はミリ秒付きのことがある）
    base = started_at.change(usec: 0)
    return if measured_ended_at < base

    ((measured_ended_at - base) / 60).floor
  end

  # 現在時刻で切り詰めた終了時刻。送信された ended_at を未来にして計測時間を水増しされないため。
  def measured_ended_at
    return if ended_at.nil?

    [ ended_at, Time.current ].min
  end

  # 送信された開始時刻が、サーバーに記録された開始時刻と一致するか。
  # サーバー側は秒精度で保存されるが、フォームの URL（toISOString()）はミリ秒付きなので、秒未満を落として比べる。
  def matches_measurement?(user)
    return false if started_at.nil? || ended_at.nil? || user.measurement_started_at.nil?

    started_at.change(usec: 0) == user.measurement_started_at && ended_at >= started_at
  end

  # 直前の save が計測の照合に失敗した（二重登録ではない）ときだけ true
  def invalid_measurement?
    @invalid_measurement == true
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
