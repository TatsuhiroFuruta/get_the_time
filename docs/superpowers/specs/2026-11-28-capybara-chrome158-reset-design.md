# Chrome 158 で Capybara の後片付けが失敗する問題への対応 設計書

関連 issue: [#352](https://github.com/TatsuhiroFuruta/get_the_time/issues/352)

## 目的

GitHub Actions のランナーの Chrome が 158 に上がり、CI で system spec が全件失敗するようになった（PR #353 の CI: 835 examples, 203 failures。203 件は system spec の全件）。テストの中身はほぼ通っており、失敗はテストごとの後片付けで起きている。CI を再び通るようにし、最新の Chrome でテストを続けられるようにする。

## 原因

Capybara 3.40.0 の Chrome 用 `reset!`（`capybara/selenium/driver_specializations/chrome_driver.rb:54`）は、テストのたびに次の CDP 命令で Cookie と localStorage を消している。

```ruby
execute_cdp('Storage.clearDataForOrigin', origin: '*', storageTypes: storage_types_to_clear)
```

Chrome 158 は `origin: '*'` を受け付けず、`invalid argument: * is not a valid URL` になる。Cookie と localStorage の削除はこの 1 回の命令だけで行われているので、失敗すると両方とも残る。CI で中身まで失敗した 5 件は、これが原因で前のテストの状態が残ったもの（ログイン状態のセッション Cookie、タイマーの排他制御のロック `gtt:activity_lock`）。

Capybara 本体にも報告済み（teamcapybara/capybara #2865）。修正 PR（#2867・#2868）はあるが未マージで、3.40.0 以降のリリースはない。ローカルの Docker の Chromium は 149 で `*` を受け付けるため、ローカルでは再現しない。

## 目標

1. Chrome 158 以降でも、system spec の後片付けがエラーにならない。
2. これまでと同じく、テストごとに Cookie（全サイト分）とテスト用サーバーのサイトの localStorage が消える。
3. Capybara が直ったら、追加したコードを消すだけで元に戻せる。

## 目標外

- sessionStorage の扱い。Capybara はもともと消していない（既定の `clear_session_storage: nil` では対象外）ので、今回も変えない。
- Docker の `chrome` コンテナの Chromium を上げること。

## 検討した方針

| 方針 | 内容 | 採否 |
| --- | --- | --- |
| A. 問題の命令だけを差し替える | `spec/support/capybara.rb` で Capybara の ChromeDriver にモジュールを `prepend` し、`origin: '*'` の命令を、Chrome 158 でも動く命令に置き換える | **採用** |
| B. CI の Chrome を 157 に固定する | ワークフローでバージョンを指定する | 不採用。最新の Chrome でテストできなくなり、固定を外し忘れると古いまま進む |
| C. 修正 PR のブランチの Capybara を使う | Gemfile で未マージのブランチを指定する | 不採用。レビューされていないコードに依存し、Dependabot の管理からも外れる |

A は、Capybara の issue #2865 のコメントで実際に使われ、全件通ったと報告されている方法と同じ考え方。

## 設計

`spec/support/capybara.rb` に次のモジュールを追加し、`Capybara::Selenium::Driver::ChromeDriver.prepend` する。

- 上書きするのは private メソッド `execute_cdp(cmd, params = {})` だけ。
- `cmd == "Storage.clearDataForOrigin"` かつ `params[:origin] == "*"` のときだけ置き換え、それ以外は `super` にそのまま渡す。
- 置き換えの中身:
  - `storageTypes` に `cookies` があれば、`Network.clearBrowserCookies` で全サイトの Cookie を消す（Capybara 自身も `delete_all_cookies` で使っている命令）。
  - 残りの種類（`local_storage`）は、`origin` をテスト用サーバーのサイト（`Capybara.current_session.server&.base_url`）にして `Storage.clearDataForOrigin` を送る。サーバーが無い、または残りの種類が無いときは送らない。
- テスト用サーバーのサイトだけで足りる理由: system spec はテスト用サーバーのページしか開かない。Google 認証の spec も OmniAuth のテストモードで、Google のサイトには移らない。
- Docker 環境（`:remote_chrome`）でも同じモジュールが効く。`server.base_url` は `Capybara.server_host` と `server_port` から組み立てられ、`Capybara.app_host` と一致する。
- モジュールには、Capybara の issue #2865 へのリンクと、「Capybara が直った版に上げたら消す」旨のコメントを書く。

## テスト

ローカルの Chromium 149 では元の命令も通るため、「後片付けが失敗しない」ことはローカルでは確かめられない。そこで次の 2 つで確かめる。

- **差し替えの中身（ローカルで RED → GREEN にできる）:** system spec で、`page.driver.browser` の `execute_cdp` を `and_call_original` で見張り、`Capybara.current_session.reset!` を呼ぶ。次の 3 点を確かめる。
  - `Network.clearBrowserCookies` が送られる
  - `Storage.clearDataForOrigin` が、テスト用サーバーのサイトと `local_storage` で送られる
  - `origin: "*"` では送られない
- **後片付けの結果:** 同じ example の中で、ログインした状態で localStorage に値を入れてから `reset!` する。その後、localStorage が空になり、ログイン状態も消えている（マイページを開くとログイン画面へ移る）ことを確かめる。
- **Chrome 158 での最終確認:** CI で system spec が全件通ること。修正前に全件失敗していたことは、PR #353 の CI で確認済み。

## マージの順番について

この PR の CI でも `scan_ruby` は #351（PR #353）がマージされるまで落ち、PR #353 の `rspec` はこの PR がマージされるまで落ちる。この PR では `rspec` が通ることを、PR #353 では `scan_ruby` が通ることを確かめる。どちらかをマージしたら、もう片方に main を取り込んで CI を流し直す。どちらを先にマージするかは、両方の CI を見てからユーザーと決める。

## 実装者の判断に任せる点

- モジュール名と、`spec/support/capybara.rb` 内での置き場所。
- テストの置き場所（例: `spec/system/capybara_reset_spec.rb`）。
