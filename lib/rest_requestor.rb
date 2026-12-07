# frozen_string_literal: true

require "net/http"
require "uri"
require "json"
require "openssl"
require_relative "rest_requestor/version"
require_relative "rest_requestor/config"

class RestRequestor
  # Every error for a request carries what a caller needs to decide whether or when to try
  # again: the request's uri and verb, the HTTP status (nil for a connection failure), the
  # response's Retry-After in seconds (if it gave one), how many attempts were made, and
  # how long they took.
  class StandardError < StandardError
    attr_reader :uri, :verb, :status, :retry_after, :attempts, :elapsed

    def initialize(uri, verb, resp, params = {}, msg: nil, attempts: 1, elapsed: nil)
      @uri = uri
      @verb = verb
      @status = resp&.code&.to_i
      @retry_after = RestRequestor.retry_after_seconds(resp)
      @attempts = attempts
      @elapsed = elapsed
      msg ||= "uri: #{uri}, Verb: #{verb}, Resp: #{resp.code} - #{resp.message}, Body: #{self.class.body_text(resp)}, Params: #{params}"
      msg += ", Attempts: #{attempts} in #{elapsed.round(1)}s" if attempts > 1 && elapsed
      super(msg)
    end

    def self.body_text(resp)
      return resp.body.to_s unless resp["Content-Type"]&.include?("text/html")

      (m = resp.body.to_s.match(/<title>(.*)<\/title>/)) ? m[1] : resp.body.to_s[0..20]
    end
  end

  class RateLimitError < StandardError; end
  class NotFoundError < StandardError; end
  # Any 5xx
  class ServerError < StandardError; end
  class ServiceUnavailableError < ServerError; end

  # The request never got a response: DNS failure, connection refused or unreachable, or a
  # timeout. The underlying exception is the error's cause.
  class ConnectionError < StandardError
    def initialize(uri, verb, exception, attempts: 1, elapsed: nil)
      msg = "uri: #{uri}, Verb: #{verb}, #{exception.class}: #{exception.message}"
      super(uri, verb, nil, msg: msg, attempts: attempts, elapsed: elapsed)
    end
  end

  class TooManyRedirectsError < ::StandardError; end

  attr_reader :resp, :elapsed, :options

  # Server errors worth retrying on idempotent verbs: usually transient on the server's side
  RETRYABLE_SERVER_ERRORS = [500, 502, 504].freeze
  # Verbs safe to resend after the server may have acted on the request. POST and PATCH
  # aren't, so after a 500, 502, 504 or read timeout they raise without retrying.
  IDEMPOTENT_VERBS = [:get, :put, :delete, :head].freeze
  # Failures before the request reached the server, so any verb can be resent
  CONNECT_ERRORS = [SocketError, Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH, Net::OpenTimeout].freeze
  # Failures after the request may have reached the server: idempotent verbs only
  SENT_ERRORS = [Net::ReadTimeout, Errno::ECONNRESET, EOFError].freeze

  OPTION_DEFAULTS = {
    retry_time_limit: 300,
    open_timeout: 10,
    read_timeout: 30,
    proxy_address: "127.0.0.1",
    proxy_port: 9090,
    proxy_probe_uri: "https://example.com",
    user_agent: nil,
    skip_proxy: true,
    logger: nil
  }

  FILE_CONFIG = Config.load.freeze

  # Shared across instances; cert store is immutable after setup
  def self.ssl_cert_store
    @ssl_cert_store ||= begin
      store = OpenSSL::X509::Store.new
      store.set_default_paths
      # Prevent failures when CRL distribution points are unreachable
      store.flags = OpenSSL::X509::V_FLAG_PARTIAL_CHAIN
      store
    end
  end

  # A response's Retry-After in seconds, if it gives one (the HTTP-date form is ignored)
  def self.retry_after_seconds(resp)
    value = resp && resp["Retry-After"].to_s.strip
    value.to_i if value&.match?(/\A\d+\z/)
  end

  def initialize(**kw_args)
    @options = OPTION_DEFAULTS.merge(FILE_CONFIG).merge(kw_args)
    warn_no_user_agent if options[:user_agent].to_s.strip.empty?
  end

  # Retries a 503, a 500/502/504 on an idempotent verb, and a connection failure until
  # retry_time_limit seconds have passed, then raises. Whether or when to try again after
  # that is the caller's decision.
  def request(uri, verb, j_params: {}, f_hash: {}, q_params: {}, auth: nil, headers: {}, body: nil)
    unless [:get, :post, :put, :delete, :patch, :head].include?(verb)
      raise ArgumentError, "Verb must be one of :get, :post, :put, :delete, :patch, :head — got #{verb.inspect}"
    end
    uri = add_query_string(uri, q_params) if q_params && !q_params.empty?
    started = monotonic_now
    attempts = 0

    loop do
      attempts += 1
      begin
        exec_req(uri, verb, j_params, f_hash, auth, headers, body)
      rescue *CONNECT_ERRORS, *SENT_ERRORS => e
        next if retryable_exception?(e, verb) && wait_to_retry(attempts, started, nil, e.class)

        raise ConnectionError.new(uri, verb, e, attempts: attempts, elapsed: monotonic_now - started)
      end

      code = resp.code.to_i
      return success_value(verb) if (200...300).cover?(code)
      next if retryable_status?(code, verb) && wait_to_retry(attempts, started, self.class.retry_after_seconds(resp), code)

      raise error_class(code).new(uri, verb, resp, j_params, attempts: attempts, elapsed: monotonic_now - started)
    end
  end

  def resolve_redirects(url, limit = 10)
    uri = URI.parse(url)

    limit.times do
      http = build_http(uri)
      req = Net::HTTP::Head.new(uri.request_uri)
      req["User-Agent"] = options[:user_agent] unless options[:user_agent].to_s.strip.empty?
      response = http.request(req)
      return uri.to_s unless response.is_a?(Net::HTTPRedirection)

      uri = URI.join(uri, response["location"])
    end

    raise TooManyRedirectsError, "Too many redirects resolving #{url}"
  end

  private

  def warn_no_user_agent
    msg = "[RestRequestor] No user_agent set — many APIs require one. " \
          "Pass user_agent: \"YourApp/1.0\" to the initializer or set it in a config file."
    options[:logger]&.warn(msg)
    Kernel.warn(msg)
  end

  def success_value(verb)
    return resp.code.to_i if verb == :head

    if resp["Content-Type"]&.include?("application/json")
      JSON.parse(resp.body)
    elsif resp.code.to_i == 200 && !resp.body.to_s.strip.empty?
      begin
        JSON.parse(resp.body.to_s)
      rescue JSON::ParserError
        200
      end
    else
      resp.code.to_i
    end
  end

  def error_class(code)
    case code
    when 404 then NotFoundError
    when 429 then RateLimitError # retry semantics vary per service, so the caller decides
    when 503 then ServiceUnavailableError
    when 500...600 then ServerError
    else StandardError
    end
  end

  def retryable_status?(code, verb)
    code == 503 || (RETRYABLE_SERVER_ERRORS.include?(code) && IDEMPOTENT_VERBS.include?(verb))
  end

  def retryable_exception?(exception, verb)
    CONNECT_ERRORS.any? { |k| exception.is_a?(k) } || IDEMPOTENT_VERBS.include?(verb)
  end

  # Sleeps before the next attempt and returns true, or returns false if the wait would end
  # past retry_time_limit. Waits for the server's Retry-After when it gives one.
  def wait_to_retry(attempts, started, retry_after, reason)
    waitfor = retry_after || retry_delay(attempts)
    return false if monotonic_now - started + waitfor > options[:retry_time_limit].to_f

    options[:logger]&.info { "#{reason}: retrying (#{attempts}), pausing #{waitfor.round(1)} seconds" }
    sleep waitfor
    true
  end

  def retry_delay(attempts)
    # Seconds by attempt: 1: 2–3, 2: 4–6, 3: 8–12, 4: 16–24, 5: 32–48, 6: 64–96. Within the
    # default 300-second limit that's at most six retries.
    2**attempts + rand(0..(2**attempts / 2.0))
  end

  def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def add_query_string(uri, q_params)
    separator = uri.include?("?") ? "&" : "?"
    uri + separator + URI.encode_www_form(q_params)
  end

  def build_http(uri_obj)
    http = if proxy_alive?
      Net::HTTP.new(uri_obj.host, uri_obj.port, options[:proxy_address], options[:proxy_port])
    else
      Net::HTTP.new(uri_obj.host, uri_obj.port)
    end

    if uri_obj.scheme == "https"
      http.use_ssl = true
      http.verify_mode = OpenSSL::SSL::VERIFY_PEER
      http.cert_store = self.class.ssl_cert_store
      http.min_version = OpenSSL::SSL::TLS1_2_VERSION
    end

    http.open_timeout = options[:open_timeout]
    http.read_timeout = options[:read_timeout]
    http
  end

  def exec_req(uri, verb, j_params, f_hash, auth, headers, body)
    uri_obj = URI(uri)
    http = build_http(uri_obj)

    request_class = case verb
    when :get then Net::HTTP::Get
    when :post then Net::HTTP::Post
    when :put then Net::HTTP::Put
    when :delete then Net::HTTP::Delete
    when :patch then Net::HTTP::Patch
    when :head then Net::HTTP::Head
    end

    request_path = uri_obj.path
    request_path += "?#{uri_obj.query}" if uri_obj.query
    request_path = "/" if request_path.empty?

    req = request_class.new(request_path)
    req["User-Agent"] = options[:user_agent] unless options[:user_agent].to_s.strip.empty?

    headers.each { |key, value| req[key.to_s] = value }

    if !auth.nil?
      if auth.is_a?(String) && !auth.strip.empty?
        req["Authorization"] = auth
      elsif auth.is_a?(Array) && auth.length == 2
        req.basic_auth(*auth)
      elsif auth.is_a?(Hash) && auth.keys.length == 2
        # Assumes two-key {user:, password:} shape; order determines which is which
        req.basic_auth(*auth.values)
      elsif auth.respond_to?(:call)
        auth_header = auth.call
        req["Authorization"] = auth_header if auth_header
      end
    end

    if !j_params.nil? && !j_params.empty?
      req["Content-Type"] = "application/json"
      req.body = j_params.to_json
    elsif !f_hash.nil? && !f_hash.empty?
      req.set_form_data(f_hash)
    elsif !body.nil?
      req.body = body
    end

    r_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @resp = http.request(req)
    r_end = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @elapsed = r_end - r_start

    @resp
  end

  def proxy_alive?(refresh: false)
    remove_instance_variable(:@proxy_alive) if refresh
    return @proxy_alive if defined?(@proxy_alive)

    if options[:skip_proxy] || %w[1 true yes].include?(ENV["REST_REQUESTOR_SKIP_PROXY"].to_s.downcase)
      return @proxy_alive = false
    end

    begin
      uri = URI(options[:proxy_probe_uri])
      http = Net::HTTP.new(uri.host, uri.port, options[:proxy_address], options[:proxy_port])
      http.use_ssl = true
      http.verify_mode = OpenSSL::SSL::VERIFY_PEER
      http.cert_store = self.class.ssl_cert_store
      http.min_version = OpenSSL::SSL::TLS1_2_VERSION
      http.open_timeout = 5
      http.read_timeout = 5
      http.request(Net::HTTP::Head.new("/"))
      @proxy_alive = true
    rescue Net::OpenTimeout, Net::ReadTimeout, Errno::ECONNREFUSED, OpenSSL::SSL::SSLError
      @proxy_alive = false
    end
  end
end
