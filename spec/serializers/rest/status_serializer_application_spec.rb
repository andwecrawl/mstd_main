# frozen_string_literal: true

require 'rails_helper'

RSpec.describe REST::StatusSerializer do
  subject do
    serialized_record_json(
      status,
      described_class,
      options: {
        scope: current_user,
        scope_name: :current_user,
      }
    )
  end

  let(:author) { Fabricate(:user).account }
  let(:application) { Fabricate(:application, name: 'Posting App') }
  let(:status) { Fabricate(:status, account: author, application: application) }

  context 'when another user views the status' do
    let(:current_user) { Fabricate(:user) }

    it 'hides the posting application by default' do
      expect(subject).to_not have_key('application')
    end
  end

  context 'when the author views the status' do
    let(:current_user) { author.user }

    it 'shows the posting application' do
      expect(subject['application']).to include('name' => 'Posting App')
    end
  end
end
