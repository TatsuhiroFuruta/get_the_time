# Chrome 158 での Capybara の後片付けの修正 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Chrome 158 以降でも system spec の後片付け（`reset!`）が失敗せず、テストごとに Cookie と localStorage が消えるようにする。

**Architecture:** `spec/support/capybara.rb` で `Capybara::Selenium::Driver::ChromeDriver` にモジュールを `prepend` し、private メソッド `execute_cdp` の `Storage.clearDataForOrigin`（`origin: "*"`）の呼び出しだけを、`Network.clearBrowserCookies` と、テスト用サーバーのサイトを指定した `Storage.clearDataForOrigin` に置き換える。

**Tech Stack:** Capybara 3.40.0 / selenium-webdriver 4.52.0 / RSpec

**Spec:** `docs/superpowers/specs/2026-11-28-capybara-chrome158-reset-design.md`

## Global Constraints

- コマンドはすべて `docker compose exec web` 経由で実行する。
- コメントは日本語、文字列はダブルクォート。
- コミットメッセージの末尾に `#352` を付ける。Claude-Session の URL 行は入れない。
- 置き換えるのは `cmd == "Storage.clearDataForOrigin"` かつ `params[:origin] == "*"` のときだけ。それ以外は `super` にそのまま渡す。
- sessionStorage の扱いは変えない（Capybara が送る `storageTypes` に含まれるものだけを消す）。
- Docker（`:remote_chrome`）でも `page.driver.browser` は `Selenium::WebDriver::Remote::Driver` で `execute_cdp` に応答し、`Capybara.current_session.server.base_url` は `Capybara.app_host` と一致する（2026-11-28 に確認: どちらも `http://172.18.0.4:4444`）。

## Review Focus

1. **`storageTypes` に `cookies` しか無い場合**（Capybara の `clear_local_storage: false` 指定時）: `Storage.clearDataForOrigin` を空の種類で送らないこと → Task 1 の spec で `storageTypes: "cookies"` を直接渡して確かめる。
2. **サーバーが無いセッション**（`server` が `nil`）: 例外にせず Cookie だけ消すこと → コードの `&.` とガード節で担保（system spec では常にサーバーがあるため spec は書かない）。
3. **ローカルの Chromium 149 では元の命令も通る**ので、後片付けの結果の spec はローカルでは修正前から通る → Chrome 158 での確認は Task 2 の CI に任せる。
4. **ほかの CDP 呼び出し**（`Network.clearBrowserCookies` を Capybara 自身が送る `delete_all_cookies` など）が置き換えの対象にならないこと → Task 1 の spec の「`origin: "*"` では送られない」と、テスト一式で確かめる。
5. **Capybara を上げたとき**にこのモジュールが残り続けること → モジュールのコメントに issue #2865 と削除の条件を書く。

---

### Task 1: `execute_cdp` の差し替えとその spec

**Files:**
- Modify: `spec/support/capybara.rb`（ドライバ登録の前にモジュールを定義して `prepend`）
- Create: `spec/system/capybara_reset_spec.rb`

**Interfaces:**
- Produces: `ClearStorageWithoutWildcardOrigin`（`spec/support/capybara.rb` 内のモジュール）。private の `execute_cdp(cmd, params = {})` を上書きする。

- [ ] **Step 1: 失敗するテストを書く**

`spec/system/capybara_reset_spec.rb`:

```ruby
require "rails_helper"

# Chrome 158 は Storage.clearDataForOrigin の origin: "*" を拒否する（teamcapybara/capybara#2865）。
# spec/support/capybara.rb の差し替えで、Cookie とテスト用サーバーの localStorage が消えることを確かめる。
RSpec.describe "Capybara のセッションのリセット", type: :system do
  let(:user) { create(:user) }
  let(:browser) { page.driver.browser }
  let(:origin) { Capybara.current_session.server.base_url }

  before do
    visit root_path
    allow(browser).to receive(:execute_cdp).and_call_original
  end

  it "origin: \"*\" の代わりに、全サイトの Cookie とテスト用サーバーの localStorage を消す命令を送ること" do
    Capybara.current_session.reset!

    aggregate_failures do
      expect(browser).to have_received(:execute_cdp).with("Network.clearBrowserCookies")
      expect(browser).to have_received(:execute_cdp)
        .with("Storage.clearDataForOrigin", origin: origin, storageTypes: "local_storage")
      expect(browser).not_to have_received(:execute_cdp)
        .with("Storage.clearDataForOrigin", hash_including(origin: "*"))
    end
  end

  it "storageTypes が cookies だけのときは Storage.clearDataForOrigin を送らないこと" do
    page.driver.send(:execute_cdp, "Storage.clearDataForOrigin", origin: "*", storageTypes: "cookies")

    aggregate_failures do
      expect(browser).to have_received(:execute_cdp).with("Network.clearBrowserCookies")
      expect(browser).not_to have_received(:execute_cdp).with("Storage.clearDataForOrigin", anything)
    end
  end

  it "リセット後はログイン状態と localStorage が消えていること" do
    sign_in user
    visit mypage_path
    expect(page).to have_current_path(mypage_path)
    page.execute_script("localStorage.setItem('gtt:activity_lock', 'leftover')")

    Capybara.current_session.reset!

    visit mypage_path
    aggregate_failures do
      expect(page).to have_current_path(new_user_session_path)
      expect(page.evaluate_script("localStorage.getItem('gtt:activity_lock')")).to be_nil
    end
  end
end
```

- [ ] **Step 2: 失敗を確かめる**

Run: `docker compose exec web bundle exec rspec spec/system/capybara_reset_spec.rb`
Expected: 1 つ目と 2 つ目が FAIL（`Network.clearBrowserCookies` が送られていない / `origin: "*"` で送られている）。3 つ目はローカルの Chromium 149 では修正前から PASS する（Review Focus 3）。

- [ ] **Step 3: 実装する**

`spec/support/capybara.rb` に `ClearStorageWithoutWildcardOrigin` を定義し、`Capybara::Selenium::Driver::ChromeDriver.prepend(ClearStorageWithoutWildcardOrigin)` する。中身:

- `private` の `execute_cdp(cmd, params = {})`。条件に当たらなければ `super`。
- `types = params[:storageTypes].to_s.split(",")`。`cookies` を取り除けたら `super("Network.clearBrowserCookies")`。
- `origin = Capybara.current_session.server&.base_url`。`origin` があり、`types` が空でなければ `super(cmd, params.merge(origin: origin, storageTypes: types.join(",")))`。
- コメント: Chrome 158 が `*` を拒否すること、teamcapybara/capybara#2865 へのリンク、「この問題を直した Capybara（#2867 または #2868 を含む版）に上げたら、このモジュールを消す」こと。

- [ ] **Step 4: 通ることを確かめる**

Run: `docker compose exec web bundle exec rspec spec/system/capybara_reset_spec.rb`
Expected: 3 examples, 0 failures

- [ ] **Step 5: テスト一式と Lint**

Run: `docker compose exec web bundle exec rspec && docker compose exec web bin/rubocop`
Expected: 全件 PASS（main 時点の 835 件 + 3 件 = 838 examples, 0 failures）、RuboCop は指摘なし

- [ ] **Step 6: Commit**

```bash
git add spec/support/capybara.rb spec/system/capybara_reset_spec.rb
git commit -m "test: Chrome 158 でも Capybara の後片付けで Cookie と localStorage を消せるようにする #352"
```

---

### Task 2: PR を作り、CI の Chrome 158 で確かめる

- [ ] **Step 1: PR 作成前にコードレビューを通す**

- [ ] **Step 2: PR を作成して CI を待つ**

Expected: `rspec` が成功し、system spec の失敗が 0 件になる。ログの `Session info: chrome=` が 158 以降であることも確かめる。`scan_ruby` は #351（PR #353）がマージされるまで落ちる（想定内）。

- [ ] **Step 3: マージの順番をユーザーと決める**

PR #353（`scan_ruby` が通る）とこの PR（`rspec` が通る）の CI を並べて報告し、どちらを先にマージするかを相談する。先にマージした方を取り込むため、もう片方には main を merge して CI を流し直す（rerun では main の修正が反映されない）。
