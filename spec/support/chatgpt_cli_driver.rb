# frozen_string_literal: true

require 'base64'
require 'fileutils'
require 'legion/json'
require 'open3'
require 'pathname'
require 'rbconfig'
require 'socket'
require 'timeout'
require 'tmpdir'
require 'uri'

class ChatgptCliDriver
  Result = Struct.new(:stdout, :stderr, :status, keyword_init: true) do
    def success?
      status&.success?
    end

    def output
      [stdout, stderr].join
    end
  end

  class Process
    attr_reader :pid

    def initialize(stdin:, wait_thread:, pid:)
      @stdin = stdin
      @wait_thread = wait_thread
      @pid = pid
      @threads = []
      @stdout = +''
      @stderr = +''
      @output = Queue.new
    end

    def wait_for(pattern, timeout: 10)
      Timeout.timeout(timeout) do
        loop do
          line = @output.pop
          return line if pattern.match?(line)
        end
      end
    rescue Timeout::Error
      raise Timeout::Error, "ChatGPT CLI did not emit #{pattern.inspect}.\n#{@stdout}\n#{@stderr}"
    end

    def send_callback(url:, code: ChatgptCliWire::CODE)
      query = URI.decode_www_form(URI(url).query).to_h
      Timeout.timeout(5) do
        socket = TCPSocket.new('127.0.0.1', 1455)
        begin
          target = URI.encode_www_form(state: query.fetch('state'), code: code)
          socket.write("GET /auth/callback?#{target} HTTP/1.1\r\nHost: localhost:1455\r\n\r\n")
          response = socket.read
          raise 'Browser callback was not accepted' unless response.include?('HTTP/1.1 200 OK')
        ensure
          socket.close
        end
      end
    end

    def interrupt
      ::Process.kill('INT', @pid)
    end

    def result(timeout: 20)
      status = Timeout.timeout(timeout) { @wait_thread.value }
      @threads.each(&:join)
      Result.new(stdout: @stdout, stderr: @stderr, status: status)
    ensure
      @stdin.close unless @stdin.closed?
    end

    def stop
      return unless @wait_thread.alive?

      ::Process.kill('TERM', @pid)
      Timeout.timeout(5) { @wait_thread.value }
      @threads.each(&:join)
    rescue Errno::ESRCH
      warn 'Owned ChatGPT CLI process exited during cleanup.'
    ensure
      @stdin.close unless @stdin.closed?
    end

    private

    def add_line(stream:, line:)
      @output << line
      instance_variable_get(stream) << line
    end
  end
  attr_reader :directory

  def initialize(wire:)
    @wire = wire
    @directory = File.realpath(Dir.mktmpdir('legion-chatgpt-cli'))
    @settings = File.join(@directory, 'settings')
    Dir.mkdir(@settings)
    @bootstrap = File.join(@directory, 'oauth_bootstrap.rb')
    @processes = []
    File.write(@bootstrap, <<~RUBY)
      require 'net/http'
      require 'openssl'

      module ChatgptFixtureOAuthPatch
        def build_connection(uri:)
          connection = Net::HTTP.new('127.0.0.1', ENV.fetch('CHATGPT_FIXTURE_PORT').to_i)
          connection.use_ssl = true
          connection.verify_mode = OpenSSL::SSL::VERIFY_PEER
          connection.ca_file = ENV.fetch('CHATGPT_FIXTURE_CA')
          connection
        end
      end
      if ENV['CHATGPT_FIXTURE_MISSING'] == '1'
        module Kernel
          alias_method :chatgpt_fixture_require, :require

          def require(path)
            raise LoadError, 'missing lex-llm-openai fixture dependency' if path == 'legion/extensions/llm/openai'

            chatgpt_fixture_require(path)
          end
        end
      end

      trace = TracePoint.new(:end) do
        next unless defined?(Legion::Extensions::Llm::Openai::Chatgpt::OAuthHttp)

        Legion::Extensions::Llm::Openai::Chatgpt::OAuthHttp.prepend(ChatgptFixtureOAuthPatch)
        trace.disable
      end
      trace.enable
    RUBY
  end

  def run(*args, entrypoint: :executable, callback: nil, extra_env: {})
    executable = entrypoint == :main ? 'legionio' : 'legion'
    command = [RbConfig.ruby, repo_root.join('exe', executable).to_s, *args]
    env = isolated_environment.merge(extra_env)
    stdin, stdout, stderr, wait_thread = Open3.popen3(env, *command, chdir: @directory, unsetenv_others: true)
    process = Process.new(stdin: stdin, wait_thread: wait_thread, pid: wait_thread.pid)
    threads = [
      Thread.new do
        stdout.each_line { |line| process.send(:add_line, stream: :@stdout, line: line) }
      ensure
        stdout.close
      end,
      Thread.new do
        stderr.each_line { |line| process.send(:add_line, stream: :@stderr, line: line) }
      ensure
        stderr.close
      end
    ]
    process.instance_variable_set(:@threads, threads)
    @processes << process
    if callback == :browser
      line = process.wait_for(%r{https://auth\.openai\.com/oauth/authorize\?})
      url = line[%r{https://auth\.openai\.com/oauth/authorize\?[^\s]+}]
      state = @wire.authorize(url: url)
      process.send_callback(url: url)
      raise 'Callback state was not emitted in authorization URL' unless state
    end
    process
  end

  def seed_record(instance:, status:, expires_at: Time.now.to_f + 3600)
    root = File.join(@directory, '.legionio', 'auth', 'llm', 'openai')
    FileUtils.mkdir_p(root, mode: 0o700)
    key = Base64.urlsafe_encode64(instance, padding: false)
    record = { schema_version: 1, instance: instance, auth_mode: 'chatgpt', status: status,
               generation: 'a' * 64 }
    if status == 'authenticated'
      record.merge!(access_token: @wire.access_token, refresh_token: ChatgptCliWire::REFRESH_TOKEN,
                    expires_at: expires_at, account_id: ChatgptCliWire::ACCOUNT,
                    workspace_id: ChatgptCliWire::WORKSPACE, residency: nil)
    else
      record.merge!(account_id: ChatgptCliWire::ACCOUNT, workspace_id: ChatgptCliWire::WORKSPACE)
    end
    path = File.join(root, "#{key}.json")
    File.open(path, File::WRONLY | File::CREAT | File::TRUNC, 0o600) { |file| file.write(Legion::JSON.dump(record)) }
    File.open(File.join(root, "#{key}.lock"), File::WRONLY | File::CREAT, 0o600, &:close)
    path
  end

  def break_storage!
    path = File.join(@directory, '.legionio')
    FileUtils.rm_rf(path)
    File.write(path, 'not a directory')
  end

  def missing_dependency_env
    { 'CHATGPT_FIXTURE_MISSING' => '1' }
  end

  def close
    @processes.each(&:stop)
    FileUtils.remove_entry(@directory) if @directory && File.exist?(@directory)
  end

  private

  def repo_root
    Pathname.new(File.expand_path('../..', __dir__))
  end

  def isolated_environment
    inherited = ENV.to_h.slice('PATH', 'GEM_HOME', 'GEM_PATH', 'RBENV_ROOT', 'RBENV_VERSION',
                               'BUNDLE_BIN_PATH', 'BUNDLER_VERSION', 'LANG', 'LC_ALL', 'TZ')
    inherited.merge(
      'HOME'                 => @directory,
      'XDG_CONFIG_HOME'      => File.join(@directory, 'config'),
      'XDG_CACHE_HOME'       => File.join(@directory, 'cache'),
      'BUNDLE_GEMFILE'       => repo_root.join('Gemfile').to_s,
      'BUNDLE_USER_HOME'     => File.join(@directory, '.bundle'),
      'LEGION_SETTINGS_DIRS' => @settings,
      'LEGION_DNS_BOOTSTRAP' => 'false',
      'CHATGPT_FIXTURE_PORT' => @wire.origin.split(':').last,
      'CHATGPT_FIXTURE_CA'   => @wire.ca_file,
      'RUBYOPT'              => "-rbundler/setup -r#{@bootstrap}"
    )
  end
end
