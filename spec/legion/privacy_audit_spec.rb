# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Enterprise privacy mode audit logging' do
  describe 'Legion::Service.log_privacy_mode_status' do
    context 'when privacy mode is enabled' do
      before do
        allow(Legion::Settings).to receive(:enterprise_privacy?).and_return(true)
        allow(Legion::Settings).to receive(:[]).with(:logging).and_return(nil)
        allow(Legion::Logging).to receive(:info)
        allow(Legion::Logging).to receive(:emit_tagged)
      end

      it 'logs an info entry when privacy mode is enabled' do
        Legion::Service.log_privacy_mode_status
        expect(Legion::Logging).to have_received(:emit_tagged).with(:info, /enterprise_data_privacy.*enabled/, any_args)
      end
    end

    context 'when privacy mode is disabled' do
      before do
        allow(Legion::Settings).to receive(:enterprise_privacy?).and_return(false)
        allow(Legion::Settings).to receive(:[]).with(:logging).and_return(nil)
        allow(Legion::Logging).to receive(:info)
        allow(Legion::Logging).to receive(:emit_tagged)
      end

      it 'logs an info entry indicating privacy is disabled' do
        Legion::Service.log_privacy_mode_status
        expect(Legion::Logging).to have_received(:emit_tagged).with(:info, /enterprise_data_privacy.*disabled/, any_args)
      end
    end

    it 'uses native privacy and logging dependencies directly' do
      expect(Legion).not_to receive(:const_defined?).with('Logging')
      expect(Legion::Settings).to receive(:enterprise_privacy?).and_return(true)
      allow(Legion::Logging).to receive(:emit_tagged)
      Legion::Service.log_privacy_mode_status
      expect(Legion::Logging).to have_received(:emit_tagged).with(:info, /enterprise_data_privacy.*enabled/, any_args)
    end

    it 'reports operational failures and preserves programming errors' do
      allow(Legion::Service).to receive(:handle_exception)
      allow(Legion::Settings).to receive(:enterprise_privacy?).and_raise(IOError, 'private-detail')
      expect { Legion::Service.log_privacy_mode_status }.not_to raise_error
      expect(Legion::Service).to have_received(:handle_exception).with(
        an_instance_of(Legion::Exception::PrivateError), level: :warn, operation: :log_privacy_mode_status, error_class: 'IOError'
      )
      allow(Legion::Settings).to receive(:enterprise_privacy?).and_raise(ArgumentError)
      expect { Legion::Service.log_privacy_mode_status }.to raise_error(ArgumentError)
    end
  end
end
