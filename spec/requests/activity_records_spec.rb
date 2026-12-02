require "rails_helper"

RSpec::Matchers.define_negated_matcher :not_change, :change

RSpec.describe "ActivityRecords", type: :request do
  let(:user) { create(:user) }
  let(:other_user) { create(:user) }
  let!(:light_time) { create(:light_time, :current, user: user) }
  let(:other_light_time) { create(:light_time, :current, user: other_user) }
  let!(:dark_time)  { create(:dark_time, user: user) }

  let(:not_found_message) { I18n.t("defaults.flash_message.record_not_found") }

  before { sign_in user }

  # =========================================================
  # POST /activity_records/start_measurement
  # =========================================================
  describe "POST /activity_records/start_measurement" do
    it "秒単位の時刻を保存し、同じ値を返すこと" do
      # travel_to は既定で秒未満を落とすため、with_usec: true で .789 を実装まで届ける
      travel_to(Time.zone.parse("2026-11-29 10:00:00.789"), with_usec: true) do
        post start_measurement_activity_records_path, as: :json
      end

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["started_at"]).to eq("2026-11-29T10:00:00+09:00")
      expect(user.reload.measurement_started_at).to eq(Time.zone.parse("2026-11-29 10:00:00"))
    end

    it "浄化タイマーが計測中なら 409 を返し、保存しないこと" do
      create(:purification_time, :running, user: user)

      post start_measurement_activity_records_path, as: :json

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to eq({ "counting" => true })
      expect(user.reload.measurement_started_at).to be_nil
    end

    it "既存の値を上書きすること" do
      user.update_column(:measurement_started_at, 1.day.ago.change(usec: 0))

      freeze_time do
        post start_measurement_activity_records_path, as: :json

        expect(user.reload.measurement_started_at).to eq(Time.current.change(usec: 0))
      end
    end

    context "未ログインのとき" do
      before { sign_out user }

      # ポモドーロの JS はこの 401 を「セッション切れ」として受け取り、ページを読み込み直して
      # ログイン画面へ移す。ログイン画面への 302 などに変わると、JS は「通信環境を確認」と案内してしまう。
      it "401 を返し、保存しないこと" do
        post start_measurement_activity_records_path, as: :json

        aggregate_failures do
          expect(response).to have_http_status(:unauthorized)
          expect(user.reload.measurement_started_at).to be_nil
        end
      end
    end
  end

  # =========================================================
  # GET /activity_records (index)
  # =========================================================
  describe "GET /activity_records" do
    it "200 を返すこと" do
      get activity_records_path
      expect(response).to have_http_status(:ok)
    end

    context "未ログインのとき" do
      before { sign_out user }

      it "ログインページへリダイレクトすること" do
        get activity_records_path
        expect(response).to redirect_to(new_user_session_path)

        follow_redirect!
        expect(response.body).to include(
          I18n.t("devise.failure.unauthenticated")
        )
      end
    end

    context "自分と他ユーザーの活動記録があるとき" do
      before do
        create(:activity_record, user: user, light_time: light_time, comment: "自分のコメント")
        create(:activity_record, user: other_user, light_time: other_light_time, comment: "他人のコメント")
      end

      it "自分の活動記録のみが表示され、他ユーザーの活動記録は表示されないこと" do
        get activity_records_path

        aggregate_failures do
          expect(response.body).to include("自分のコメント")
          expect(response.body).not_to include("他人のコメント")
        end
      end
    end

    context "検索パラメータがあるとき" do
      before do
        create(:activity_record, user: user, light_time: light_time, comment: "マッチするコメント")
        create(:activity_record, user: user, light_time: light_time, comment: "ヒットしない")
      end

      it "コメントに一致する活動記録だけを表示し、検索欄に検索ワードが残っていること" do
        get activity_records_path, params: { q: { comment_or_light_time_action_cont: "マッチ" } }
        search_field = Nokogiri::HTML(response.body).at('input[name="q[comment_or_light_time_action_cont]"]')

        aggregate_failures do
          expect(response).to have_http_status(:ok)
          expect(response.body).to include("マッチするコメント")
          expect(response.body).not_to include("ヒットしない")
          expect(search_field&.[]("value")).to eq("マッチ")
        end
      end

      context "活動内容（光の時間）だけが一致するとき" do
        let(:other_action_light_time) { create(:light_time, user: user, action: "読書") }

        before do
          create(:activity_record, user: user, light_time: other_action_light_time, comment: "静かに過ごせた")
        end

        it "光の時間の活動内容で絞り込めること" do
          get activity_records_path, params: { q: { comment_or_light_time_action_cont: "読書" } }

          aggregate_failures do
            expect(response.body).to include("静かに過ごせた")
            expect(response.body).not_to include("マッチするコメント")
          end
        end
      end
    end
  end

  # =========================================================
  # GET /activity_records/pomodoro_timer
  # =========================================================
  describe "GET /activity_records/pomodoro_timer" do
    it "200 を返すこと" do
      get pomodoro_timer_activity_records_path
      expect(response).to have_http_status(:ok)
    end

    context "task パラメータがあるとき" do
      it "レスポンスボディに task の内容が含まれること" do
        get pomodoro_timer_activity_records_path(task: "テストタスク")

        aggregate_failures do
          expect(response).to have_http_status(:ok)
          expect(response.body).to include("テストタスク")
        end
      end
    end

    context "光の時間が 0 件のとき" do
      before { user.light_times.destroy_all }

      it "マイページへリダイレクトすること" do
        get pomodoro_timer_activity_records_path

        aggregate_failures do
          expect(response).to redirect_to(mypage_path)
          expect(flash[:alert]).to eq(I18n.t("activity_records.flash_message.require_both_times"))
        end
      end
    end

    context "闇の時間が未設定のとき" do
      before do
        user.dark_time.destroy
        user.reload # has_one の関連キャッシュ（破棄済みインスタンス）をクリア
      end

      it "マイページへリダイレクトすること" do
        get pomodoro_timer_activity_records_path

        aggregate_failures do
          expect(response).to redirect_to(mypage_path)
          expect(flash[:alert]).to eq(I18n.t("activity_records.flash_message.require_both_times"))
        end
      end
    end
  end

  # =========================================================
  # GET /activity_records/new
  # =========================================================
  describe "GET /activity_records/new" do
    let(:started_at) { 1.hour.ago.change(usec: 0) }
    let(:form_params) do
      {
        activity_record_form: {
          started_at:     started_at.iso8601,
          ended_at:       Time.current.iso8601,
          task:           "タスク",
          light_time_id:   light_time.id
        }
      }
    end

    before { user.update_column(:measurement_started_at, started_at) }

    context "activity_record_form パラメータがあるとき" do
      it "200 を返すこと" do
        get new_activity_record_path, params: form_params
        expect(response).to have_http_status(:ok)
      end
    end

    context "サーバーに記録された開始時刻が無いとき" do
      before { user.update_column(:measurement_started_at, nil) }

      it "フォームを表示せずマイページへリダイレクトし、alert を出すこと" do
        get new_activity_record_path, params: form_params
        aggregate_failures do
          expect(response).to redirect_to(mypage_path)
          expect(flash[:alert]).to eq I18n.t("activity_records.flash_message.invalid_measurement")
        end
      end
    end

    context "開始時刻がサーバーの記録と 1 秒違うとき" do
      before { form_params[:activity_record_form][:started_at] = (started_at + 1.second).iso8601 }

      it "マイページへリダイレクトすること" do
        get new_activity_record_path, params: form_params
        aggregate_failures do
          expect(response).to redirect_to(mypage_path)
          expect(flash[:alert]).to eq I18n.t("activity_records.flash_message.invalid_measurement")
        end
      end
    end

    context "計測時間として total_duration が送られたとき" do
      before do
        form_params[:activity_record_form][:ended_at] = (started_at + 25.minutes).iso8601
        form_params[:activity_record_form][:total_duration] = 999
      end

      it "サーバーの計算値を表示すること" do
        get new_activity_record_path, params: form_params
        aggregate_failures do
          expect(response).to have_http_status(:ok)
          expect(response.body).to include("計測時間: 25 分")
        end
      end
    end

    context "同じ開始時刻の記録がすでにあるとき（戻るボタン・閲覧履歴からの再表示）" do
      let(:started_at) { Time.zone.parse("2026-11-27 10:00:00") }

      before do
        user.update_column(:measurement_started_at, nil) # 登録済みが優先されること
        create(:activity_record, user: user, light_time: light_time, started_at: started_at)
        # フォームの URL はタイマーの toISOString() でミリ秒付き
        form_params[:activity_record_form][:started_at] = (started_at + 0.456).iso8601(3)
      end

      it "フォームを表示せず一覧へリダイレクトし、登録済みのメッセージを出すこと" do
        get new_activity_record_path, params: form_params
        aggregate_failures do
          expect(response).to redirect_to(activity_records_path)
          expect(flash[:notice]).to eq I18n.t("activity_records.flash_message.already_recorded")
        end
      end
    end

    context "activity_record_form パラメータがないとき" do
      it "ポモドーロタイマーページへリダイレクトすること" do
        get new_activity_record_path
        aggregate_failures do
          expect(response).to redirect_to(pomodoro_timer_activity_records_path)
          expect(flash[:alert]).to eq(
            I18n.t("activity_records.flash_message.require_timer_access")
          )
        end
      end
    end
  end

  # =========================================================
  # POST /activity_records (create)
  # =========================================================
  describe "POST /activity_records" do
    let(:started_at) { 1.hour.ago.change(usec: 0) }
    let(:valid_params) do
      {
        activity_record_form: {
          started_at:                started_at.iso8601,
          ended_at:                  Time.current.iso8601,
          idle_duration:             5,
          satisfaction:              3,
          progress:                  3,
          quality:                   3,
          focus:                     3,
          fatigue:                   3,
          task:                      "テストタスク",
          light_time_id:             light_time.id,
          comment:                   "テストコメント",
          light_time_characteristic: "",
          dark_time_characteristic:  ""
        }
      }
    end

    before { user.update_column(:measurement_started_at, started_at) }

    let(:success_message) do
      I18n.t("defaults.flash_message.created", item: ActivityRecordForm.model_name.human)
    end

    let(:failure_message) do
      I18n.t("defaults.flash_message.not_created", item: ActivityRecordForm.model_name.human)
    end

    context "正常なパラメータのとき" do
      it "ActivityRecord が 1 件増えること" do
        expect { post activity_records_path, params: valid_params }
          .to change(ActivityRecord, :count).by(1)
      end

      it "一覧ページへリダイレクトし、成功メッセージがセットされること" do
        post activity_records_path, params: valid_params
        aggregate_failures do
          expect(response).to redirect_to(activity_records_path)
          expect(flash[:notice]).to eq(success_message)
        end
      end

      context "total_duration >= 30 のとき" do
        before { allow(PurificationReward).to receive(:sample_minutes).and_return(10) }

        it "flash[:purification_time] に付与メッセージがセットされること" do
          post activity_records_path, params: valid_params
          expect(flash[:purification_time]).to eq "浄化タイマーを20分獲得！"
        end
      end

      context "total_duration < 30 のとき" do
        before { valid_params[:activity_record_form][:ended_at] = (started_at + 10.minutes).iso8601 }

        it "flash[:purification_time] がセットされないこと" do
          post activity_records_path, params: valid_params
          expect(flash[:purification_time]).to be_nil
        end
      end

      # 付与計算が表示と保存で二重に走ると乱数で値がズレるため、
      # ブロックごとに異なる分数を返す系列でスタブして「表示＝保存」を保証する。
      context "付与分数が乱数で変動するとき（表示と保存の一致）" do
        before do
          # 60 分 = 2 ブロック。1 回しか計算しなければ 8 + 10 = 18 分が確定する。
          allow(PurificationReward).to receive(:sample_minutes).and_return(8, 10)
        end

        it "フラッシュの分数と実際に付与された残り時間が一致すること" do
          post activity_records_path, params: valid_params

          aggregate_failures do
            expect(flash[:purification_time]).to eq "浄化タイマーを18分獲得！"
            expect(user.purification_time.remaining_time).to eq 18 * 60
          end
        end
      end
    end

    context "total_duration が送られたとき" do
      before { valid_params[:activity_record_form][:total_duration] = 5 }

      it "送られた値は無視され、時刻の差から計算した値が保存されること" do
        post activity_records_path, params: valid_params

        expect(user.activity_records.last.total_duration).to eq 60
      end
    end

    context "開始時刻がサーバーの記録と一致しないとき" do
      before { user.update_column(:measurement_started_at, started_at + 1.second) }

      it "記録が増えず、マイページへ alert 付きでリダイレクトすること" do
        expect { post activity_records_path, params: valid_params }
          .not_to change(ActivityRecord, :count)

        aggregate_failures do
          expect(response).to redirect_to(mypage_path)
          expect(flash[:alert]).to eq I18n.t("activity_records.flash_message.invalid_measurement")
        end
      end
    end

    context "同じ開始時刻の記録がすでにあるとき（戻るボタンからの再送信）" do
      before do
        allow(PurificationReward).to receive(:sample_minutes).and_return(10)
        post activity_records_path, params: valid_params # 1 回目（60 分 → 20 分付与）
        follow_redirect! # ブラウザと同じく一覧を開き、1 回目の付与メッセージを消費しておく
      end

      it "記録も浄化タイマーも増えず、一覧へリダイレクトして登録済みのメッセージを出すこと" do
        purification_time = user.reload.purification_time

        expect { post activity_records_path, params: valid_params }
          .to not_change(ActivityRecord, :count)
          .and not_change { purification_time.reload.remaining_time }
          .and not_change { purification_time.reload.granted_blocks_count }

        aggregate_failures do
          expect(response).to redirect_to(activity_records_path)
          expect(flash[:notice]).to eq I18n.t("activity_records.flash_message.already_recorded")
          expect(flash[:purification_time]).to be_nil
        end
      end
    end

    context "不正なパラメータのとき（satisfaction が範囲外）" do
      before { valid_params[:activity_record_form][:satisfaction] = 0 }

      it "正しい値で送り直すと登録できること" do
        post activity_records_path, params: valid_params
        expect(response).to have_http_status(:unprocessable_content)

        valid_params[:activity_record_form][:satisfaction] = 3
        expect { post activity_records_path, params: valid_params }
          .to change(ActivityRecord, :count).by(1)
      end

      it "ActivityRecord が増えないこと" do
        expect { post activity_records_path, params: valid_params }
          .not_to change(ActivityRecord, :count)
      end

      it "422 を返し、エラーメッセージがセットされること" do
        post activity_records_path, params: valid_params
        aggregate_failures do
          expect(response).to have_http_status(:unprocessable_content)
          expect(flash[:alert]).to eq(failure_message)
        end
      end
    end
  end

  # =========================================================
  # GET /activity_records/:id (show)
  # =========================================================
  describe "GET /activity_records/:id" do
    let(:activity_record) { create(:activity_record, user: user, light_time: light_time) }

    it "200 を返すこと" do
      get activity_record_path(activity_record)
      expect(response).to have_http_status(:ok)
    end

    it "他ユーザーのレコードにアクセスすると一覧へ戻されること" do
      other_activity_record = create(:activity_record, user: other_user, light_time: other_light_time)

      get activity_record_path(other_activity_record)

      aggregate_failures do
        expect(response).to redirect_to(activity_records_path)
        expect(flash[:alert]).to eq(not_found_message)
      end
    end

    it "本来の自分が計測済みのとき X 投稿画面へのリンクと文面が描画されること" do
      record = create(:activity_record, user: user, light_time: light_time,
                                        started_at: Time.zone.local(2026, 6, 2, 14, 30),
                                        total_duration: 60, idle_duration: 30)

      get activity_record_path(record)

      expected_body = "2026年6月2日14時30分開始の約60分間の活動における今日の本来の自分は 50.0 % です"
      aggregate_failures do
        expect(response.body).to include("でシェア")
        expect(response.body).to include("twitter.com/intent/tweet")
        expect(response.body).to include(CGI.escape(expected_body))
        expect(response.body).to include(CGI.escape("#GetTheTime #今日の本来の自分"))
      end
    end
  end

  # =========================================================
  # GET /activity_records/:id/edit
  # =========================================================
  describe "GET /activity_records/:id/edit" do
    let(:activity_record) { create(:activity_record, user: user, light_time: light_time) }

    it "200 を返すこと" do
      get edit_activity_record_path(activity_record)
      expect(response).to have_http_status(:ok)
    end

    it "他ユーザーのレコードにアクセスすると一覧へ戻されること" do
      other_activity_record = create(:activity_record, user: other_user, light_time: other_light_time)

      get edit_activity_record_path(other_activity_record)

      aggregate_failures do
        expect(response).to redirect_to(activity_records_path)
        expect(flash[:alert]).to eq(not_found_message)
      end
    end
  end

  # =========================================================
  # PATCH /activity_records/:id (update)
  # =========================================================
  describe "PATCH /activity_records/:id" do
    let(:activity_record) do
      create(:activity_record, user: user, light_time: light_time, comment: "元のコメント")
    end

    let(:success_message) do
      I18n.t("defaults.flash_message.updated", item: ActivityRecord.model_name.human)
    end

    let(:failure_message) do
      I18n.t("defaults.flash_message.not_updated", item: ActivityRecord.model_name.human)
    end

    context "正常なパラメータのとき" do
      let(:update_params) do
        {
          activity_record: {
            idle_duration: 10,
            satisfaction:  5,
            progress:      4,
            quality:       4,
            focus:         5,
            fatigue:       2,
            comment:       "更新後のコメント"
          }
        }
      end

      it "詳細ページへリダイレクトし、成功メッセージがセットされること" do
        patch activity_record_path(activity_record), params: update_params
        aggregate_failures do
          expect(response).to redirect_to(activity_record_path(activity_record))
          expect(flash[:notice]).to eq(success_message)
        end
      end

      it "comment が更新されること" do
        patch activity_record_path(activity_record), params: update_params
        expect(activity_record.reload.comment).to eq "更新後のコメント"
      end
    end

    # 浄化タイマーの付与数は当日累計（ACTIVITY_AT の日付ごとの SUM(total_duration)）と払い出し台帳の
    # 差で決まるため、計測結果を後から書き換えられると当日累計を水増しでき、計測していない
    # 時間のぶんまで次の記録でブロックを獲得できてしまう。
    # 編集フォームはこれらを表示のみで送信しないので、許可リストからも外している。
    context "計測結果を書き換えるパラメータを送ったとき" do
      let(:tampered_params) do
        {
          activity_record: {
            comment:        "更新後のコメント",
            total_duration: 0,
            started_at:     10.days.ago,
            ended_at:       10.days.ago
          }
        }
      end

      it "total_duration・started_at・ended_at は更新されないこと" do
        original = activity_record.slice(:total_duration, :started_at, :ended_at)
        patch activity_record_path(activity_record), params: tampered_params
        activity_record.reload

        aggregate_failures do
          expect(activity_record.total_duration).to eq original["total_duration"]
          expect(activity_record.started_at).to     eq original["started_at"]
          expect(activity_record.ended_at).to       eq original["ended_at"]
          # 許可されている項目は従来どおり更新される
          expect(activity_record.comment).to eq "更新後のコメント"
        end
      end
    end

    context "不正なパラメータのとき（idle_duration > total_duration）" do
      let(:bad_params) do
        {
          activity_record: {
            idle_duration: 9999,
            satisfaction:  3, progress: 3, quality: 3, focus: 3, fatigue: 3
          }
        }
      end

      it "422 を返し、エラーメッセージがセットされること" do
        patch activity_record_path(activity_record), params: bad_params
        aggregate_failures do
          expect(response).to have_http_status(:unprocessable_content)
          expect(flash[:alert]).to eq(failure_message)
        end
      end
    end

    context "他ユーザーのレコードを更新すると" do
      let(:other_bad_params) do
        {
          activity_record: {
            comment: "改ざん"
          }
        }
      end

      let(:other_activity_record) { create(:activity_record, user: other_user, light_time: other_light_time) }

      it "更新できず一覧へ戻されること" do
        patch activity_record_path(other_activity_record), params: other_bad_params
        aggregate_failures do
          expect(response).to redirect_to(activity_records_path)
          expect(flash[:alert]).to eq(not_found_message)
          expect(other_activity_record.reload.comment).not_to eq("改ざん")
        end
      end
    end
  end

  # =========================================================
  # PATCH /activity_records/:id/favorite
  # =========================================================
  describe "PATCH /activity_records/:id/favorite" do
    let!(:activity_record) do
      create(:activity_record, user: user, light_time: light_time, favorited: false)
    end

    context "favorited が false のとき" do
      it "true にトグルされること" do
        expect {
          patch favorite_activity_record_path(activity_record)
        }.to change { activity_record.reload.favorited }.from(false).to(true)
      end

      it "turbo_stream リクエストで 200 を返すこと" do
        patch favorite_activity_record_path(activity_record),
              headers: { "Accept" => "text/vnd.turbo-stream.html" }
        aggregate_failures do
          expect(response).to have_http_status(:ok)
          expect(response.media_type).to eq("text/vnd.turbo-stream.html")
        end
      end

      it "html リクエストで一覧ページへリダイレクトすること" do
        patch favorite_activity_record_path(activity_record)
        expect(response).to redirect_to(activity_records_path)
      end
    end

    context "favorited が true のとき" do
      before { activity_record.update!(favorited: true) }

      it "false にトグルされること" do
        expect {
          patch favorite_activity_record_path(activity_record)
        }.to change { activity_record.reload.favorited }.from(true).to(false)
      end
    end

    context "他ユーザーのレコードに対して操作すると" do
      let!(:other_activity_record) do
        create(:activity_record, user: other_user, light_time: other_light_time, favorited: false)
      end

      it "更新できず一覧へ戻されること" do
        aggregate_failures do
          expect {
            patch favorite_activity_record_path(other_activity_record)
          }.not_to change { other_activity_record.reload.favorited }
          expect(response).to redirect_to(activity_records_path)
          expect(flash[:alert]).to eq(not_found_message)
        end
      end
    end
  end

  # =========================================================
  # DELETE /activity_records/:id (destroy)
  # =========================================================
  describe "DELETE /activity_records/:id" do
    let!(:activity_record) { create(:activity_record, user: user, light_time: light_time) }

    let(:success_message) do
      I18n.t("defaults.flash_message.deleted", item: ActivityRecord.model_name.human)
    end

    it "ActivityRecord が 1 件減ること" do
      expect { delete activity_record_path(activity_record) }
        .to change(ActivityRecord, :count).by(-1)
    end

    it "一覧ページへリダイレクトし、成功メッセージがセットされること" do
      delete activity_record_path(activity_record)
      aggregate_failures do
        expect(response).to redirect_to(activity_records_path)
        expect(flash[:notice]).to eq(success_message)
      end
    end

    context "他ユーザーのレコードに削除すると" do
      let!(:other_activity_record) { create(:activity_record, user: other_user, light_time: other_light_time) }

      it "削除できず一覧へ戻されること" do
        aggregate_failures do
          expect {
            delete activity_record_path(other_activity_record)
          }.not_to change(ActivityRecord, :count)
          expect(response).to have_http_status(:see_other)
          expect(response).to redirect_to(activity_records_path)
          expect(flash[:alert]).to eq(not_found_message)
        end
      end
    end
  end

  describe "GET /activity_records/pomodoro_timer 浄化タイマーとの排他制御" do
    let(:user) { create(:user) }
    let!(:light_time) { create(:light_time, :current, user: user) }
    let!(:dark_time) { create(:dark_time, user: user) }

    before { sign_in user }

    context "浄化タイマーが計測中のとき" do
      let!(:purification_time) { create(:purification_time, :running, user: user) }

      it "マイページへリダイレクトし、アラートを表示すること" do
        get pomodoro_timer_activity_records_path

        aggregate_failures do
          expect(response).to redirect_to(mypage_path)
          expect(flash[:alert]).to eq "浄化タイマーの実行中はポモドーロタイマーを開始できません"
        end
      end
    end

    context "浄化タイマーが running のまま時間切れになっているとき" do
      let!(:purification_time) { create(:purification_time, :running, user: user) }

      it "ポモドーロ画面を表示すること（永久ロックさせない）" do
        travel_to(11.minutes.from_now) do
          get pomodoro_timer_activity_records_path
          expect(response).to have_http_status(:ok)
        end
      end
    end

    context "浄化タイマーが一時停止中のとき" do
      let!(:purification_time) { create(:purification_time, :paused, user: user) }

      it "ポモドーロ画面を表示すること" do
        get pomodoro_timer_activity_records_path
        expect(response).to have_http_status(:ok)
      end
    end

    context "浄化タイマーが存在しないとき" do
      it "ポモドーロ画面を表示すること" do
        get pomodoro_timer_activity_records_path
        expect(response).to have_http_status(:ok)
      end
    end
  end
end
