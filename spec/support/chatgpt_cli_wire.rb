# frozen_string_literal: true

require 'base64'
require 'digest'
require 'legion/json'
require 'openssl'
require 'socket'
require 'timeout'
require 'uri'

# Core owns this wire service; no provider spec support or provider globals are loaded.
class ChatgptCliWire
  CODE = 'core-browser-authorization-secret'
  DEVICE_CODE = 'core-device-authorization-secret'
  DEVICE_ID = 'core-device-auth-id-secret'
  VERIFIER = 'core-device-verifier-secret'
  REFRESH_TOKEN = 'core-refresh-token-secret'
  ERROR_SECRET = 'core-upstream-error-secret'
  USER_CODE = 'CORE-1234'
  ACCOUNT = 'core-account'
  WORKSPACE = 'core-workspace'

  attr_reader :origin, :ca_file, :access_token, :id_token

  def initialize(directory:)
    @mutex = Mutex.new
    @requests = []
    @scenario = :success
    @challenge = nil
    @access_token = jwt(marker: 'core-access-token-secret')
    @id_token = jwt(marker: 'core-id-token-secret')
    context = tls_context(directory: directory)
    @server = TCPServer.new('127.0.0.1', 0)
    @origin = "https://127.0.0.1:#{@server.addr[1]}"
    @stop_reader, @stop_writer = IO.pipe
    @thread = Thread.new { serve(context: context) }
    @thread.report_on_exception = false
  end

  def scenario=(value)
    @mutex.synchronize { @scenario = value }
  end

  def requests
    @mutex.synchronize { @requests.map(&:dup) }
  end

  def secrets
    [CODE, DEVICE_CODE, DEVICE_ID, VERIFIER, REFRESH_TOKEN, ERROR_SECRET, access_token, id_token]
  end

  def authorize(url:)
    uri = URI(url)
    params = URI.decode_www_form(uri.query).to_h
    raise 'Unexpected authorization origin' unless uri.host == 'auth.openai.com' && uri.path == '/oauth/authorize'
    raise 'Missing browser PKCE challenge' unless params['code_challenge_method'] == 'S256' && params['code_challenge']
    raise 'Unexpected callback URI' unless params['redirect_uri'] == 'http://localhost:1455/auth/callback'

    @mutex.synchronize { @challenge = params.fetch('code_challenge') }
    params.fetch('state')
  end

  def close
    return if @stop_writer.closed?

    @stop_writer.write('.') if @thread.alive?
    raise 'OAuth fixture did not stop cooperatively' unless @thread.join(7)

    @thread.value
  ensure
    @server&.close unless @server&.closed?
    @stop_reader&.close unless @stop_reader&.closed?
    @stop_writer&.close unless @stop_writer&.closed?
  end

  private

  def jwt(marker:)
    payload = { marker: marker, 'https://api.openai.com/auth' => {
      chatgpt_account_id: ACCOUNT, chatgpt_workspace_id: WORKSPACE
    } }
    "e30.#{Base64.urlsafe_encode64(Legion::JSON.dump(payload), padding: false)}.#{marker}"
  end

  def tls_context(directory:)
    ca_key = OpenSSL::PKey::RSA.new(2048)
    ca = certificate(key: ca_key, name: 'Core CLI isolated CA', serial: 1)
    extensions = OpenSSL::X509::ExtensionFactory.new
    extensions.subject_certificate = ca
    extensions.issuer_certificate = ca
    ca.add_extension(extensions.create_extension('basicConstraints', 'CA:TRUE', true))
    ca.add_extension(extensions.create_extension('keyUsage', 'keyCertSign,cRLSign', true))
    ca.sign(ca_key, OpenSSL::Digest.new('SHA256'))
    @ca_file = File.join(directory, 'oauth-ca.pem')
    File.write(ca_file, ca.to_pem)

    key = OpenSSL::PKey::RSA.new(2048)
    server = certificate(key: key, name: '127.0.0.1', serial: 2)
    server.issuer = ca.subject
    extensions.subject_certificate = server
    extensions.issuer_certificate = ca
    server.add_extension(extensions.create_extension('basicConstraints', 'CA:FALSE', true))
    server.add_extension(extensions.create_extension('keyUsage', 'digitalSignature,keyEncipherment', true))
    server.add_extension(extensions.create_extension('extendedKeyUsage', 'serverAuth'))
    server.add_extension(extensions.create_extension('subjectAltName', 'IP:127.0.0.1'))
    server.sign(ca_key, OpenSSL::Digest.new('SHA256'))
    OpenSSL::SSL::SSLContext.new.tap do |context|
      context.cert = server
      context.key = key
    end
  end

  def certificate(key:, name:, serial:)
    OpenSSL::X509::Certificate.new.tap do |cert|
      cert.version = 2
      cert.serial = serial
      cert.subject = OpenSSL::X509::Name.parse("/CN=#{name}")
      cert.issuer = cert.subject
      cert.public_key = key.public_key
      cert.not_before = Time.now - 60
      cert.not_after = Time.now + 3600
    end
  end

  def serve(context:)
    loop do
      readable = IO.select([@server, @stop_reader]).first
      break if readable.include?(@stop_reader)

      socket = @server.accept
      tls = OpenSSL::SSL::SSLSocket.new(socket, context)
      tls.sync_close = true
      begin
        Timeout.timeout(5) do
          tls.accept
          request = read_request(socket: tls)
          scenario = @mutex.synchronize do
            @requests << request
            @scenario
          end
          status, body = response(request: request, scenario: scenario)
          payload = Legion::JSON.dump(body)
          tls.write("HTTP/1.1 #{status} Fixture\r\nContent-Type: application/json\r\n" \
                    "Content-Length: #{payload.bytesize}\r\nConnection: close\r\n\r\n#{payload}")
        end
      ensure
        tls.close
      end
    end
  end

  def read_request(socket:)
    method, path, = socket.gets("\r\n").split
    raise 'OAuth fixture only accepts POST' unless method == 'POST'

    headers = {}
    loop do
      line = socket.gets("\r\n")
      raise 'Incomplete OAuth request' unless line
      break if line == "\r\n"

      key, value = line.strip.split(':', 2)
      headers[key.downcase] = value.strip
    end
    size = Integer(headers.fetch('content-length'))
    raise 'Oversized OAuth request' unless size.between?(0, 262_144)

    body = socket.read(size)
    parsed = if headers.fetch('content-type').start_with?('application/x-www-form-urlencoded')
               URI.decode_www_form(body).to_h.transform_keys(&:to_sym)
             else
               Legion::JSON.load(body)
             end
    { path: path, body: parsed, headers: headers }
  end

  def response(request:, scenario:)
    case request.fetch(:path)
    when '/api/accounts/deviceauth/usercode'
      [200, { device_auth_id: DEVICE_ID, user_code: USER_CODE, interval: 0.01, expires_in: 60 }]
    when '/api/accounts/deviceauth/token'
      raise 'Device poll lost its grant identity' unless request[:body] == { device_auth_id: DEVICE_ID, user_code: USER_CODE }
      return [403, { error: 'authorization_pending' }] if scenario == :pending
      return [403, { error: 'access_denied', error_description: ERROR_SECRET }] if scenario == :device_denied

      [200, { authorization_code: DEVICE_CODE, code_verifier: VERIFIER }]
    when '/oauth/token'
      return [400, { error: 'invalid_grant', error_description: ERROR_SECRET }] if scenario == :oauth_error
      return [200, { access_token: ERROR_SECRET }] if scenario == :invalid_tokens

      validate_grant(body: request.fetch(:body))
      [200, { access_token: access_token, refresh_token: REFRESH_TOKEN, id_token: id_token,
              token_type: 'Bearer', expires_in: 3600 }]
    else
      raise "Unexpected OAuth fixture endpoint: #{request.fetch(:path)}"
    end
  end

  def validate_grant(body:)
    raise 'Expected authorization code exchange' unless body[:grant_type] == 'authorization_code'
    raise 'Expected OAuth client ID' if body.fetch(:client_id).empty?

    if body[:code] == DEVICE_CODE
      raise 'Invalid device verifier' unless body[:code_verifier] == VERIFIER
      raise 'Invalid device redirect' unless body[:redirect_uri] == 'https://auth.openai.com/deviceauth/callback'
    else
      raise 'Invalid browser authorization code' unless body[:code] == CODE
      raise 'Invalid browser redirect' unless body[:redirect_uri] == 'http://localhost:1455/auth/callback'

      challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(body.fetch(:code_verifier)), padding: false)
      raise 'Browser PKCE verifier did not match displayed challenge' unless @mutex.synchronize { @challenge == challenge }
    end
  end
end
