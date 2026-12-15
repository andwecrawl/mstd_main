# frozen_string_literal: true

require 'rails_helper'

RSpec.describe FeedManager do
  subject { described_class.instance }

  let(:notice) { Fabricate(:account, username: 'notice') }
  let(:reader) { Fabricate(:account) }

  before { stub_const('PublicFeed::ANNOUNCEMENT_USERNAME', 'notice') }

  describe '#populate_home with an announcement account' do
    def home_of(account)
      HomeFeed.new(account).get(20).map(&:id)
    end

    it 'adds announcements to the regenerated home feed of non-followers' do
      announcement = Fabricate(:status, account: notice, visibility: :unlisted)

      subject.populate_home(reader)

      expect(home_of(reader)).to include(announcement.id)
    end

    it 'does not add direct messages of the announcement account' do
      direct = Fabricate(:status, account: notice, visibility: :direct)

      subject.populate_home(reader)

      expect(home_of(reader)).to_not include(direct.id)
    end

    it 'respects mutes' do
      announcement = Fabricate(:status, account: notice, visibility: :unlisted)
      reader.mute!(notice)

      subject.populate_home(reader)

      expect(home_of(reader)).to_not include(announcement.id)
    end
  end
end
