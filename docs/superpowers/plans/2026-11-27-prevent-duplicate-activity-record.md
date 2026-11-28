# 活動記録の二重登録防止 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 活動記録の登録後にブラウザの戻るボタンを押すとマイページに戻るようにし、同じ計測の記録を二重に登録できないようにする（浄化タイマーの重複付与も防ぐ）。

**Architecture:** 3 段構えにする。(1) 登録フォームに `data-turbo-action="replace"` を付けて、閲覧履歴のフォームを一覧ページで置き換える。(2) `new` で登録済みの記録を検知して一覧へ移す。(3) `(user_id, started_at)` の一意索引で重複 INSERT を弾く。`ActivityRecordForm#save` は `RecordNotUnique` を受け止めて `duplicate?` を立てる。

**Tech Stack:** Rails 8.1 / PostgreSQL / Turbo 8 / RSpec + Capybara

**Spec:** `docs/superpowers/specs/2026-11-27-prevent-duplicate-activity-record-design.md`

## Global Constraints

- コマンドはすべて `docker compose exec web` 経由で実行する（例: `docker compose exec web bundle exec rspec`）。
- 文言・コメントは日本語。文字列はダブルクォート（rubocop の設定）。
- コミットメッセージの末尾に `#349` を付ける。Claude-Session の URL 行は入れない。
- 重複したときのメッセージは `new` と `create` で同じキー `activity_records.flash_message.already_recorded`（文言: `この活動記録はすでに登録済みです`）を使い、`flash[:notice]` で出す（当初は `flash[:alert]` だったが、PR #350 のコードレビューを受けて変更）。
- `started_at` は**秒単位**で照合する。登録フォームの hidden field は秒未満を落として出力するため、保存される値は秒単位。URL の値はミリ秒付き。
- ポモドーロのタイマー画面の `location.replace` は変更しない。

## Review Focus

1. **URL のミリ秒付き `started_at` と、保存済みの秒単位の値の照合:** 秒に揃えずに照合すると `new` のガードが一度も効かない → Task 2 の form spec と Task 3 の request spec で、ミリ秒付きの値を使って確かめる。
2. **重複時に浄化タイマーが増えないこと（台帳も含む）:** `remaining_time` と `granted_blocks_count` がどちらも変わらない → Task 3 の request spec。
3. **一意索引以外の `RecordNotUnique`:** 重複扱いにしてはいけない。記録が存在しなければ例外を投げ直す → Task 2 の form spec。
4. **入力エラー（422）の後に登録が成功した場合:** 戻るボタンでマイページに戻る（422 の再表示では履歴が増えない）→ Task 4 の system spec。
5. **一意索引を追加したことで既存テストのデータが衝突しないこと:** `travel_to` の中で既定の `started_at` を持つ記録を複数作るテスト → Task 1 で factory を連番にし、テスト一式を流して確かめる。

---

### Task 1: 一意索引を追加し、既存テストのデータを一意にする

**Files:**
- Create: `db/migrate/<timestamp>_add_unique_index_to_activity_records_on_user_id_and_started_at.rb`
- Modify: `db/schema.rb`（マイグレーションで自動更新）
- Modify: `spec/factories/activity_records.rb`
- Modify: 衝突が出た spec（Step 4 で判明したもの）

**Interfaces:**
- Produces: 一意索引 `index_activity_records_on_user_id_and_started_at`（`[:user_id, :started_at]`, `unique: true`）。

- [ ] **Step 1: マイグレーションを生成して索引を書く**

Run: `docker compose exec web bin/rails generate migration AddUniqueIndexToActivityRecordsOnUserIdAndStartedAt`
中身は `add_index :activity_records, %i[user_id started_at], unique: true` のみ。既存の `user_id` 単独の索引は残す。

- [ ] **Step 2: 開発・テスト DB に適用する**

Run: `docker compose exec web bin/rails db:migrate && docker compose exec web bin/rails db:test:prepare`
Expected: `db/schema.rb` に `t.index ["user_id", "started_at"], name: "index_activity_records_on_user_id_and_started_at", unique: true` が入る。開発 DB に重複があって失敗した場合は、作業を止めてユーザーに報告する。

- [ ] **Step 3: factory の `started_at` を連番にする**

`spec/factories/activity_records.rb` の `started_at { 1.hour.ago }` を `sequence(:started_at) { |n| 1.hour.ago - n.minutes }` に変える。日付の判定には `ended_at` を使う（`ACTIVITY_AT`）ので、集計系のテストには影響しない。`:yesterday` トレイトの `started_at` は固定値のままでよい（同じユーザーに 2 件作るテストが出たら Step 4 で対処）。

- [ ] **Step 4: テスト一式を流し、`RecordNotUnique` の失敗を直す**

Run: `docker compose exec web bundle exec rspec`
Expected: 全件 PASS。`ActiveRecord::RecordNotUnique` で落ちたテストは、同じユーザーの記録に別々の `started_at` を明示して直す（テストの意図は変えない）。候補は `spec/models/purification_reward_spec.rb` の `create_record` ヘルパー（`started_at` を `ended_at - total_duration.minutes` から逆算するため、`travel_to` の中で同じ分数の記録を 2 件作ると衝突する）。

- [ ] **Step 5: Commit**

```bash
git add db/migrate db/schema.rb spec
git commit -m "feat: 活動記録の user_id と started_at に一意索引を追加する #349"
```

---

### Task 2: フォームで重複を検知する

**Files:**
- Modify: `app/forms/activity_record_form.rb`
- Test: `spec/forms/activity_record_form_spec.rb`

**Interfaces:**
- Consumes: Task 1 の一意索引。
- Produces:
  - `ActivityRecordForm#already_recorded?(user) -> Boolean`: `started_at` を秒に揃え（`started_at.change(usec: 0)`）、`user.activity_records` に同じ `started_at` の記録があれば `true`。`started_at` が `nil` なら `false`。
  - `ActivityRecordForm#duplicate? -> Boolean`: 直前の `save` が重複のために失敗したときだけ `true`。
  - `save(user)` は重複時に `false` を返す（既存の戻り値の型は変えない）。

- [ ] **Step 1: 失敗するテストを書く**

`spec/forms/activity_record_form_spec.rb` に追加する。

```ruby
describe "#already_recorded?" do
  let(:started_at) { Time.zone.parse("2026-11-27 10:00:00") }

  it "同じ開始時刻（秒単位）の記録があれば true（URL の値はミリ秒付き）" do
    create(:activity_record, user: user, light_time: light_time, started_at: started_at)
    form = described_class.new(valid_attributes.merge(started_at: (started_at + 0.456).iso8601(3))) # URL と同じミリ秒付き
    expect(form.already_recorded?(user)).to be true
  end

  it "他ユーザーの同じ開始時刻の記録では false" do
    create(:activity_record, started_at: started_at)
    form = described_class.new(valid_attributes.merge(started_at: started_at))
    expect(form.already_recorded?(user)).to be false
  end

  it "started_at が nil なら false" do
    expect(described_class.new(valid_attributes.merge(started_at: nil)).already_recorded?(user)).to be false
  end
end

describe "#save（重複時）" do
  before { described_class.new(valid_attributes).save(user) }

  it "同じ開始時刻で 2 回目を保存すると false を返し、duplicate? が true になり、記録は増えない" do
    second = described_class.new(valid_attributes)
    expect { expect(second.save(user)).to be false }.not_to change(ActivityRecord, :count)
    expect(second.duplicate?).to be true
  end

  it "重複以外の RecordNotUnique は投げ直す" do
    second = described_class.new(valid_attributes.merge(started_at: 2.hours.ago))
    allow(user.activity_records).to receive(:create!).and_raise(ActiveRecord::RecordNotUnique)
    expect { second.save(user) }.to raise_error(ActiveRecord::RecordNotUnique)
  end
end
```

- [ ] **Step 2: 失敗を確かめる**

Run: `docker compose exec web bundle exec rspec spec/forms/activity_record_form_spec.rb`
Expected: FAIL（`undefined method 'already_recorded?'` / `ActiveRecord::RecordNotUnique` が外に漏れる）

- [ ] **Step 3: 実装する**

- `already_recorded?(user)` と `duplicate?` を追加する。
- `save` の先頭で `@duplicate = false` にする。`rescue ActiveRecord::RecordNotUnique` を追加し、`already_recorded?(user)` が `true` なら `@duplicate = true` にして `false` を返す。`false` なら `raise` で投げ直す。トランザクションの外で rescue するので、照合はロールバック後に走る。

- [ ] **Step 4: 通ることを確かめる**

Run: `docker compose exec web bundle exec rspec spec/forms/activity_record_form_spec.rb`
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add app/forms/activity_record_form.rb spec/forms/activity_record_form_spec.rb
git commit -m "feat: 活動記録フォームで同じ計測の二重登録を検知する #349"
```

---

### Task 3: コントローラで登録済みの記録を一覧へ移す

**Files:**
- Modify: `app/controllers/activity_records_controller.rb`（`new` / `create`）
- Modify: `config/locales/views/ja.yml`（`activity_records.flash_message.already_recorded`）
- Test: `spec/requests/activity_records_spec.rb`

**Interfaces:**
- Consumes: `ActivityRecordForm#already_recorded?(user)`、`#duplicate?`（Task 2）。

- [ ] **Step 1: 失敗するテストを書く**

`describe "GET /activity_records/new"` と `describe "POST /activity_records"` にそれぞれ context を追加する。

```ruby
# GET /activity_records/new
context "同じ開始時刻の記録がすでにあるとき" do
  let(:started_at) { Time.zone.parse("2026-11-27 10:00:00") }
  before do
    create(:activity_record, user: user, light_time: light_time, started_at: started_at)
    form_params[:activity_record_form][:started_at] = (started_at + 0.456).iso8601(3) # URL と同じミリ秒付き
  end

  it "フォームを表示せず一覧へリダイレクトし、登録済みのメッセージを出すこと" do
    get new_activity_record_path, params: form_params
    aggregate_failures do
      expect(response).to redirect_to(activity_records_path)
      expect(flash[:notice]).to eq I18n.t("activity_records.flash_message.already_recorded")
    end
  end
end

# POST /activity_records
context "同じ開始時刻の記録がすでにあるとき（戻るボタンからの再送信）" do
  before do
    allow(PurificationReward).to receive(:sample_minutes).and_return(10)
    post activity_records_path, params: valid_params # 1 回目（付与 20 分）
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
```

`not_change` が未定義なら、spec ファイル冒頭で `RSpec::Matchers.define_negated_matcher :not_change, :change` を定義する（既に `spec/support` にあればそれを使う）。

- [ ] **Step 2: 失敗を確かめる**

Run: `docker compose exec web bundle exec rspec spec/requests/activity_records_spec.rb`
Expected: 新しい 2 件が FAIL（200 が返る / 例外または記録が増える）

- [ ] **Step 3: 実装する**

- `config/locales/views/ja.yml` の `activity_records.flash_message` に `already_recorded: この活動記録はすでに登録済みです` を追加する。
- `new`: `@form` を組み立てた直後に `@form.already_recorded?(current_user)` なら `redirect_to activity_records_path, notice: t("activity_records.flash_message.already_recorded")` して return。既存のタイマー経由のガード（`params[:activity_record_form]` が無いときのリダイレクト）はその前に残す。
- `create`: `save` が `false` のとき、`@form.duplicate?` なら同じリダイレクトをする。それ以外は既存どおり 422 で再表示する。

- [ ] **Step 4: 通ることを確かめる**

Run: `docker compose exec web bundle exec rspec spec/requests/activity_records_spec.rb`
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add app/controllers/activity_records_controller.rb config/locales/views/ja.yml spec/requests/activity_records_spec.rb
git commit -m "feat: 登録済みの活動記録はフォームを出さず一覧へ移す #349"
```

---

### Task 4: 登録後の戻るボタンでマイページに戻す

**Files:**
- Modify: `app/views/activity_records/new.html.erb`（`form_with` の `data`）
- Test: `spec/system/activity_records_spec.rb`（`describe "登録フロー"`）

- [ ] **Step 1: 失敗するテストを書く**

`describe "登録フロー"` に追加する。既存の `before { visit new_activity_record_path(form_params) }` の前にマイページを履歴に積むため、context 内で `visit mypage_path` してから `visit new_activity_record_path(form_params)` する。

```ruby
context "マイページから登録フォームへ進み、登録したあと戻るボタンを押したとき" do
  before do
    visit mypage_path
    visit new_activity_record_path(form_params)
  end

  it "マイページに戻ること" do
    %w[satisfaction progress quality focus fatigue].each do |attr|
      find("input[name='activity_record_form[#{attr}]'][value='3']").choose
    end
    click_on "記録する"
    expect(page).to have_current_path(activity_records_path)

    page.go_back
    expect(page).to have_current_path(mypage_path)
  end

  it "入力エラーのあとに登録しても、戻るボタンでマイページに戻ること" do
    click_on "記録する" # 評価未選択 → 422 で再表示
    expect(page).to have_content(I18n.t("defaults.flash_message.not_created", item: ActivityRecordForm.model_name.human))

    %w[satisfaction progress quality focus fatigue].each do |attr|
      find("input[name='activity_record_form[#{attr}]'][value='3']").choose
    end
    click_on "記録する"
    expect(page).to have_current_path(activity_records_path)

    page.go_back
    expect(page).to have_current_path(mypage_path)
  end
end
```

外側の `before { visit new_activity_record_path(form_params) }` と二重に visit されても履歴が 1 件増えるだけで結果は変わらないが、紛らわしければ外側の `before` を既存の context 内に移してよい。

- [ ] **Step 2: 失敗を確かめる**

Run: `docker compose exec web bundle exec rspec spec/system/activity_records_spec.rb -e "戻るボタン"`
Expected: FAIL（戻ると `/activity_records/new?...` になる）

- [ ] **Step 3: 実装する**

`new.html.erb` の `form_with` の `data` を `{ action: "submit->activity-lock#release", turbo_action: "replace" }` にする。

- [ ] **Step 4: 通ることを確かめる**

Run: `docker compose exec web bundle exec rspec spec/system/activity_records_spec.rb`
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add app/views/activity_records/new.html.erb spec/system/activity_records_spec.rb
git commit -m "feat: 活動記録の登録後に戻るとマイページへ戻るようにする #349"
```

---

### Task 5: 仕上げ

- [ ] **Step 1: テスト一式・Lint・セキュリティ**

Run: `docker compose exec web bundle exec rspec && docker compose exec web bin/rubocop && docker compose exec web bin/brakeman --no-pager`
Expected: すべて成功

- [ ] **Step 2: 本番の重複確認をユーザーに依頼する**

マージ前に、ユーザーに Neon で次の SQL を実行してもらう。結果が 0 行でなければマージを止め、扱いを相談する。

```sql
SELECT user_id, started_at, COUNT(*)
FROM activity_records
GROUP BY user_id, started_at
HAVING COUNT(*) > 1;
```

- [ ] **Step 3: PR 作成前にコードレビューを通す**
