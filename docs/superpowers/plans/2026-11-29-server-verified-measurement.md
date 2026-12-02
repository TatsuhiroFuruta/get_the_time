# 活動記録の計測結果をサーバーで裏付ける 実装計画

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** ポモドーロのスタート時刻をサーバー（`users.measurement_started_at`）に記録し、活動記録の登録時にその値と照合して、計測していない時間の登録と浄化タイマーの不正獲得を防ぐ（#355）。

**Architecture:** 初回スタートで `POST /activity_records/start_measurement` を呼び、サーバーが秒単位の時刻を保存して返す。ブラウザはその値を `started_at` としてフォームまで持ち回る。`ActivityRecordForm#save` はユーザー行をロックして照合し、一致すれば値を空に戻して記録を作る。`total_duration` は送らせず、サーバーが `started_at` と（現在時刻で切り詰めた）`ended_at` から計算する。

**Tech Stack:** Rails 8.1 / PostgreSQL / Stimulus / RSpec + Capybara

**Spec:** `docs/superpowers/specs/2026-11-29-server-verified-measurement-design.md`

## Global Constraints

- コマンドは `docker compose exec web ...` で実行する（ローカル直接実行なら接頭辞を外す）。
- UI 文言・フラッシュ・コメントは日本語。新しい文言は `config/locales/views/ja.yml` の `activity_records.flash_message` に置く。
- 文字列はダブルクォート（`spec/` も含む）。`bin/rubocop` を通す。
- コミットメッセージに `#355` を入れる。Claude-Session の URL 行は入れない。末尾に `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`。
- `measurement_started_at` は必ず `Time.current.change(usec: 0)`（秒単位）で保存する。
- `measurement_started_at` の保存・クリアは `update_column`（Devise / `name` のバリデーションを通さない）。
- `deliver_later` / `perform_later` を使わない（本番にワーカーが無い）。

## Review Focus

1. **時刻の表記ゆれ**: URL の `started_at` は `toISOString()`（`...T01:02:03.000Z`）、hidden field は `Time#to_s`（`2026-11-29 01:02:03 UTC`）。どちらでもサーバー値と一致すること → Task 3 の「両方の表記で一致する」テスト。
2. **入力エラーで再表示したあとの再送信**: 422 で再表示したフォームから送り直しても登録できる（`measurement_started_at` が残る）こと → Task 4 のテスト。
3. **ブラウザの時計がずれている利用者**: `ended_at` を「サーバー開始時刻 + 経過時間」で組み立てるので、計測時間がずれないこと → Task 5 の手動確認（OS の時計を数分ずらしてスタート → 終了）。
4. **2 タブ同時送信**: 片方だけ登録され、もう片方は「登録済み」の notice で一覧へ → Task 3 の「2 回目の save」テスト（ロック後に NULL を読む経路）。
5. **スタートの通信失敗**: ボタンが戻り、もう一度押せること → Task 5 の system spec。

---

### Task 1: `users.measurement_started_at` と `User#start_measurement!`

**Files:**
- Create: `db/migrate/20261129000000_add_measurement_started_at_to_users.rb`（タイムスタンプは generator に任せる）
- Modify: `app/models/user.rb`
- Modify: `README.md`（ER 図の `users`）
- Test: `spec/models/user_spec.rb`

**Interfaces:**
- Produces: カラム `users.measurement_started_at :datetime, null: true`（索引なし）。`User#start_measurement! -> ActiveSupport::TimeWithZone`（秒単位の現在時刻を `update_column` で保存し、その値を返す。既存値は上書き）。

- [ ] **Step 1: 失敗するテストを書く**（`spec/models/user_spec.rb` に追加）

```ruby
describe "#start_measurement!" do
  let(:user) { create(:user) }

  it "秒単位の現在時刻を保存して返すこと" do
    travel_to Time.zone.parse("2026-11-29 10:00:00.789") do
      started_at = user.start_measurement!
      aggregate_failures do
        expect(started_at).to eq Time.zone.parse("2026-11-29 10:00:00")
        expect(user.reload.measurement_started_at).to eq started_at
      end
    end
  end

  it "すでに値があっても上書きすること" do
    user.update_column(:measurement_started_at, 1.day.ago.change(usec: 0))
    started_at = user.start_measurement!
    expect(user.reload.measurement_started_at).to eq started_at
  end
end
```

- [ ] **Step 2: 失敗を確認** — `docker compose exec web bundle exec rspec spec/models/user_spec.rb` → `NoMethodError: undefined method 'start_measurement!'`
- [ ] **Step 3: マイグレーションを作って適用** — `bin/rails generate migration AddMeasurementStartedAtToUsers measurement_started_at:datetime` → `bin/rails db:migrate`。`db/schema.rb` の `users` に `t.datetime "measurement_started_at"` が入ることを確認。
- [ ] **Step 4: `User#start_measurement!` を実装** — コメントで「スタートを押したが未登録の計測の開始時刻。秒単位なのは hidden field が秒未満を落とすため（#349 / #355）」と残す。
- [ ] **Step 5: テストが通ることを確認** — 同じコマンドで PASS
- [ ] **Step 6: README の ER 図を更新** — `users { ... }` の `datetime last_request_at` の次に `datetime measurement_started_at "計測中の活動のスタート時刻"` を追加。
- [ ] **Step 7: コミット** — `feat: ユーザーに計測中の活動のスタート時刻を追加 #355`

---

### Task 2: `POST /activity_records/start_measurement`

**Files:**
- Modify: `config/routes.rb`（`resources :activity_records` の `collection` に `post :start_measurement`）
- Modify: `app/controllers/activity_records_controller.rb`
- Test: `spec/requests/activity_records_spec.rb`

**Interfaces:**
- Consumes: `User#start_measurement!`（Task 1）
- Produces: `start_measurement_activity_records_path`。応答は浄化タイマー計測中なら `409` + `{ "counting": true }`（保存しない）、それ以外は `200` + `{ "started_at": "<ISO 8601>" }`（`started_at.iso8601`）。

- [ ] **Step 1: 失敗するテストを書く**（`describe "POST /activity_records/start_measurement"`）
  - 「秒単位の時刻を保存し、同じ値を返すこと」: `travel_to` で `10:00:00.789` に固定 → `post start_measurement_activity_records_path, as: :json` → `response.parsed_body["started_at"]` が `"2026-11-29T10:00:00+09:00"`、`user.reload.measurement_started_at` が `Time.zone.parse("2026-11-29 10:00:00")`。
  - 「浄化タイマーが計測中なら 409 を返し、保存しないこと」: `create(:purification_time, :running, user: user)` → `status 409`、`parsed_body` が `{ "counting" => true }`、`measurement_started_at` は nil のまま。
  - 「既存の値を上書きすること」: 事前に `update_column(..., 1.day.ago.change(usec: 0))` → 保存値が新しい時刻。
- [ ] **Step 2: 失敗を確認** — `bundle exec rspec spec/requests/activity_records_spec.rb -e "start_measurement"` → routing error
- [ ] **Step 3: ルートとアクションを実装** — `def start_measurement` は `current_user.purification_time&.counting?` で分岐。光の時間・闇の時間の有無は確かめない（設計書 2）。
- [ ] **Step 4: テストが通ることを確認**
- [ ] **Step 5: コミット** — `feat: ポモドーロのスタート時刻をサーバーに記録するエンドポイントを追加 #355`

---

### Task 3: `ActivityRecordForm` の照合と `total_duration` の再計算

**Files:**
- Modify: `app/forms/activity_record_form.rb`
- Test: `spec/forms/activity_record_form_spec.rb`（既存 example の前提を書き換える）

**Interfaces:**
- Consumes: `users.measurement_started_at`（Task 1）
- Produces:
  - `attribute :total_duration` を削除し、`#total_duration -> Integer | nil` を計算メソッドにする: `started_at` と `measured_ended_at` が揃い、`measured_ended_at >= started_at` のときだけ `((measured_ended_at - started_at) / 60).floor`、それ以外は nil。`total_duration:` を `new` に渡すと `ActiveModel::UnknownAttributeError` になる（それでよい。コントローラが permit しない）。
  - `#measured_ended_at -> Time | nil`: `[ended_at, Time.current].min`（`ended_at` が nil なら nil）。
  - `#matches_measurement?(user) -> Boolean`: `started_at` / `ended_at` / `user.measurement_started_at` が揃い、`started_at.change(usec: 0) == user.measurement_started_at`、かつ `ended_at >= started_at`。
  - `#invalid_measurement? -> Boolean`: 直前の `save` が照合失敗（二重登録ではない）で失敗したときだけ true。
  - `#save(user)` の順序: `@duplicate = @invalid_measurement = false` → トランザクション開始 → `user.lock!` → `matches_measurement?(user)` が false なら `@duplicate = already_recorded?(user)`、`@invalid_measurement = !@duplicate` として `raise ActiveRecord::Rollback` → `valid?` が false なら `raise ActiveRecord::Rollback` → 照合済みの `user.measurement_started_at` を変数に取ってから `user.update_column(:measurement_started_at, nil)` → `create!`（`started_at:` はその変数＝サーバーの値、`ended_at: measured_ended_at`、`total_duration: total_duration`）→ 特徴量の更新 → `PurificationReward.grant!`。ロールバックした場合は `false`。照合を `valid?` より先に置くのは、照合で必ず失敗する送信を 422 で再表示しないため。`RecordNotUnique` の rescue はそのまま残す。
  - 照合に使う値は必ずロック後に読んだもの（`lock!` は reload する）。

- [ ] **Step 1: 既存 spec の前提を書き換える**
  - `valid_attributes` から `total_duration` を外し、`started_at: started_at`（`let(:started_at) { 1.hour.ago.change(usec: 0) }`）、`ended_at: started_at + 60.minutes` にする。
  - `save` を呼ぶ example の前に `user.update_column(:measurement_started_at, started_at)` を入れる（`before` にまとめてよい）。
  - `total_duration: 25` などを渡していた example は `ended_at: started_at + 25.minutes` に置き換える。2 回目の計測は `measurement_started_at` も新しい開始時刻に更新してから `save` する。
  - `idle_duration` の境界テストは `form.total_duration`（計算値 60）を使う形のまま動く。
- [ ] **Step 2: 新しいテストを書く**
  - `#total_duration`: 「`ended_at - started_at` の分を切り捨てる」（`started_at + 25.minutes + 59.seconds` → 25）/「`ended_at` が未来なら現在時刻までで計算する」（`freeze_time`、`started_at = 30.minutes.ago`、`ended_at = 1.hour.from_now` → 30）/「`ended_at < started_at` なら nil」。
  - `#matches_measurement?`: 「URL の表記（`started_at.iso8601(3)` = `.000Z`）でも hidden field の表記（`started_at.to_s`）でも true」/「`measurement_started_at` が nil なら false」/「1 秒違えば false」/「`ended_at < started_at` なら false」。
  - `#save`:
    - 「成功すると `measurement_started_at` が nil に戻ること」。
    - 「保存される `total_duration` は時刻の差から計算した値で、`ended_at` は現在時刻で切り詰められること」。
    - 「`measurement_started_at` と一致しないと false を返し、`invalid_measurement?` が true で、記録も浄化タイマーの残り時間も `granted_blocks_count` も変わらないこと」。
    - 「照合に失敗した送信は、評価が範囲外でも `invalid_measurement?` が true になること（照合が先）」。
    - 「バリデーションで失敗すると `measurement_started_at` が残ること」。
    - 既存の「2 回目は false を返し、`duplicate?` が true」は、1 回目の成功で値が nil に戻るので、ロック後の照合で二重登録と判定される経路の確認になる。`invalid_measurement?` が false であることも足す。
- [ ] **Step 3: 失敗を確認** — `bundle exec rspec spec/forms/activity_record_form_spec.rb`
- [ ] **Step 4: 実装する**（上の Interfaces どおり）
- [ ] **Step 5: テストが通ることを確認**
- [ ] **Step 6: コミット** — `feat: 活動記録の登録時にサーバーのスタート時刻と照合し、計測時間をサーバーで計算する #355`

---

### Task 4: コントローラ（`new` / `create`）・フォームの view・文言

**Files:**
- Modify: `app/controllers/activity_records_controller.rb`
- Modify: `app/views/activity_records/new.html.erb`（`f.hidden_field :total_duration` を削除）
- Modify: `config/locales/views/ja.yml`
- Test: `spec/requests/activity_records_spec.rb`、`spec/system/activity_records_spec.rb`（「登録フロー」と「戻るボタン」の `before`）

**Interfaces:**
- Consumes: `#matches_measurement?` / `#invalid_measurement?` / `#duplicate?` / `#total_duration`（Task 3）
- Produces: 文言 `activity_records.flash_message.invalid_measurement: この計測は登録できません。別の画面で新しい計測を開始した可能性があります`。`private def redirect_to_invalid_measurement` → `redirect_to mypage_path, alert: t("activity_records.flash_message.invalid_measurement")`。

- [ ] **Step 1: 既存 spec の前提を書き換える** — request / system spec の `form_params` / `valid_params` から `total_duration` を外し、`started_at` を `1.hour.ago.change(usec: 0)`（`let(:started_at)`）にして、`before` で `user.update_column(:measurement_started_at, started_at)`。「`total_duration < 30` のとき」は `ended_at: started_at + 10.minutes` に置き換える。
- [ ] **Step 2: 新しいテストを書く**（request spec）
  - `new`: 「`measurement_started_at` が nil ならマイページへ `invalid_measurement` の alert」/「1 秒違ってもマイページへ」/「登録済みの記録があれば、`measurement_started_at` が nil でも一覧へ `already_recorded` の notice（登録済みが優先）」/「表示される計測時間はサーバーの計算値」（`ended_at: started_at + 25.minutes` かつ `total_duration: 999` を送っても本文に `計測時間: 25 分`）。
  - `create`: 「送った `total_duration` は無視され、時刻の差から計算した値が保存される」/「`measurement_started_at` と一致しないと記録が増えず、マイページへ `invalid_measurement` の alert」/「入力エラーで 422 のあと、正しい値で送り直すと登録できる」。
- [ ] **Step 3: 失敗を確認**
- [ ] **Step 4: 実装する**
  - `new`: 既存の `already_recorded?` 判定のあとに `return redirect_to_invalid_measurement unless @form.matches_measurement?(current_user)`。
  - `create`: `elsif @form.duplicate?` の次に `elsif @form.invalid_measurement?` → `redirect_to_invalid_measurement`。
  - `activity_record_form_params` の permit から `:total_duration` を外す。`activity_record_params` 上のコメントは「計測結果はサーバーで計算する（#355）」旨を一言足す。
  - view は `@form.total_duration` をそのまま使う（計算メソッドになったので 422 再表示でも正しい値）。
- [ ] **Step 5: テストが通ることを確認** — `bundle exec rspec spec/requests/activity_records_spec.rb spec/forms spec/system/activity_records_spec.rb`
- [ ] **Step 6: コミット** — `feat: サーバーのスタート時刻と一致しない計測は登録フォームを表示せず登録もしない #355`

---

### Task 5: タイマー画面の JS

**Files:**
- Modify: `app/javascript/controllers/pomodoro_controller.js`
- Test: `spec/system/activity_records_spec.rb`、`spec/system/timer_exclusion_spec.rb`

**Interfaces:**
- Consumes: `POST /activity_records/start_measurement`（Task 2）
- Produces:
  - `isPurificationCounting()` を削除し、`async requestMeasurementStart()` に置き換える。戻り値は `{ status: "started", startedAt: string }` / `{ status: "counting" }` / `{ status: "failed" }`。`fetch("/activity_records/start_measurement", { method: "POST", headers: { Accept: "application/json", "X-CSRF-Token": <meta csrf-token> } })`。`200` → started、`409` → counting、それ以外・例外 → failed。
  - `startSession()`（初回のみ）: `isConnected` ガードのあと、counting → 既存どおり `location.replace("/mypage?locked=purification")`。failed → `alert("計測を開始できませんでした。通信環境を確認して、もう一度お試しください")`、スタートボタンの `hidden` を外して return（`beforeunload`・リース・出口の入れ替えはしない）。started → `this.serverStartedAt = new Date(result.startedAt)`、`this.firstStartedAt = new Date()`。
  - `saveActivityRecord(lastEndedAt)`: `started_at` = `this.serverStartedAt.toISOString()`、`ended_at` = `new Date(this.serverStartedAt.getTime() + (lastEndedAt - this.firstStartedAt)).toISOString()`、`total_duration` は送らない。
  - コメントで、時計のずれを経過時間だけに閉じ込める理由（設計書 3）と、通信失敗時に始めない理由（サーバーの記録が無いと登録できない）を残す。

- [ ] **Step 1: 既存 system spec のスタブを差し替える** — `controller.isPurificationCounting = ...` の 2 か所を `controller.requestMeasurementStart = () => new Promise(r => setTimeout(() => r({ status: "started", startedAt: new Date().toISOString() }), 1000))`（`timer_exclusion_spec.rb` は `window.__resolvePurification = () => r({ status: "started", startedAt: new Date().toISOString() })`）に置き換える。example 名の「浄化タイマーの問い合わせ中」は「スタートの記録中」に直す。
- [ ] **Step 2: 新しい system spec を書く**（`spec/system/activity_records_spec.rb` の「終了ボタンをクリックしたとき」）
  - 「スタート → 終了 → 評価を選んで記録すると登録でき、開始時刻がサーバーの記録と一致すること」: 既存の「スタート後に終了すると確認ダイアログを経て…」の続きで `choose_all_ratings` 相当 → `click_on "記録する"` → 成功の notice、`user.activity_records.last.started_at` が登録前の `user.reload.measurement_started_at` と一致、登録後は nil。
  - 「スタートの記録に失敗すると計測を始めず、スタートボタンが戻ること」: `page.execute_script` で `window.fetch` を差し替え、URL に `start_measurement` を含むときだけ `Promise.reject(new TypeError("offline"))` → `accept_alert("計測を開始できませんでした。通信環境を確認して、もう一度お試しください") { click_on "スタート", visible: true }` → `have_button("スタート", visible: true)` かつ `have_button("キャンセル", visible: true)`。
- [ ] **Step 3: 失敗を確認** — `bundle exec rspec spec/system/activity_records_spec.rb spec/system/timer_exclusion_spec.rb`（`yarn build` してから）
- [ ] **Step 4: 実装する** → `yarn build`
- [ ] **Step 5: テストが通ることを確認**
- [ ] **Step 6: 手動確認**（Review Focus 3）— `docker compose up` の環境で、OS の時計を数分進めた状態でスタート → 1 分ほど待って終了 → フォームの計測時間が実際の経過分になること。時刻表示（`started_at ~ ended_at`）がサーバー時刻基準になることも確認。
- [ ] **Step 7: コミット** — `feat: ポモドーロのスタート時刻をサーバーに記録し、その値で活動記録を登録する #355`

---

### Task 6: CLAUDE.md の更新と全体確認

**Files:**
- Modify: `CLAUDE.md`（「活動記録のフロー」）

- [ ] **Step 1: CLAUDE.md に追記** — 「活動記録のフロー」の冒頭近くに次を書く。①初回スタートで `POST /activity_records/start_measurement` がサーバーの時刻（秒単位）を `users.measurement_started_at` に保存する。②`ActivityRecordForm#save` はユーザー行をロックしてこの値と照合し、一致したときだけ登録して値を空に戻す。③`total_duration` はブラウザから受け取らず、`started_at` と現在時刻で切り詰めた `ended_at` からサーバーで計算する。④`start_measurement` を経由しない計測は登録できない（#355）。
- [ ] **Step 2: 全体を確認** — `bundle exec rspec`、`bin/rubocop`、`bin/brakeman --no-pager` がすべて通る。
- [ ] **Step 3: コミット** — `docs: 計測結果をサーバーで裏付けるフローを CLAUDE.md に追記 #355`
