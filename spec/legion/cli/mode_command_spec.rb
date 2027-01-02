# frozen_string_literal: true

require 'spec_helper'
require 'net/http'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'legion/cli/mode_command'

RSpec.describe Legion::CLI::Mode do
  let(:tmpdir) { Dir.mktmpdir }
  let(:role_file) { File.join(tmpdir, 'role.json') }

  before do
    stub_const('Legion::CLI::Mode::SETTINGS_DIR', tmpdir)
    stub_const('Legion::CLI::Mode::ROLE_FILE', role_file)
    allow(Legion::Logging).to receive(:info)
    allow(Legion::Logging).to receive(:debug)
    allow(Legion::Logging).to receive(:warn)
  end

  after { FileUtils.rm_rf(tmpdir) }

  it 'reads the role and counts a custom selection in fresh CLI processes without starting the host' do
    env = { 'HOME' => tmpdir, 'TMPDIR' => tmpdir, 'LEGION_SETTINGS_DIRS' => tmpdir, 'LEGION_DNS_BOOTSTRAP' => 'false', 'LEGION_MODE' => 'lite' }
    File.write(File.join(tmpdir, 'fixture.json'), Legion::JSON.dump({ role: { profile: 'core' }, extensions: { blocked: ['lex-transformer'] } }))
    executable = File.expand_path('../../../exe/legionio', __dir__)
    out, err, status = Open3.capture3(env, RbConfig.ruby, executable, 'mode', 'show', '--json', chdir: tmpdir)
    expect(status).to be_success, err
    expect(Legion::JSON.load(out)[:extension_profile]).to eq('core')

    args = %w[mode set custom --dry-run --no-color --extensions node,transformer]
    out, err, status = Open3.capture3(env, RbConfig.ruby, executable, *args, chdir: tmpdir)
    expect(status).to be_success, err
    expect(out).to include('Extensions that would load: 1')
    expect(File.exist?(File.join(tmpdir, '.legionio/settings/role.json'))).to be(false)
  end

  it 'keeps the string-keyed role and its selected extensions together' do
    mode = described_class.new
    config = { 'role' => { 'profile' => 'custom', 'extensions' => ['conditioner'] } }
    expect(mode).to receive(:count_extensions_for_profile).with(:custom, extensions: ['conditioner']).and_return(1)
    expect { mode.show_dry_run(mode.formatter, {}, config) }.to output(/Extensions that would load: 1/).to_stdout
  end

  it 'logs discovery I/O errors once and propagates programming errors' do
    mode = described_class.new
    failure = IOError.new('enumeration failed')
    allow(Legion::Extensions).to receive(:find_extensions).and_raise(failure)
    expect(mode).to receive(:handle_exception).once.with(failure, level: :warn, operation: :preview_extension_profile, profile: :core)
    expect(mode.count_extensions_for_profile(:core)).to eq('?')
    allow(Legion::Extensions).to receive(:find_extensions).and_raise(NoMethodError)
    expect { mode.count_extensions_for_profile(:core) }.to raise_error(NoMethodError)
  end

  describe 'VALID_PROFILES' do
    it 'includes the five documented profiles' do
      expect(described_class::VALID_PROFILES).to contain_exactly(:core, :cognitive, :service, :dev, :custom)
    end
  end

  describe '#show' do
    it 'does not report the default role or count during a settings reload' do
      allow(Legion::Readiness).to receive(:status).and_return({ settings: false })
      mode = described_class.new
      expect { mode.show }.to raise_error(Legion::CLI::Error, /reloading/)
      expect(mode.count_extensions_for_profile(:core)).to eq('?')
    end

    it 'displays current process role and profile' do
      mode = described_class.new([], { json: true })
      expect { mode.show }.to output(/process_role/).to_stdout
    end
  end

  describe '#list' do
    it 'displays available profiles and roles' do
      mode = described_class.new([], { json: true })
      expect { mode.list }.to output(/profiles/).to_stdout
    end
  end

  describe '#set' do
    it 'writes profile to role.json' do
      mode = described_class.new([], { json: false, no_color: true })
      mode.set('dev')
      expect(File.exist?(role_file)).to be true
      data = JSON.parse(File.read(role_file), symbolize_names: true)
      expect(data.dig(:role, :profile)).to eq('dev')
    end

    it 'writes custom profile with extensions' do
      mode = described_class.new([], { json: false, no_color: true, extensions: 'tick,react,knowledge' })
      mode.set('custom')
      data = JSON.parse(File.read(role_file), symbolize_names: true)
      expect(data.dig(:role, :profile)).to eq('custom')
      expect(data.dig(:role, :extensions)).to eq(%w[tick react knowledge])
    end

    it 'writes process role when provided' do
      mode = described_class.new([], { json: false, no_color: true, process_role: 'worker' })
      mode.set
      data = JSON.parse(File.read(role_file), symbolize_names: true)
      expect(data.dig(:process, :role)).to eq('worker')
    end

    it 'rejects unknown profile names' do
      mode = described_class.new([], { json: false, no_color: true })
      expect { mode.set('bogus') }.to raise_error(SystemExit)
    end

    it 'rejects custom profile without --extensions' do
      mode = described_class.new([], { json: false, no_color: true })
      expect { mode.set('custom') }.to raise_error(SystemExit)
    end

    it 'rejects unknown process role' do
      mode = described_class.new([], { json: false, no_color: true, process_role: 'bogus' })
      expect { mode.set }.to raise_error(SystemExit)
    end

    it 'does not write config in dry-run mode' do
      mode = described_class.new([], { json: false, no_color: true, dry_run: true })
      mode.set('dev')
      expect(File.exist?(role_file)).to be false
    end

    it 'counts requested custom extensions without publishing a preview as the active role' do
      mode = described_class.new([], { dry_run: true, no_color: true, extensions: 'conditioner,transformer' })
      allow(Legion::CLI::Connection).to receive(:ensure_settings)
      allow(Legion::Extensions).to receive(:gem_names_for_discovery).and_return([{ name: 'lex-conditioner' }, { name: 'lex-transformer' }])
      original = Legion::Extensions.instance_variable_get(:@extensions)
      Legion::Extensions.instance_variable_set(:@extensions, nil)
      Legion::Settings.with_overlay(extensions: { blocked: ['lex-transformer'] }, role: { profile: :custom, extensions: [] }) do
        expect { mode.set('custom') }.to output(/Extensions that would load: 1/).to_stdout
      end
      expect(Legion::Extensions.instance_variable_get(:@extensions)).to be_nil
    ensure
      Legion::Extensions.instance_variable_set(:@extensions, original)
    end

    it 'preserves existing config keys on update' do
      FileUtils.mkdir_p(tmpdir)
      File.write(role_file, JSON.pretty_generate({ role: { profile: 'core' }, custom_key: true }))

      mode = described_class.new([], { json: false, no_color: true })
      mode.set('dev')
      data = JSON.parse(File.read(role_file), symbolize_names: true)
      expect(data.dig(:role, :profile)).to eq('dev')
      expect(data[:custom_key]).to be true
    end

    it 'sets both profile and process role in a single call' do
      mode = described_class.new([], { json: false, no_color: true, process_role: 'worker' })
      mode.set('cognitive')
      data = JSON.parse(File.read(role_file), symbolize_names: true)
      expect(data.dig(:role, :profile)).to eq('cognitive')
      expect(data.dig(:process, :role)).to eq('worker')
    end

    it 'removes extensions key when switching away from custom' do
      FileUtils.mkdir_p(tmpdir)
      File.write(role_file, JSON.pretty_generate({ role: { profile: 'custom', extensions: %w[a b] } }))

      mode = described_class.new([], { json: false, no_color: true })
      mode.set('dev')
      data = JSON.parse(File.read(role_file), symbolize_names: true)
      expect(data.dig(:role, :profile)).to eq('dev')
      expect(data.dig(:role, :extensions)).to be_nil
    end
  end

  describe '#trigger_reload' do
    it 'does not raise when daemon is not running' do
      mode = described_class.new([], { json: false, no_color: true })
      out = Legion::CLI::Output::Formatter.new(json: false, color: false)
      expect(Net::HTTP).to receive(:post).with(URI('http://127.0.0.1:4567/api/reload'), '', 'Content-Type' => 'application/json')
                                         .and_raise(Errno::ECONNREFUSED)
      expect(out).to receive(:warn).with(/Could not reach daemon for reload/)

      expect { mode.send(:trigger_reload, out) }.not_to raise_error
    end
  end
end
