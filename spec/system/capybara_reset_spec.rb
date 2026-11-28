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
