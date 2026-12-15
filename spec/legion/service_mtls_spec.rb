# frozen_string_literal: true

require 'spec_helper'
require 'legion/crypt'
require 'legion/crypt/mtls'
require 'legion/crypt/cert_rotation'
require 'timeout'

RSpec.describe Legion::Service do
  let(:service) { described_class.allocate }
  let(:issued) { Queue.new }
  let(:vault_client) { double('VaultClient') }
  let(:certificate) do
    double(data: { certificate: 'certificate', private_key: 'private-key', ca_chain: [],
                   serial_number: 'spec-serial', expiration: Time.now.to_i + 3600 })
  end

  around do |example|
    original_loader = Legion::Settings.loader
    Legion::Settings.loader = Legion::Settings::Loader.new
    Legion::Settings.merge_settings(:crypt, Legion::Crypt::Settings.default)
    Legion::Settings.loader.settings[:security] = { mtls: { enabled: false } }
    Legion::Settings[:client][:name] = 'spec-node'
    example.run
  ensure
    Legion::Settings.loader = original_loader
  end

  after do
    service.shutdown_mtls_rotation
  end

  before do
    allow(Legion::Crypt).to receive(:vault_client).and_return(vault_client)
    allow(vault_client).to receive(:logical_write) do
      issued << true
      certificate
    end
  end

  describe '#setup_mtls_rotation' do
    it 'starts the real rotation worker from the canonical flag despite a disabled legacy flag' do
      Legion::Settings[:crypt][:mtls][:enabled] = true

      service.setup_mtls_rotation
      rotation = service.instance_variable_get(:@cert_rotation)
      Timeout.timeout(2) { issued.pop }

      expect(rotation.running?).to be true
      service.shutdown_mtls_rotation
      expect(rotation.running?).to be false
      expect(service.instance_variable_get(:@cert_rotation)).to be_nil
    end

    it 'does not start rotation from the legacy flag when the canonical flag is disabled' do
      Legion::Settings[:security][:mtls][:enabled] = true
      Legion::Settings[:crypt][:mtls][:enabled] = false

      service.setup_mtls_rotation

      expect(service.instance_variable_get(:@cert_rotation)).to be_nil
      expect(vault_client).not_to have_received(:logical_write)
    end

    it 'keeps rotation disabled with the complete registered Crypt defaults' do
      service.setup_mtls_rotation

      expect(Legion::Settings[:crypt][:mtls][:enabled]).to be false
      expect(service.instance_variable_get(:@cert_rotation)).to be_nil
      expect(vault_client).not_to have_received(:logical_write)
    end
  end
end
