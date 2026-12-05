require "rails_helper"

RSpec.describe ActivityRecordForm, type: :model do
  let(:user)        { create(:user) }
  let!(:light_time) { create(:light_time, :current, user: user) }
  let!(:dark_time)  { create(:dark_time, user: user) }

  # 計測の開始時刻。サーバーに記録される値は秒精度なので、秒未満を落としておく
  let(:started_at) { 1.hour.ago.change(usec: 0) }

  let(:valid_attributes) do
    {
      started_at:                started_at,
      ended_at:                  started_at + 60.minutes,
      idle_duration:             5,
      satisfaction:              3,
      progress:                  3,
      quality:                   3,
      focus:                     3,
      fatigue:                   3,
      task:                      "RSpec を書く",
      comment:                   "テストコメント",
      light_time_id:             light_time.id,
      light_time_characteristic: "集中しやすい朝の時間",
      dark_time_characteristic:  "スマホを見てしまう時間"
    }
  end

  subject(:form) { described_class.new(valid_attributes) }

  # サーバー側に計測の開始時刻が記録されている状態にする
  before { user.update_column(:measurement_started_at, started_at) }

  # =========================================================
  # バリデーション
  # =========================================================
  describe "バリデーション" do
    context "正常な値のとき" do
      it "有効であること" do
        expect(form).to be_valid
      end
    end

    describe "idle_duration" do
      it "負の値は無効" do
        form.idle_duration = -1
        aggregate_failures do
          expect(form).to be_invalid
          expect(form.errors[:idle_duration]).to be_present
        end
      end

      it "total_duration を超えると無効" do
        form.idle_duration = form.total_duration + 1
        aggregate_failures do
          expect(form).to be_invalid
          expect(form.errors[:idle_duration]).to include("は合計時間以下にしてください")
        end
      end

      it "total_duration と同値は有効" do
        form.idle_duration = form.total_duration
        expect(form).to be_valid
      end
    end

    describe "5段階評価カラム" do
      %i[satisfaction progress quality focus fatigue].each do |attr|
        context attr.to_s do
          it "0 は無効" do
            form.send(:"#{attr}=", 0)
            aggregate_failures do
              expect(form).to be_invalid
              expect(form.errors[attr]).to be_present
            end
          end

          it "6 は無効" do
            form.send(:"#{attr}=", 6)
            aggregate_failures do
              expect(form).to be_invalid
              expect(form.errors[attr]).to be_present
            end
          end

          it "3 は有効" do
            form.send(:"#{attr}=", 3)
            expect(form).to be_valid
          end
        end
      end
    end
  end

  # =========================================================
  # #total_duration / #measured_ended_at
  # =========================================================
  describe "#total_duration" do
    it "ended_at - started_at の分を切り捨てること" do
      form = described_class.new(valid_attributes.merge(ended_at: started_at + 25.minutes + 59.seconds))
      expect(form.total_duration).to eq 25
    end

    it "ended_at が未来なら現在時刻までで計算すること" do
      freeze_time do
        form = described_class.new(valid_attributes.merge(started_at: 30.minutes.ago, ended_at: 1.hour.from_now))
        expect(form.total_duration).to eq 30
      end
    end

    it "ended_at < started_at なら nil" do
      form = described_class.new(valid_attributes.merge(ended_at: started_at - 1.minute))
      expect(form.total_duration).to be_nil
    end

    it "total_duration を渡すと UnknownAttributeError になること" do
      expect { described_class.new(valid_attributes.merge(total_duration: 60)) }
        .to raise_error(ActiveModel::UnknownAttributeError)
    end
  end

  # =========================================================
  # #matches_measurement?
  # =========================================================
  describe "#matches_measurement?" do
    it "URL の表記（ミリ秒付き ISO 8601）でも true" do
      form = described_class.new(valid_attributes.merge(started_at: started_at.iso8601(3)))
      expect(form.matches_measurement?(user)).to be true
    end

    it "hidden field の表記（Time#to_s）でも true" do
      form = described_class.new(valid_attributes.merge(started_at: started_at.to_s))
      expect(form.matches_measurement?(user)).to be true
    end

    it "measurement_started_at が nil なら false" do
      user.update_column(:measurement_started_at, nil)
      expect(form.matches_measurement?(user)).to be false
    end

    it "1 秒違えば false" do
      user.update_column(:measurement_started_at, started_at + 1.second)
      expect(form.matches_measurement?(user)).to be false
    end

    it "ended_at < started_at なら false" do
      form = described_class.new(valid_attributes.merge(ended_at: started_at - 1.minute))
      expect(form.matches_measurement?(user)).to be false
    end
  end

  # =========================================================
  # #save
  # =========================================================
  describe "#save" do
    context "正常な値のとき" do
      it "true を返すこと" do
        expect(form.save(user)).to be true
      end

      it "ActivityRecord が 1 件作成されること" do
        expect { form.save(user) }.to change(ActivityRecord, :count).by(1)
      end

      it "作成された ActivityRecord の各値が正しいこと" do
        form.save(user)
        activity_record = ActivityRecord.last
        aggregate_failures do
          expect(activity_record.task).to           eq "RSpec を書く"
          expect(activity_record.comment).to        eq "テストコメント"
          expect(activity_record.total_duration).to eq 60
          expect(activity_record.idle_duration).to  eq 5
          expect(activity_record.satisfaction).to   eq 3
          expect(activity_record.light_time).to     eq light_time
        end
      end

      it "LightTime の characteristic が更新されること" do
        form.save(user)
        expect(light_time.reload.characteristic).to eq "集中しやすい朝の時間"
      end

      it "DarkTime の characteristic が更新されること" do
        form.save(user)
        expect(dark_time.reload.characteristic).to eq "スマホを見てしまう時間"
      end

      context "light_time_characteristic が空文字のとき" do
        before { form.light_time_characteristic = "" }

        it "LightTime の characteristic が空文字に更新されること" do
          form.save(user)
          expect(light_time.reload.characteristic).to eq ""
        end
      end
    end

    context "計測の照合" do
      it "成功すると measurement_started_at が nil に戻ること" do
        form.save(user)
        expect(user.reload.measurement_started_at).to be_nil
      end

      it "保存される total_duration は時刻の差から計算した値で、ended_at は現在時刻で切り詰められること" do
        freeze_time do
          start = 30.minutes.ago
          user.update_column(:measurement_started_at, start)
          form = described_class.new(valid_attributes.merge(started_at: start, ended_at: 1.hour.from_now))
          form.save(user)

          activity_record = ActivityRecord.last
          aggregate_failures do
            expect(activity_record.total_duration).to eq 30
            expect(activity_record.ended_at).to eq Time.current
          end
        end
      end

      it "URL のミリ秒付きの started_at でも、サーバーの値で保存し total_duration も整合すること" do
        form = described_class.new(valid_attributes.merge(
          started_at: (started_at + 0.5).iso8601(3), ended_at: started_at + 25.minutes + 0.2.seconds
        ))
        form.save(user)

        activity_record = ActivityRecord.last
        aggregate_failures do
          expect(activity_record.started_at).to eq started_at
          expect(activity_record.total_duration).to eq 25
        end
      end

      context "measurement_started_at と一致しないとき" do
        before { user.update_column(:measurement_started_at, started_at + 1.minute) }

        it "false を返し、invalid_measurement? が true で、何も変わらないこと" do
          purification_time = user.purification_time || user.create_purification_time!
          remaining = purification_time.reload.remaining_time
          blocks = purification_time.granted_blocks_count

          aggregate_failures do
            expect { expect(form.save(user)).to be false }.not_to change(ActivityRecord, :count)
            expect(form.invalid_measurement?).to be true
            expect(form.duplicate?).to be false
            expect(purification_time.reload.remaining_time).to eq remaining
            expect(purification_time.granted_blocks_count).to eq blocks
          end
        end

        it "評価が範囲外でも invalid_measurement? が true になること（照合が先）" do
          form.satisfaction = 0
          form.save(user)
          expect(form.invalid_measurement?).to be true
        end
      end

      it "バリデーションで失敗すると measurement_started_at が残ること" do
        form.satisfaction = 0
        form.save(user)
        aggregate_failures do
          expect(form.invalid_measurement?).to be false
          expect(user.reload.measurement_started_at).to eq started_at
        end
      end
    end

    context "バリデーションエラーのとき（satisfaction = 0）" do
      before { form.satisfaction = 0 }

      it "false を返すこと" do
        expect(form.save(user)).to be false
      end

      it "ActivityRecord が作成されないこと" do
        expect { form.save(user) }.not_to change(ActivityRecord, :count)
      end

      it "LightTime が更新されないこと" do
        original = light_time.characteristic
        form.save(user)
        expect(light_time.reload.characteristic).to eq original
      end
    end

    context "light_time_id が nil のとき" do
      before { form.light_time_id = nil }

      it "save が false を返すこと" do
        expect(form.save(user)).to be false
      end

      it "ActivityRecord が作成されないこと" do
        expect { form.save(user) }.not_to change(ActivityRecord, :count)
      end
    end

    context "浄化タイマーの付与" do
      # 付与は当日累計で決まるため、日中の時刻に固定する。実行時刻のままだと 0 時台に
      # 2 件の記録が別々の日になり、累計が 30 分に届かず失敗する（#364）
      around { |example| travel_to(Time.zone.local(2026, 12, 3, 12, 0, 0)) { example.run } }

      # 付与分数は乱数なので 1 ブロック 10 分に固定する
      before { allow(PurificationReward).to receive(:sample_minutes).and_return(10) }

      it "当日累計が 30 分に満たないときは付与されないこと" do
        form = described_class.new(valid_attributes.merge(ended_at: started_at + 25.minutes, idle_duration: 0))

        aggregate_failures do
          expect(form.save(user)).to be true
          expect(form.granted_purification_minutes).to eq 0
        end
      end

      it "25 分を 2 回保存すると 2 回目で付与されること" do
        first  = described_class.new(valid_attributes.merge(ended_at: started_at + 25.minutes, idle_duration: 0))
        # 別の計測なので開始時刻を変える（(user_id, started_at) は一意）。サーバー側の開始時刻も新しくする
        second_started_at = started_at + 30.minutes
        second = described_class.new(valid_attributes.merge(started_at: second_started_at, ended_at: second_started_at + 25.minutes, idle_duration: 0))
        first.save(user)
        user.update_column(:measurement_started_at, second_started_at)
        second.save(user)

        aggregate_failures do
          expect(first.granted_purification_minutes).to eq 0
          expect(second.granted_purification_minutes).to eq 10
          expect(user.reload.purification_time.remaining_time).to eq 600
        end
      end
    end
  end

  # =========================================================
  # 二重登録の検知
  # =========================================================
  describe "#already_recorded?" do
    let(:started_at) { Time.zone.parse("2026-11-27 10:00:00") }

    it "同じ開始時刻（秒単位）の記録があれば true（URL の値はミリ秒付き）" do
      create(:activity_record, user: user, light_time: light_time, started_at: started_at)
      form = described_class.new(valid_attributes.merge(started_at: (started_at + 0.456).iso8601(3)))
      expect(form.already_recorded?(user)).to be true
    end

    it "他ユーザーの同じ開始時刻の記録では false" do
      create(:activity_record, started_at: started_at)
      form = described_class.new(valid_attributes.merge(started_at: started_at))
      expect(form.already_recorded?(user)).to be false
    end

    it "started_at が nil なら false" do
      form = described_class.new(valid_attributes.merge(started_at: nil))
      expect(form.already_recorded?(user)).to be false
    end
  end

  describe "#save（同じ計測の二重登録）" do
    before { described_class.new(valid_attributes).save(user) }

    it "2 回目は false を返し、duplicate? が true になり、記録は増えない" do
      second = described_class.new(valid_attributes)

      aggregate_failures do
        expect { expect(second.save(user)).to be false }.not_to change(ActivityRecord, :count)
        expect(second.duplicate?).to be true
        expect(second.invalid_measurement?).to be false
      end
    end

    it "別の計測で起きた RecordNotUnique は重複扱いにせず投げ直す" do
      # 活動記録の INSERT 以外（浄化タイマーの作成など）で一意制約に当たったケース
      allow(PurificationReward).to receive(:grant!).and_raise(ActiveRecord::RecordNotUnique)
      other_started_at = 2.hours.ago.change(usec: 0)
      user.update_column(:measurement_started_at, other_started_at)
      other = described_class.new(valid_attributes.merge(started_at: other_started_at, ended_at: other_started_at + 30.minutes))

      expect { other.save(user) }.to raise_error(ActiveRecord::RecordNotUnique)
    end
  end
end
