# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'legion/python'
require 'legion/cli/setup_command'

RSpec.describe Legion::CLI::Setup do
  let(:tmpdir) { Dir.mktmpdir }

  after { FileUtils.rm_rf(tmpdir) }

  def capture_stdout
    original = $stdout
    $stdout = StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = original
  end

  describe 'LLM pack definition' do
    let(:native_llm_gems) do
      %w[
        legion-llm
        lex-llm
        lex-llm-anthropic
        lex-llm-azure-foundry
        lex-llm-bedrock
        lex-llm-gemini
        lex-llm-mlx
        lex-llm-ollama
        lex-llm-openai
        lex-llm-vertex
        lex-llm-vllm
      ]
    end

    it 'includes the Legion-native hosted provider extensions' do
      llm_gems = described_class::PACKS.fetch(:llm).fetch(:gems)

      expect(llm_gems).to include(*native_llm_gems)
      expect(llm_gems).not_to include('lex-llm-gateway', 'lex-llm-ledger')
    end

    it 'uses the Legion-native provider stack in the agentic pack' do
      agentic_gems = described_class::PACKS.fetch(:agentic).fetch(:gems)

      expect(agentic_gems).to include(*native_llm_gems)
      expect(agentic_gems).not_to include(
        'lex-azure-ai',
        'lex-bedrock',
        'lex-claude',
        'lex-foundry',
        'lex-gemini',
        'lex-llm-gateway',
        'lex-openai',
        'lex-xai'
      )
    end
  end

  describe 'GAIA pack definition' do
    it 'includes legion-gaia, all lex-agentic-* gems, lex-synapse, lex-mind-growth, and lex-tick' do
      gaia_gems = described_class::PACKS.fetch(:gaia).fetch(:gems)

      expect(gaia_gems).to include('legion-gaia')
      expect(gaia_gems).to include(
        'lex-agentic-affect', 'lex-agentic-attention', 'lex-agentic-defense',
        'lex-agentic-executive', 'lex-agentic-homeostasis', 'lex-agentic-inference',
        'lex-agentic-integration', 'lex-agentic-language', 'lex-agentic-learning',
        'lex-agentic-memory', 'lex-agentic-self', 'lex-agentic-social'
      )
      expect(gaia_gems).to include('lex-synapse', 'lex-mind-growth', 'lex-tick')
    end
  end

  describe 'identity pack definition' do
    it 'includes legion-rbac, lex-identity-system, and lex-identity-kerberos' do
      identity_gems = described_class::PACKS.fetch(:identity).fetch(:gems)

      expect(identity_gems).to include('legion-rbac', 'lex-identity-system', 'lex-identity-kerberos')
    end
  end

  describe 'claude-code' do
    let(:settings_path) { File.join(tmpdir, '.claude', 'settings.json') }
    let(:skill_path)    { File.join(tmpdir, '.claude', 'commands', 'legion.md') }

    before do
      allow(File).to receive(:expand_path).with('~/.claude/settings.json').and_return(settings_path)
      allow(File).to receive(:expand_path).with('~/.claude/commands/legion.md').and_return(skill_path)
    end

    it 'creates the MCP settings file' do
      capture_stdout { described_class.start(%w[claude-code --no-color]) }
      expect(File.exist?(settings_path)).to be true
      data = JSON.parse(File.read(settings_path))
      expect(data.dig('mcpServers', 'legion', 'command')).to eq('legionio')
      expect(data.dig('mcpServers', 'legion', 'args')).to eq(%w[mcp stdio])
    end

    it 'creates the slash command skill file' do
      capture_stdout { described_class.start(%w[claude-code --no-color]) }
      expect(File.exist?(skill_path)).to be true
      content = File.read(skill_path)
      expect(content).to include('name: legion')
      expect(content).to include('legion.discover_tools')
      expect(content).to include('legion.do_action')
      expect(content).to include('legion.run_task')
      expect(content).to include('legion.list_peers')
      expect(content).to include('legion.ask_peer')
    end

    it 'merges with existing MCP servers without overwriting them' do
      FileUtils.mkdir_p(File.dirname(settings_path))
      File.write(settings_path, JSON.pretty_generate({
                                                       'mcpServers' => {
                                                         'other-server' => { 'command' => 'other', 'args' => [] }
                                                       }
                                                     }))

      capture_stdout { described_class.start(%w[claude-code --no-color]) }
      data = JSON.parse(File.read(settings_path))
      expect(data.dig('mcpServers', 'other-server', 'command')).to eq('other')
      expect(data.dig('mcpServers', 'legion', 'command')).to eq('legionio')
    end

    it 'skips MCP entry if already present without --force' do
      FileUtils.mkdir_p(File.dirname(settings_path))
      File.write(settings_path, JSON.pretty_generate({
                                                       'mcpServers' => {
                                                         'legion' => { 'command' => 'legionio', 'args' => %w[mcp stdio] }
                                                       }
                                                     }))

      output = capture_stdout { described_class.start(%w[claude-code --no-color]) }
      expect(output).to include('already present')
    end

    it 'overwrites MCP entry when --force is passed' do
      FileUtils.mkdir_p(File.dirname(settings_path))
      File.write(settings_path, JSON.pretty_generate({
                                                       'mcpServers' => {
                                                         'legion' => { 'command' => 'old', 'args' => [] }
                                                       }
                                                     }))

      capture_stdout { described_class.start(%w[claude-code --force --no-color]) }
      data = JSON.parse(File.read(settings_path))
      expect(data.dig('mcpServers', 'legion', 'command')).to eq('legionio')
    end

    it 'outputs JSON when --json is passed' do
      output = capture_stdout { described_class.start(%w[claude-code --json]) }
      parsed = JSON.parse(output, symbolize_names: true)
      expect(parsed[:platform]).to eq('claude-code')
      expect(parsed[:installed]).to be_an(Array)
    end
  end

  describe 'cursor' do
    let(:mcp_path) { File.join(tmpdir, '.cursor', 'mcp.json') }

    before do
      allow(Dir).to receive(:pwd).and_return(tmpdir)
    end

    it 'creates .cursor/mcp.json with legion MCP entry' do
      capture_stdout { described_class.start(%w[cursor --no-color]) }
      expect(File.exist?(mcp_path)).to be true
      data = JSON.parse(File.read(mcp_path))
      expect(data.dig('mcpServers', 'legion', 'command')).to eq('legionio')
      expect(data.dig('mcpServers', 'legion', 'args')).to eq(%w[mcp stdio])
    end

    it 'merges with existing cursor MCP servers' do
      FileUtils.mkdir_p(File.dirname(mcp_path))
      File.write(mcp_path, JSON.pretty_generate({
                                                  'mcpServers' => {
                                                    'existing' => { 'command' => 'existing', 'args' => [] }
                                                  }
                                                }))

      capture_stdout { described_class.start(%w[cursor --no-color]) }
      data = JSON.parse(File.read(mcp_path))
      expect(data.dig('mcpServers', 'existing', 'command')).to eq('existing')
      expect(data.dig('mcpServers', 'legion', 'command')).to eq('legionio')
    end

    it 'skips if already configured without --force' do
      FileUtils.mkdir_p(File.dirname(mcp_path))
      File.write(mcp_path, JSON.pretty_generate({
                                                  'mcpServers' => {
                                                    'legion' => { 'command' => 'legionio', 'args' => %w[mcp stdio] }
                                                  }
                                                }))

      output = capture_stdout { described_class.start(%w[cursor --no-color]) }
      expect(output).to include('already present')
    end

    it 'overwrites when --force is passed' do
      FileUtils.mkdir_p(File.dirname(mcp_path))
      File.write(mcp_path, JSON.pretty_generate({
                                                  'mcpServers' => {
                                                    'legion' => { 'command' => 'old', 'args' => [] }
                                                  }
                                                }))

      capture_stdout { described_class.start(%w[cursor --force --no-color]) }
      data = JSON.parse(File.read(mcp_path))
      expect(data.dig('mcpServers', 'legion', 'command')).to eq('legionio')
    end

    it 'outputs JSON when --json is passed' do
      output = capture_stdout { described_class.start(%w[cursor --json]) }
      parsed = JSON.parse(output, symbolize_names: true)
      expect(parsed[:platform]).to eq('cursor')
      expect(parsed[:installed]).to be_an(Array)
    end
  end

  describe 'vscode' do
    let(:mcp_path) { File.join(tmpdir, '.vscode', 'mcp.json') }

    before do
      allow(Dir).to receive(:pwd).and_return(tmpdir)
    end

    it 'creates .vscode/mcp.json with vscode-style legion entry' do
      capture_stdout { described_class.start(%w[vscode --no-color]) }
      expect(File.exist?(mcp_path)).to be true
      data = JSON.parse(File.read(mcp_path))
      expect(data.dig('servers', 'legion', 'type')).to eq('stdio')
      expect(data.dig('servers', 'legion', 'command')).to eq('legionio')
      expect(data.dig('servers', 'legion', 'args')).to eq(%w[mcp stdio])
    end

    it 'merges with existing vscode servers' do
      FileUtils.mkdir_p(File.dirname(mcp_path))
      File.write(mcp_path, JSON.pretty_generate({
                                                  'servers' => {
                                                    'other' => { 'type' => 'stdio', 'command' => 'other', 'args' => [] }
                                                  }
                                                }))

      capture_stdout { described_class.start(%w[vscode --no-color]) }
      data = JSON.parse(File.read(mcp_path))
      expect(data.dig('servers', 'other', 'command')).to eq('other')
      expect(data.dig('servers', 'legion', 'command')).to eq('legionio')
    end

    it 'skips if already configured without --force' do
      FileUtils.mkdir_p(File.dirname(mcp_path))
      File.write(mcp_path, JSON.pretty_generate({
                                                  'servers' => {
                                                    'legion' => { 'type' => 'stdio', 'command' => 'legionio',
                                                                  'args' => %w[mcp stdio] }
                                                  }
                                                }))

      output = capture_stdout { described_class.start(%w[vscode --no-color]) }
      expect(output).to include('already present')
    end

    it 'overwrites when --force is passed' do
      FileUtils.mkdir_p(File.dirname(mcp_path))
      File.write(mcp_path, JSON.pretty_generate({
                                                  'servers' => {
                                                    'legion' => { 'type' => 'stdio', 'command' => 'old', 'args' => [] }
                                                  }
                                                }))

      capture_stdout { described_class.start(%w[vscode --force --no-color]) }
      data = JSON.parse(File.read(mcp_path))
      expect(data.dig('servers', 'legion', 'command')).to eq('legionio')
    end

    it 'outputs JSON when --json is passed' do
      output = capture_stdout { described_class.start(%w[vscode --json]) }
      parsed = JSON.parse(output, symbolize_names: true)
      expect(parsed[:platform]).to eq('vscode')
      expect(parsed[:installed]).to be_an(Array)
    end
  end

  describe 'python' do
    let(:venv_dir) { File.join(tmpdir, 'python') }
    let(:marker)   { File.join(tmpdir, '.python-venv') }

    before do
      stub_const('Legion::CLI::Setup::PYTHON_VENV_DIR', venv_dir)
      stub_const('Legion::CLI::Setup::PYTHON_MARKER', marker)
    end

    it 'exits with error when python3 is not found' do
      allow(Legion::Python).to receive(:find_system_python3).and_return(nil)
      expect do
        capture_stdout { described_class.start(%w[python --no-color]) }
      end.to raise_error(SystemExit)
    end

    def setup_venv_stubs
      allow(Legion::Python).to receive(:find_system_python3).and_return('/usr/bin/python3')

      # Pre-create venv structure so the system() call to create venv is skipped
      pip_path = File.join(venv_dir, 'bin', 'pip')
      FileUtils.mkdir_p(File.join(venv_dir, 'bin'))
      File.write(File.join(venv_dir, 'pyvenv.cfg'), 'home = /usr')
      FileUtils.touch(pip_path)
      File.chmod(0o755, pip_path)

      mock_status = instance_double(::Process::Status, success?: true)
      allow(Open3).to receive(:capture2e).and_return(['Successfully installed', mock_status])
    end

    it 'creates venv when python3 is available' do
      setup_venv_stubs
      output = capture_stdout { described_class.start(%w[python --no-color]) }
      expect(output).to include('Python environment ready')
    end

    it 'outputs JSON when --json is passed' do
      setup_venv_stubs
      output = capture_stdout { described_class.start(%w[python --json]) }
      parsed = JSON.parse(output, symbolize_names: true)
      expect(parsed[:venv]).to eq(venv_dir)
      expect(parsed[:results]).to be_an(Array)
    end

    it 'destroys and recreates venv with --rebuild' do
      setup_venv_stubs
      output = capture_stdout { described_class.start(%w[python --rebuild --no-color]) }
      expect(output).to include('Rebuilding')
    end

    it 'reports failed packages in results' do
      setup_venv_stubs
      fail_status = instance_double(::Process::Status, success?: false)
      allow(Open3).to receive(:capture2e).and_return(['error: no matching distribution', fail_status])
      output = capture_stdout do
        described_class.start(%w[python --json])
      rescue SystemExit
        # expected — exit 1 on package failure
      end
      parsed = begin
        JSON.parse(output, symbolize_names: true)
      rescue StandardError
        nil
      end
      expect(parsed[:results]).to be_an(Array) if parsed
    end
  end

  describe 'status' do
    before do
      allow(Dir).to receive(:pwd).and_return(tmpdir)
      allow(File).to receive(:expand_path).with('~/.claude/settings.json')
                                          .and_return(File.join(tmpdir, '.claude', 'settings.json'))
    end

    it 'shows not configured when no files exist' do
      output = capture_stdout { described_class.start(%w[status --no-color]) }
      expect(output).to include('Claude Code')
      expect(output).to include('Cursor')
      expect(output).to include('VS Code')
      expect(output).to include('not configured')
    end

    it 'shows configured when claude settings has legion entry' do
      settings_path = File.join(tmpdir, '.claude', 'settings.json')
      FileUtils.mkdir_p(File.dirname(settings_path))
      File.write(settings_path, JSON.pretty_generate({
                                                       'mcpServers' => {
                                                         'legion' => { 'command' => 'legionio', 'args' => %w[mcp stdio] }
                                                       }
                                                     }))

      output = capture_stdout { described_class.start(%w[status --no-color]) }
      expect(output).to match(/Claude Code.*configured/m)
    end

    it 'shows configured count in summary' do
      output = capture_stdout { described_class.start(%w[status --no-color]) }
      expect(output).to match(/\d+ of \d+ platform/)
    end

    it 'outputs JSON when --json is passed' do
      output = capture_stdout { described_class.start(%w[status --json]) }
      parsed = JSON.parse(output, symbolize_names: true)
      expect(parsed[:platforms]).to be_an(Array)
      expect(parsed[:platforms].size).to eq(3)
      parsed[:platforms].each do |p|
        expect(p).to have_key(:name)
        expect(p).to have_key(:configured)
      end
    end
  end

  describe 'proxy-mode' do
    let(:codex_dir)   { File.join(tmpdir, '.codex') }
    let(:codex_path)  { File.join(codex_dir, 'config.toml') }
    let(:claude_dir)  { File.join(tmpdir, '.claude') }
    let(:claude_path) { File.join(claude_dir, 'settings.json') }
    let(:zshrc_path)  { File.join(tmpdir, '.zshrc') }
    let(:zsh_file)    { File.join(tmpdir, '.zsh_legionio') }
    let(:packs_dir)   { File.join(tmpdir, '.legionio', '.packs') }

    before do
      allow(File).to receive(:expand_path).with('~/.codex').and_return(codex_dir)
      allow(File).to receive(:expand_path).with('~/.codex/config.toml').and_return(codex_path)
      allow(File).to receive(:expand_path).with('~/.claude').and_return(claude_dir)
      allow(File).to receive(:expand_path).with('~/.claude/settings.json').and_return(claude_path)
      allow(File).to receive(:expand_path).with('~/.zshrc').and_return(zshrc_path)
      allow(File).to receive(:expand_path).with('~/.zsh_legionio').and_return(zsh_file)
      allow(File).to receive(:expand_path).with('~/.legionio/.packs').and_return(packs_dir)
      allow(File).to receive(:expand_path).with('~/.legionio/settings/packs.json').and_return(File.join(tmpdir, '.legionio', 'settings', 'packs.json'))
      allow(File).to receive(:expand_path).with('~/.legionio/.packs/proxy-mode').and_return(File.join(packs_dir, 'proxy-mode'))
    end

    it 'upserts [model_providers.legionio] block into ~/.codex/config.toml' do
      capture_stdout { described_class.start(%w[proxy-mode --no-color]) }
      expect(File.exist?(codex_path)).to be true

      content = File.read(codex_path)
      expect(content).to include('[model_providers.legionio]')
      expect(content).to include('base_url = "http://localhost:4567/v1"')
      expect(content).to include('wire_api = "responses"')
      expect(content).not_to include('profile = "legionio"')
    end

    it 'creates ~/.codex/legionio.config.toml with provider config' do
      capture_stdout { described_class.start(%w[proxy-mode --no-color]) }
      profile_path = File.join(codex_dir, 'legionio.config.toml')
      expect(File.exist?(profile_path)).to be true

      content = File.read(profile_path)
      expect(content).to include('model = "legionio"')
      expect(content).to include('model_provider = "legionio"')
      expect(content).to include('base_url = "http://localhost:4567/v1"')
      expect(content).to include('wire_api = "responses"')
      expect(content).to include('api_key = "legion"')
      expect(content).to include('model_catalog_json')
    end

    it 'creates ~/.codex/legionio-catalog.json with legionio model entry' do
      capture_stdout { described_class.start(%w[proxy-mode --no-color]) }
      catalog_path = File.join(codex_dir, 'legionio-catalog.json')
      expect(File.exist?(catalog_path)).to be true

      catalog = JSON.parse(File.read(catalog_path))
      model = catalog['models'].first
      expect(model['slug']).to eq('legionio')
      expect(model['display_name']).to eq('LegionIO')
      expect(model['context_window']).to eq(262_144)
      expect(model['context_size']).to eq(262_144)
    end

    it 'does not write ~/.claude/settings.json' do
      capture_stdout { described_class.start(%w[proxy-mode --no-color]) }
      expect(File.exist?(claude_path)).to be false
    end

    it 'adds provider block to existing config.toml without destroying its content' do
      FileUtils.mkdir_p(File.dirname(codex_path))
      File.write(codex_path, "[model_providers.openai]\napi_key = \"sk-existing\"\n")

      capture_stdout { described_class.start(%w[proxy-mode --no-color]) }
      content = File.read(codex_path)
      expect(content).to include('[model_providers.legionio]')
      expect(content).to include('api_key = "sk-existing"')
      expect(content).not_to include('profile = "legionio"')
    end

    it 'does not duplicate profile line when config.toml already has it' do
      FileUtils.mkdir_p(File.dirname(codex_path))
      File.write(codex_path, "profile = \"legionio\"\n")

      capture_stdout { described_class.start(%w[proxy-mode --no-color]) }
      content = File.read(codex_path)
      expect(content.scan('profile = "legionio"').size).to eq(1)
    end

    it 'overwrites when --force is passed' do
      FileUtils.mkdir_p(File.dirname(codex_path))
      File.write(codex_path, 'existing content')
      FileUtils.mkdir_p(File.dirname(claude_path))
      File.write(claude_path, '{}')

      output = capture_stdout { described_class.start(%w[proxy-mode --force --no-color]) }
      expect(output).to include('Written')
    end

    it 'accepts --port and --host options' do
      capture_stdout { described_class.start(%w[proxy-mode --host 0.0.0.0 --port 9292 --no-color]) }
      profile_path = File.join(codex_dir, 'legionio.config.toml')
      expect(File.exist?(profile_path)).to be true

      content = File.read(profile_path)
      expect(content).to include('base_url = "http://0.0.0.0:9292/v1"')
    end

    it 'outputs JSON when --json is passed' do
      output = capture_stdout { described_class.start(%w[proxy-mode --json]) }
      parsed = JSON.parse(output, symbolize_names: true)
      expect(parsed[:written]).to be_an(Array)
      expect(parsed[:skipped]).to be_an(Array)
      expect(parsed[:base_url]).to include('localhost:4567')
    end

    it 'registers the proxy command' do
      commands = described_class.all_commands.keys
      expect(commands).to include('proxy_mode')
    end

    context 'zsh shell functions' do
      it 'skips zsh setup when ~/.zshrc does not exist' do
        capture_stdout { described_class.start(%w[proxy-mode --no-color]) }
        expect(File.exist?(zsh_file)).to be false
      end

      context 'when ~/.zshrc exists' do
        before { File.write(zshrc_path, "# existing zshrc\n") }

        it 'writes ~/.zsh_legionio with claude-legionio and codex-legionio functions' do
          capture_stdout { described_class.start(%w[proxy-mode --no-color]) }
          expect(File.exist?(zsh_file)).to be true
          content = File.read(zsh_file)
          expect(content).to include('claude-legionio()')
          expect(content).to include('codex-legionio()')
          expect(content).to include('ANTHROPIC_BASE_URL=http://localhost:4567')
          expect(content).to include('CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY=1')
          expect(content).to include('unset ANTHROPIC_DEFAULT_OPUS_MODEL')
          expect(content).to include('unset ANTHROPIC_DEFAULT_SONNET_MODEL')
          expect(content).to include('unset ANTHROPIC_DEFAULT_HAIKU_MODEL')
          expect(content).to include('claude --model legionio')
          expect(content).to include('codex --profile legionio')
        end

        it 'appends source line to ~/.zshrc' do
          capture_stdout { described_class.start(%w[proxy-mode --no-color]) }
          zshrc = File.read(zshrc_path)
          expect(zshrc).to include('[ -f ~/.zsh_legionio ] && source ~/.zsh_legionio')
        end

        it 'does not duplicate source line when run twice' do
          2.times { capture_stdout { described_class.start(%w[proxy-mode --no-color]) } }
          zshrc = File.read(zshrc_path)
          expect(zshrc.scan('source ~/.zsh_legionio').size).to eq(1)
        end

        it 'replaces ~/.zsh_legionio on re-run (always overwrite)' do
          File.write(zsh_file, "# old content\n")
          capture_stdout { described_class.start(%w[proxy-mode --no-color]) }
          expect(File.read(zsh_file)).to include('claude-legionio()')
          expect(File.read(zsh_file)).not_to include('# old content')
        end

        it 'uses --host and --port in the generated functions' do
          capture_stdout { described_class.start(%w[proxy-mode --host 10.0.0.1 --port 9000 --no-color]) }
          expect(File.read(zsh_file)).to include('ANTHROPIC_BASE_URL=http://10.0.0.1:9000')
        end
      end
    end
  end
end
