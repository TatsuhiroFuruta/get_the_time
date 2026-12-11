# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## プロジェクト概要

**Get The Time** は Rails 8.1 製の Web アプリで、ユーザーの自由時間を「光の時間」（本来望んでいる行動の時間）と「闇の時間」（SNS・動画などの誘惑に費やす時間）に分け、ポモドーロ・テクニック風のタイマーで「本来の自分」（自己像形成度合いの指標）を計測するサービスです。ドメイン仕様の全体像は `README.md` に記載されています。`idle_duration`、`desired_self_percentage`、`PurificationTime` のステートマシン等のフィールドはこの仕様に基づいているため、モデルの意味を変更する前に必ず `README.md` を読んでください。

デフォルトロケールは `:ja` です（`config/application.rb`）。UI 文字列、フラッシュメッセージ、コメント、バリデーションメッセージはすべて日本語で記述されています。新しい文言を追加する際もこの規約に従ってください。i18n ファイルは `config/locales/` 配下にあります。

## 技術スタック

- Ruby 3.3.14, Rails 8.1.4.1
- PostgreSQL（本番は Neon）、デプロイ先は Render
- Hotwire (Turbo + Stimulus)、esbuild、Tailwind CSS v4
- Solid Queue / Solid Cache
- 認証: Devise（+ devise-i18n）、検索: Ransack、ページネーション: Kaminari
- テスト: RSpec + FactoryBot + Capybara + Selenium

## よく使うコマンド

本プロジェクトの開発環境は `compose.yml` による Docker 構成が前提です。`web` コンテナの起動コマンドが `bin/dev` を含んでいるため、`docker compose up` するだけで Rails サーバー・esbuild watcher・Tailwind watcher が同時に立ち上がります。ローカルに直接 Ruby / Node を入れている場合は `docker compose exec web` プレフィックスを外し、各コマンドをそのまま実行してください。

```bash
# 開発環境の起動（db / web / chrome の 3 コンテナ）
docker compose up
docker compose up -d                  # バックグラウンド起動
docker compose down                   # 停止

# コンテナ内シェル
docker compose exec web bash

# テスト一式（本プロジェクトは Minitest ではなく RSpec を使用。bin/ci の `bin/rails test` 記述は無視してよい）
docker compose exec web bundle exec rspec
docker compose exec web bundle exec rspec spec/models/user_spec.rb              # 単一ファイル
docker compose exec web bundle exec rspec spec/models/user_spec.rb:42           # 行番号指定での単一 example 実行

# Lint / セキュリティ
docker compose exec web bin/rubocop                  # rubocop-rails-omakase + ダブルクォート強制の設定
docker compose exec web bin/rubocop -a               # 自動修正
docker compose exec web bin/brakeman --no-pager
docker compose exec web bin/bundler-audit check

# DB
docker compose exec web bin/rails db:prepare
docker compose exec web bin/rails db:seed

# アセットビルド（CI では両方実行される）
docker compose exec web yarn build
docker compose exec web bin/rails tailwindcss:build

# その他のワンライナー例
docker compose exec web bin/rails console
docker compose exec web bin/rails routes
docker compose exec web bin/rails generate migration AddFooToBars name:string
```

### Docker 開発環境の構成

`compose.yml` は次の 3 コンテナを起動します:
- `db`: PostgreSQL（`postgresql_data` ボリュームで永続化、ホストの `5432` を公開）
- `web`: Rails アプリ。リポジトリを `/myapp` にマウントし、起動時に `bundle install && rails db:prepare && bin/dev` を実行。ホストの `3000` を公開
- `chrome`: Selenium Standalone Chromium。System Spec から利用

`web` コンテナ内では `SELENIUM_DRIVER_URL=http://chrome:4444/wd/hub` が設定されており、Capybara がリモートドライバに切り替わります（後述）。

### PostgreSQL のバージョン

ローカル（`compose.yml` の `db`）と CI（`.github/workflows/ci.yml` の `services.postgres`）は、どちらも本番の Neon と同じメジャーバージョン `postgres:17` に固定しています（#378）。本番より新しいバージョンで開発・テストすると、新しいバージョンにしかない機能を使っても開発と CI では通り、本番でだけ失敗するためです。

以前はタグを付けていなかったため、イメージを取り直したときに 19 へ上がり、18 で作ったボリュームのデータを読めずに db が起動しなくなりました。PostgreSQL はメジャーバージョンが変わると、データディレクトリをそのまま読めません。

**ボリュームのマウント先はイメージのメジャーバージョンで決まります。** 17 以前のイメージは `PGDATA=/var/lib/postgresql/data` で、そこを `VOLUME` として宣言しています。18 以降は `/var/lib/postgresql/<メジャー>/docker` で、`/var/lib/postgresql` にマウントする想定です。マウント先がイメージの想定とずれると、データは名前付きボリューム（`postgresql_data`）ではなく匿名ボリュームに入り、`docker compose down` のたびに消えます。17 では `/var/lib/postgresql/data` にマウントしてください。

**Neon のメジャーバージョンを上げるときは、この 2 か所のタグも一緒に上げてください。** ローカルの db ボリュームは新しいバージョンでは読めないため、次の順で移します（`pg_dump` / `pg_restore` は web コンテナには入っていないので、db コンテナで実行します）。

1. 上げる前に `docker compose exec -T db pg_dump -U postgres -Fc myapp_development > ~/get_the_time_dev.dump` でデータを取り出す。ダンプには開発データ（メールアドレスや活動記録）が入るため、リポジトリの外に置く（リポジトリ内に置くとコミットや本番イメージの `COPY` に紛れ込む）
2. タグを上げる。17 から 18 以上へ上げるときは、`compose.yml` のマウント先も `/var/lib/postgresql` に変える
3. `docker compose down` のあと `docker volume rm get_the_time_postgresql_data` でボリュームを消し、`docker compose up -d` で起動する。web の `db:prepare` が空の DB を作る（web のログで `Created database` を確認する）
4. `docker compose cp ~/get_the_time_dev.dump db:/tmp/dev.dump` のあと `docker compose exec db pg_restore -U postgres -d myapp_development --clean --if-exists --no-owner /tmp/dev.dump` で戻し、`docker compose up -d` で web を起動し直す
5. `docker compose down` → `up -d` のあともデータが残っていることを確かめ、ダンプを削除する

3 の `db:prepare` は、DB を新しく作ると開発環境に対して `db/seeds.rb` を実行します。seeds は実行のたびに活動記録を追加するので、4 では `--clean` で表ごと作り直して、seeds が入れたデータを残さないようにしています。また、3 で web が seeds のエラーで止まることがありますが、スキーマはできているので、そのまま 4 に進んでかまいません。

### Node.js のバージョン

Node.js のバージョンは `.node-version` を正とし、開発環境（`Dockerfile.dev`）・CI（`actions/setup-node`）・本番（Render）がこれを読みます（#372）。`24.24.0` のようにパッチ版まで書いてください（`Dockerfile.dev` はこの値をそのまま NodeSource のパッケージのバージョン指定に使うため、`24` のような省略形ではビルドが失敗します）。

上げるときは `.node-version` を書き換え、`docker compose up -d --build web` で開発環境のイメージを作り直します。Dependabot は `.node-version` を更新しないので、Node.js のセキュリティリリースが出たら手で上げてください。Kamal 用の `Dockerfile` の `NODE_VERSION` は連動しないため、#370 で削除するまでは一緒に書き換えます。

**Render のダッシュボードに環境変数 `NODE_VERSION` を設定しないでください。** `.node-version` より優先されるため、本番だけ古いバージョンのまま残ります。

### CI

GitHub Actions (`.github/workflows/ci.yml`) は 3 つのジョブを並列実行します:
- `scan_ruby`: Brakeman + bundler-audit
- `lint`: RuboCop（キャッシュあり）
- `rspec`: `yarn build` → `tailwindcss:build` → `db:test:prepare` → `bundle exec rspec`

System Spec が失敗した場合は `tmp/screenshots` のスクリーンショットがアーティファクトとしてアップロードされます。`bin/ci` / `config/ci.rb` は古いローカル CI ランナーで、いまだに `bin/rails test` を参照していますが、正本は GitHub workflow です。

## アーキテクチャ

### ドメインモデル（`db/schema.rb`）

`User` は以下を所有します:
- `has_many :light_times` — 望んでいる行動。`is_current: true` が立つレコードはちょうど 1 件で、切り替えはトランザクション内の `LightTime.switch_current!` で行います。
- `has_one :dark_time` — ユーザーごとに 1 件の闇の時間プロフィール（`user_id` に unique 制約）。
- `has_many :activity_records` — ポモドーロセッションごとの記録。`belongs_to :light_time`。
- `has_one :purification_time` — 浄化タイマー（ユーザーごとに 1 件）。

`ApplicationController` で `authenticate_user!` を全体に適用しているため、すべてのコントローラはデフォルトで認証必須です。

### 活動記録のフロー

`ActivityRecord` 作成は単純な INSERT ではありません:
- `before_save :calculate_desired_self_percentage`（コールバック）— `(total_duration - idle_duration) / total_duration` を算出。
- 浄化タイマーの付与は**1 セッション単位ではなく、その日の光の時間の累計 30 分ごと**です。付与のルールは `PurificationReward`（`app/models/`、テーブルを持たない PORO）のクラスメソッドにまとめてあります。`blocks(minutes)` が累計分数から消化済みブロック数（`floor(累計 / 30)`）を求め、`sample_minutes_for(blocks)` がブロック数だけ `sample_minutes`（`TIME_TABLE` の重み付き抽選）を引いて合計します。**後者は乱数を含むため、同じ入力でも呼ぶたびに結果が変わります。表示・保存で複数回呼ばないこと。**
- **当日累計は活動記録から導出し、払い出し済みブロック数は `purification_times` に保存します**（`granted_blocks_date` / `granted_blocks_count`）。付与数は `floor(累計 / 30) - 払い出し済み` です。累計は記録が削除されると減るため、払い出し済み数まで導出に頼ると、29 分ためた状態で 1 分の記録を作っては消す操作で 1 分ごとに 1 ブロック稼げてしまいます。**`PurificationTime#reset!` / `finish!` はこの台帳に触れないこと。** 触れると、タイマーをリセットするだけで再付与できる抜け穴になります。
- 「その活動がどの日のものか」は `ActivityRecord::ACTIVITY_AT`（= `COALESCE(ended_at, created_at)`）に集約されており、`activity_on` / `within_last_days` / `daily_series` がすべてこの式を使います。1 件のレコードから日付を得る Ruby 側は `ActivityRecord.activity_date` で、同じルールなので定数の隣に置いてあります。`created_at` は記録の送信時刻なので日付の判定には使いません。

浄化タイマーへの「加算（副作用）」も `PurificationReward` が担います。`PurificationReward.grant!(user, activity_record)` が**保存済みの `ActivityRecord` を受け取り**、`user.with_lock` 内でその日の累計を読んで差分ブロック分を `PurificationTime` に加算し、**付与した実分数を返します**。累計の読み取りをロックの外に出すと同時保存で二重付与が起きるため、読み取りから加算までをロック内に閉じています。以前は `after_create :grant_purification_time` コールバックで付与していましたが、付与値を呼び出し側へ返せず、コントローラが表示用に再計算して乱数がズレる不具合があったため、戻り値を返す形に移しました（付与は 1 回だけ計算し、その戻り値を表示にも使う）。その後サービス `PurificationTimeGranter` として切り出していましたが、ルールと付与を 1 か所にまとめるため `PurificationReward` に統合しました（#284）。**`ActivityRecord` を直接 `create` しても付与は走りません。**

`PurificationTime` が `running` の間、残り時間は `remaining_time` ではなく `total_time - 経過秒`（期限は `started_at + total_time`）で計算されます。そのため浄化タイマーへの加算は、`remaining_time` を直接いじらず**必ず `PurificationTime#add_time(seconds)` を経由してください**。`add_time` は、計測中なら `total_time` も延ばし、期限切れのまま `running` で残っていれば先に精算（`idle`・残り 0）してから足します（#282）。保存はせず、呼び出し側が台帳と一緒に `save!` します。

`ActivityRecordForm`（`app/forms/` 配下、`config.autoload_paths << Rails.root.join("app/forms")` でオートロード）がコントローラから使われる書き込み経路です。`ActivityRecord` の作成、関連する `LightTime#characteristic` および `DarkTime#characteristic` の更新、`PurificationReward.grant!` による付与を単一トランザクションでまとめ、付与分数を `granted_purification_minutes` で公開します。**ポモドーロのフローから活動記録を作成する際は、このフォームオブジェクトを必ず経由してください**。直接 `ActivityRecord.create` を呼ぶと特徴量の更新と浄化タイマーの付与が漏れます。

計測結果はサーバーが裏付けます（#355）。ブラウザの送信値だけでは計測時間を水増しできてしまうためです。
- 初回スタート時に `POST /activity_records/start_measurement` がサーバーの時刻（秒単位）を `users.measurement_started_at` に保存します（`User#start_measurement!`）。浄化タイマーが計測中なら 409（`{counting: true}`）で拒否します。ポモドーロの JS は、この呼び出しに失敗したらスタートしません。
- `ActivityRecordForm#save` はユーザー行をロックし、送信された `started_at` を `measurement_started_at` と秒精度で照合します。**一致したときだけ登録し、使った値は空に戻します。** 登録される `started_at` は送信値ではなくサーバー側の値です。一致しなければ、同じ計測の記録がすでにあれば `duplicate?`（一覧へ notice）、なければ `invalid_measurement?`（マイページへ alert）になります（`new` / `create` の両方）。
- `total_duration` はブラウザから受け取りません。`started_at` と、現在時刻で切り詰めた `ended_at`（`measured_ended_at`）からサーバーで計算します。JS は「サーバーの開始時刻 + ブラウザの経過時間」を `ended_at` として送ります。
- **`start_measurement` を経由しない計測は登録できません。** 活動記録の登録をテストするときは、先に `user.start_measurement!`（時刻を固定したいときは `user.update_column(:measurement_started_at, ...)`）で開始時刻を記録してください。

### ポモドーロ / タイマーのルーティング

`config/routes.rb` には `GET /activity_records/pomodoro_timer` という非標準の collection ルートがあり、タイマーのエントリポイントになっています。`new` アクションは `params[:activity_record_form]` が無い場合このパスへリダイレクトします。つまり、タイマー計測後でないとフォームに辿り着けない設計です。コントローラをリファクタする際もこのガードは残してください。

`PurificationTime` はステートマシン（`enum status: { idle, running, paused }`）で、`start!` / `stop!` / `reset!` というカスタムメソッドが `resource :purification_time` の `PATCH` ルートとして公開されています。これらを汎用的な `update` に置き換えないでください。状態遷移によって不変条件（例: `stop!` は残り時間に応じて finish か pause かを判定する）が守られています。

### Ransack の許可リスト

Ransack 検索はモデルごとに明示的に許可された属性のみ可能です:
- `ActivityRecord.ransackable_attributes` → `["comment", "favorited"]`、`ransackable_associations` → `["light_time"]`
- `LightTime.ransackable_attributes` → `["action"]`、`ransackable_associations` → `[]`
- `RegretRecord.ransackable_attributes` → `["favorited"]`、`ransackable_associations` → `[]`

検索対象カラムを追加するときは、ここに明示的に追記してください。Ransack 6 からは、検索に関わるモデルで `ransackable_associations` も定義が必須です（関連を検索させない場合も `[]` を返す）。定義が無いと検索フォームの描画時にエラーになります。

### バックグラウンドジョブとキャッシュ（Solid Queue / Solid Cache）

本番の `config/environments/production.rb` では、Active Job のアダプタが `solid_queue`、キャッシュの保存先が `solid_cache_store` になっています。

**Solid Queue: 本番ではワーカーが動いていません。** `config/puma.rb` の `plugin :solid_queue` は `SOLID_QUEUE_IN_PUMA` が設定されたときだけ有効で、Render では未設定です。Neon にも `solid_queue_*` テーブルはありません（2026-10-19 に管理画面で確認）。`config/deploy.yml` の `SOLID_QUEUE_IN_PUMA: true` と `config/recurring.yml` は Kamal 用に生成されたままのもので、Render の本番には効いていません。

そのため、**`deliver_later` / `perform_later` を書くと本番でだけ失敗します**。テストは test アダプタで動くので、CI では気づけません。Devise のメールも `User#send_devise_notification` で `deliver_now`（同期送信）にしてあります。ジョブが必要になったら、ワーカーの動かし方（`SOLID_QUEUE_IN_PUMA` を有効にすると Neon の compute が常時起き続ける問題など。`docs/superpowers/specs/2026-09-15-guest-login-design.md` 参照）から先に決めてください。

**Solid Cache: 本番で使われています。** `rate_limit`（`RegretSummariesController` の要約生成、`Users::GuestSessionsController` のゲストログイン）は回数を `Rails.cache` に記録するため、本番では Solid Cache（Neon の `solid_cache_entries`）が支えています。Solid Cache を外したり `config.cache_store` を変えたりすると、OpenAI の料金対策とゲストログインの乱用対策が効かなくなります。テストは `:null_store` で何も保存しないため、ここでも CI では気づけません。

Action Cable のアダプタ（Solid Cable）は #314 で削除済みで、導入は #326 で検討します。

### Puma の構成（worker 数・スレッド数）

`config/puma.rb` には `workers` の指定がなく、Puma は環境変数 `WEB_CONCURRENCY` を worker 数として使います。`0` または未設定ならシングルモード（プロセス 1 つ）、`1` 以上ならクラスターモード（親プロセス + worker N 個）です。`1` でもクラスターモードになり、親プロセスの分のメモリが余分にかかります。

- **ローカル（Docker）**: `WEB_CONCURRENCY` を設定していないので、シングルモードで動きます。
- **本番（Render 無料プラン、CPU 0.1・メモリ 512MB）**: ダッシュボードで `WEB_CONCURRENCY=2` になっており、worker 2 つのクラスターモードで動いています（2026-12-09 時点）。

**この値は意図して残しています**（#376）。CPU が 0.1 なので worker を増やしても速くはならず（Ruby の GVL のため、複数のプロセスが並行して計算できるのは CPU が複数あるときだけ）、代わりに Rails がプロセスの数だけメモリに載ります。一方で、worker が落ちたり固まったりしたときに親がすぐ作り直してくれる利点があります。メモリ不足の記録がなく、GET は 1〜3ms で同時に処理中になるリクエストはほぼないため、今は設定を変えていません。

**見直す条件**: Render の Events 画面に「Ran out of memory」が出たら、最初に `WEB_CONCURRENCY=0` にしてシングルモードへ切り替えます。メモリ不足は「遅くなる」のではなく、プロセスの強制終了と再起動として現れます。今は無料プランの「15 分アクセスがないと停止する」仕組みでプロセスがこまめに作り直されていますが、アクセスが増えて停止しなくなると、長く動くプロセスのメモリが積み上がって起きやすくなります。シングルモードにするときは、変数を消さずに `0` を明示してください（Render は新しく作ったサービスに CPU 数から決めた値を自動で入れるため）。有料プランへ移ったら、worker 数をあらためて決め直します。

**スレッド数は `RAILS_MAX_THREADS`（未設定なら 3）で、worker ごとの値です。** 全体ではスレッド数 × worker 数のリクエストを同時に処理できます。同時に処理できる数はシングルモードでもスレッド数で増やせるので、モードを選ぶ理由にはなりません。
- スレッドが効くのは DB や外部 API を待っている時間だけで、増やしすぎると GVL の順番待ちで 1 件ずつの応答が遅くなります。このアプリで長くスレッドを占めるのは、OpenAI の応答を同期で待つ要約生成（`RegretSummariesController#generate`）だけです。
- `config/database.yml` の `pool` も `RAILS_MAX_THREADS`（未設定なら 5）から決まるので、スレッド数を変えると DB の接続数の上限も一緒に変わります。本番の接続数はおおよそ「スレッド数 × worker 数」で、Solid Cache 用の `cache` データベースへの接続はこれとは別に数えます。
- 3〜5 本が目安です。増やすのは、要約生成の重なりでスレッドが足りなくなったときだけで十分です。

### エラー監視（Sentry）

本番の Rails サーバー側のエラーを Sentry（無料の Developer プラン、月 5,000 件）へ送ります（`config/initializers/sentry.rb`）。送信は本番環境で `SENTRY_DSN` が設定されているときだけです。ブラウザ側の JavaScript は監視していません。

**送る内容は最小限に絞っています。** 活動記録などには機微な情報が含まれるためです。ユーザー情報は `ApplicationController#set_sentry_user` が渡す ID だけで、リクエスト本文・クエリ文字列・Cookie・IP アドレス・SQL は送りません。ヘッダーは `User-Agent` だけを許可しています。`Referer` には検索語入りの URL が入るため、SDK の初期設定や `send_default_pii = false` では防げません。設定を変えるときは `spec/requests/sentry_spec.rb` で実際の送信内容を確かめ、プライバシーポリシー第6条も見直してください。

**例外メッセージはそのまま送られます。** PostgreSQL のエラーは行の内容やメールアドレスを含むため、`before_send` でメッセージを `[Filtered]` に置き換えています（クラス名とスタックトレースは残ります）。それ以外の例外や `Sentry.capture_message` の文章は対象外なので、`raise` や `capture_message` のメッセージに利用者の入力を入れないでください。

コード内で `rescue` したエラーは自動では送られません。送りたい場合は `Sentry.capture_exception` を呼びます。

`SENTRY_DSN` を設定すると、Rake タスクと `rails runner` の失敗も送られます。

`Rails::Rack::Logger` より外側で起きたエラーは Sentry に届きません。たとえば、`Forwarded` と `X-Forwarded-For` が矛盾するリクエストの `IpSpoofAttackError` は全ルートで 500 になりますが、Sentry では検知できません（Render のログで確認します）。

### ルートパス

ルートパスは 2 つあります:
- ログイン済み: `authenticated :user { root "mypages#show" }`
- 未ログイン: `root "static_pages#home"`

Devise のコントローラは `app/controllers/users/` 配下でオーバーライドされています。

## テストに関するメモ

- `.rspec` は `spec_helper` のみ require します（`rails_helper` ではない）。Rails が必要な spec では個別に `require "rails_helper"` を行ってください。
- `spec/support/capybara.rb` がドライバ選択を担う**唯一の**ファイルです（先日集約済み）。`SELENIUM_DRIVER_URL` が設定されていれば `:remote_chrome`（Docker 環境）、そうでなければ `:headless_chrome`（CI / ローカル直接実行）が選ばれます。`Capybara.ignore_hidden_elements = false` は意図的な設定です。多くの UI 要素がハンバーガーメニューに隠れているためです。
- Devise の統合ヘルパー（`sign_in`）は `:request` と `:system` の両タイプで読み込まれています（`spec/rails_helper.rb`）。
- `ActiveSupport::Testing::TimeHelpers`（`freeze_time`, `travel_to`）はグローバルに include 済みです。タイマー / 浄化タイマー周りのテストで有用です。

## コードスタイル

`.rubocop.yml` は `rubocop-rails-omakase` を継承しつつ次のオーバーライドを行っています:
- `spec/**/*` も含めてダブルクォート文字列を強制
- `db/schema.rb`、`db/*_schema.rb`、`db/migrate/*` を全 cop の対象外
