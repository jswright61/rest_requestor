# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/rest_requestor"

class TestRestRequestor < Minitest::Test
  FakeResponse = Struct.new(:code, :message, :body, :headers) do
    def [](key) = headers[key]
  end

  def setup
    @rr = RestRequestor.new(user_agent: "TestSuite/1.0")
  end

  # Stubs the network, the clock and sleep: each request gets the next of `outcomes` (the
  # last one repeats), an HTTP status code or an exception class to raise. Sleeping
  # advances the clock. Returns the list of verbs sent and the list of pauses.
  def stub_responses(rr, *outcomes, headers: {})
    sent = []
    pauses = []
    clock = [0.0]
    rr.define_singleton_method(:monotonic_now) { clock[0] }
    rr.define_singleton_method(:sleep) do |secs|
      pauses << secs
      clock[0] += secs
    end
    rr.define_singleton_method(:exec_req) do |_uri, verb, *|
      sent << verb
      outcome = outcomes[[sent.size - 1, outcomes.size - 1].min]
      raise outcome, "stubbed #{outcome}" if outcome.is_a?(Class)

      body = (outcome == 200) ? '{"ok":true}' : '{"error":"boom"}'
      @resp = FakeResponse.new(outcome.to_s, "Status #{outcome}", body, {"Content-Type" => "application/json"}.merge(headers))
    end
    [sent, pauses]
  end

  def test_version_defined
    refute_nil RestRequestor::VERSION
  end

  def test_default_options
    assert_equal 300, @rr.options[:retry_time_limit]
    assert_equal 10, @rr.options[:open_timeout]
    assert_equal 30, @rr.options[:read_timeout]
    assert_equal "https://example.com", @rr.options[:proxy_probe_uri]
    assert_equal true, @rr.options[:skip_proxy]
    assert_nil RestRequestor::OPTION_DEFAULTS[:user_agent]
  end

  def test_custom_options_override_defaults
    rr = RestRequestor.new(user_agent: "Test/1.0", retry_time_limit: 60, skip_proxy: false)
    assert_equal 60, rr.options[:retry_time_limit]
    assert_equal false, rr.options[:skip_proxy]
  end

  def test_warns_to_stderr_when_no_user_agent
    _, err = capture_io { RestRequestor.new }
    assert_match(/No user_agent set/, err)
  end

  def test_no_warning_when_user_agent_provided
    _, err = capture_io { RestRequestor.new(user_agent: "MyApp/1.0") }
    assert_empty err
  end

  def test_warns_to_logger_when_no_user_agent
    messages = []
    logger = Object.new
    logger.define_singleton_method(:warn) { |msg| messages << msg }
    capture_io { RestRequestor.new(logger: logger) }
    assert_equal 1, messages.size
    assert_match(/No user_agent set/, messages.first)
  end

  def test_invalid_verb_raises_argument_error
    assert_raises(ArgumentError) { @rr.request("https://example.com", :invalid) }
  end

  def test_head_verb_is_valid
    stub_responses(@rr, 200)
    assert_equal 200, @rr.request("https://example.com", :head)
  end

  def test_retry_delay_is_private
    assert_raises(NoMethodError) { @rr.retry_delay(1) }
  end

  def test_retry_delay_increases_with_retries
    d1 = @rr.send(:retry_delay, 1)
    d3 = @rr.send(:retry_delay, 3)
    assert d3 > d1
  end

  def test_get_retries_500_then_succeeds
    sent, pauses = stub_responses(@rr, 500, 200)
    assert_equal({"ok" => true}, @rr.request("https://example.com/x", :get))
    assert_equal 2, sent.size
    assert_equal 1, pauses.size
  end

  def test_retries_502_and_504_on_idempotent_verbs
    [502, 504].each do |code|
      %i[get put delete].each do |verb|
        rr = RestRequestor.new(user_agent: "TestSuite/1.0")
        sent, _ = stub_responses(rr, code, 200)
        assert_equal({"ok" => true}, rr.request("https://example.com/x", verb))
        assert_equal 2, sent.size, "#{verb} on #{code}"
      end
    end
  end

  def test_503_retries_on_any_verb
    sent, _ = stub_responses(@rr, 503, 200)
    assert_equal({"ok" => true}, @rr.request("https://example.com/x", :post, j_params: {a: 1}))
    assert_equal 2, sent.size
  end

  def test_retries_stop_at_the_time_limit
    sent, pauses = stub_responses(@rr, 500)
    err = assert_raises(RestRequestor::ServerError) { @rr.request("https://example.com/x", :get) }
    assert_operator pauses.sum, :<=, 300
    assert_equal sent.size, pauses.size + 1
    assert_operator sent.size, :>=, 6
    assert_equal sent.size, err.attempts
    assert_in_delta pauses.sum, err.elapsed
    assert_match(/Resp: 500/, err.message)
    assert_match(/Attempts: #{sent.size} in/, err.message)
  end

  def test_503_raises_service_unavailable_at_the_time_limit
    rr = RestRequestor.new(user_agent: "TestSuite/1.0", retry_time_limit: 20)
    _, pauses = stub_responses(rr, 503)
    err = assert_raises(RestRequestor::ServiceUnavailableError) { rr.request("https://example.com/x", :get) }
    assert_operator pauses.sum, :<=, 20
    assert_equal 503, err.status
  end

  def test_zero_time_limit_disables_retries
    rr = RestRequestor.new(user_agent: "TestSuite/1.0", retry_time_limit: 0)
    sent, pauses = stub_responses(rr, 503, 200)
    err = assert_raises(RestRequestor::ServiceUnavailableError) { rr.request("https://example.com/x", :get) }
    assert_equal 1, sent.size
    assert_empty pauses
    assert_equal 1, err.attempts
    refute_match(/Attempts:/, err.message)
  end

  def test_post_and_patch_raise_on_500_without_retrying
    %i[post patch].each do |verb|
      rr = RestRequestor.new(user_agent: "TestSuite/1.0")
      sent, pauses = stub_responses(rr, 500, 200)
      assert_raises(RestRequestor::ServerError) { rr.request("https://example.com/x", verb, j_params: {a: 1}) }
      assert_equal 1, sent.size
      assert_empty pauses
    end
  end

  def test_other_5xx_raises_server_error_without_retrying
    sent, _ = stub_responses(@rr, 501, 200)
    assert_raises(RestRequestor::ServerError) { @rr.request("https://example.com/x", :get) }
    assert_equal 1, sent.size
  end

  def test_4xx_raises_plain_standard_error_without_retrying
    sent, _ = stub_responses(@rr, 400, 200)
    err = assert_raises(RestRequestor::StandardError) { @rr.request("https://example.com/x", :get) }
    refute_kind_of RestRequestor::ServerError, err
    assert_equal 400, err.status
    assert_equal 1, sent.size
  end

  def test_404_and_429_raise_their_own_errors
    stub_responses(@rr, 404)
    assert_raises(RestRequestor::NotFoundError) { @rr.request("https://example.com/x", :get) }
    rr = RestRequestor.new(user_agent: "TestSuite/1.0")
    sent, _ = stub_responses(rr, 429, 200)
    assert_raises(RestRequestor::RateLimitError) { rr.request("https://example.com/x", :get) }
    assert_equal 1, sent.size
  end

  def test_retry_honors_retry_after_header
    _, pauses = stub_responses(@rr, 503, 200, headers: {"Retry-After" => "4"})
    @rr.request("https://example.com/x", :get)
    assert_equal [4], pauses
  end

  def test_retry_after_past_the_limit_raises_at_once
    sent, pauses = stub_responses(@rr, 503, 200, headers: {"Retry-After" => "600"})
    err = assert_raises(RestRequestor::ServiceUnavailableError) { @rr.request("https://example.com/x", :get) }
    assert_equal 1, sent.size
    assert_empty pauses
    assert_equal 600, err.retry_after
  end

  def test_ignores_http_date_retry_after
    _, pauses = stub_responses(@rr, 500, 200, headers: {"Retry-After" => "Wed, 21 Oct 2026 07:28:00 GMT"})
    @rr.request("https://example.com/x", :get)
    assert_equal 1, pauses.size
    assert_operator pauses.first, :>=, 2
  end

  def test_retries_connection_failures_on_any_verb
    [SocketError, Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Net::OpenTimeout].each do |klass|
      rr = RestRequestor.new(user_agent: "TestSuite/1.0")
      sent, _ = stub_responses(rr, klass, 200)
      assert_equal({"ok" => true}, rr.request("https://example.com/x", :post, j_params: {a: 1}))
      assert_equal 2, sent.size, klass.name
    end
  end

  def test_read_timeout_retries_only_idempotent_verbs
    sent, _ = stub_responses(@rr, Net::ReadTimeout, 200)
    assert_equal({"ok" => true}, @rr.request("https://example.com/x", :get))
    assert_equal 2, sent.size

    rr = RestRequestor.new(user_agent: "TestSuite/1.0")
    sent, _ = stub_responses(rr, Net::ReadTimeout, 200)
    err = assert_raises(RestRequestor::ConnectionError) { rr.request("https://example.com/x", :post, j_params: {a: 1}) }
    assert_equal 1, sent.size
    assert_kind_of Net::ReadTimeout, err.cause
  end

  def test_connection_failure_raises_connection_error_at_the_limit
    rr = RestRequestor.new(user_agent: "TestSuite/1.0", retry_time_limit: 30)
    sent, _ = stub_responses(rr, SocketError)
    err = assert_raises(RestRequestor::ConnectionError) { rr.request("https://example.com/x", :get) }
    assert_kind_of SocketError, err.cause
    assert_nil err.status
    assert_equal sent.size, err.attempts
    assert_match(/SocketError: stubbed SocketError/, err.message)
  end

  def test_other_exceptions_propagate_unwrapped
    stub_responses(@rr, OpenSSL::SSL::SSLError)
    assert_raises(OpenSSL::SSL::SSLError) { @rr.request("https://example.com/x", :get) }
  end

  def test_errors_carry_status_and_attempts
    stub_responses(@rr, 502, 502, 200)
    assert_equal({"ok" => true}, @rr.request("https://example.com/x", :get))
    rr = RestRequestor.new(user_agent: "TestSuite/1.0", retry_time_limit: 0)
    stub_responses(rr, 502)
    err = assert_raises(RestRequestor::ServerError) { rr.request("https://example.com/x", :get) }
    assert_equal 502, err.status
    assert_equal "https://example.com/x", err.uri
    assert_equal :get, err.verb
    assert_nil err.retry_after
    assert_equal 1, err.attempts
  end

  def test_server_error_inherits_standard_error
    assert RestRequestor::ServerError < RestRequestor::StandardError
  end

  def test_standard_error_inherits_ruby_standard_error
    assert RestRequestor::StandardError.ancestors.include?(::StandardError)
  end

  def test_rate_limit_error_inherits_standard_error
    assert RestRequestor::RateLimitError.ancestors.include?(RestRequestor::StandardError)
  end

  def test_not_found_error_inherits_standard_error
    assert RestRequestor::NotFoundError.ancestors.include?(RestRequestor::StandardError)
  end

  def test_service_unavailable_error_is_a_server_error
    assert RestRequestor::ServiceUnavailableError < RestRequestor::ServerError
  end

  def test_connection_error_inherits_standard_error
    assert RestRequestor::ConnectionError < RestRequestor::StandardError
  end

  def test_too_many_redirects_error_inherits_ruby_standard_error
    assert RestRequestor::TooManyRedirectsError.ancestors.include?(::StandardError)
    refute RestRequestor::TooManyRedirectsError.ancestors.include?(RestRequestor::StandardError)
  end
end

class TestRestRequestorConfig < Minitest::Test
  def test_parse_sets_user_agent_with_version
    result = RestRequestor::Config.parse("user_agent" => "MyApp")
    assert_equal "MyApp/#{RestRequestor::VERSION}", result[:user_agent]
  end

  def test_parse_sanitizes_special_chars_in_user_agent
    result = RestRequestor::Config.parse("user_agent" => "My App (v2)")
    assert_equal "My_App__v2_/#{RestRequestor::VERSION}", result[:user_agent]
  end

  def test_parse_accepts_symbol_key
    result = RestRequestor::Config.parse(user_agent: "MyApp")
    assert_equal "MyApp/#{RestRequestor::VERSION}", result[:user_agent]
  end

  def test_parse_sets_retry_time_limit
    assert_equal 60.0, RestRequestor::Config.parse("retry_time_limit" => 60)[:retry_time_limit]
  end

  def test_parse_allows_zero_retry_time_limit
    assert_equal 0.0, RestRequestor::Config.parse("retry_time_limit" => 0)[:retry_time_limit]
  end

  def test_parse_ignores_negative_retry_time_limit
    refute RestRequestor::Config.parse("retry_time_limit" => -1).key?(:retry_time_limit)
  end

  def test_parse_sets_open_timeout
    result = RestRequestor::Config.parse("open_timeout" => 5)
    assert_equal 5.0, result[:open_timeout]
  end

  def test_parse_sets_read_timeout
    result = RestRequestor::Config.parse("read_timeout" => 60)
    assert_equal 60.0, result[:read_timeout]
  end

  def test_parse_sets_proxy_probe_uri
    result = RestRequestor::Config.parse("proxy_probe_uri" => "https://myproxy.internal/probe")
    assert_equal "https://myproxy.internal/probe", result[:proxy_probe_uri]
  end

  def test_parse_ignores_blank_proxy_probe_uri
    assert_equal({}, RestRequestor::Config.parse("proxy_probe_uri" => "  "))
  end

  def test_parse_ignores_zero_or_negative_numeric_values
    result = RestRequestor::Config.parse("open_timeout" => -1, "read_timeout" => 0)
    refute result.key?(:open_timeout)
    refute result.key?(:read_timeout)
  end

  def test_parse_accepts_fractional_timeouts
    result = RestRequestor::Config.parse("open_timeout" => 2.5)
    assert_equal 2.5, result[:open_timeout]
  end

  def test_parse_returns_empty_hash_when_no_user_agent
    assert_equal({}, RestRequestor::Config.parse({}))
    assert_equal({}, RestRequestor::Config.parse("other_key" => "value"))
  end

  def test_parse_preserves_allowed_chars
    result = RestRequestor::Config.parse("user_agent" => "My-App_2")
    assert_equal "My-App_2/#{RestRequestor::VERSION}", result[:user_agent]
  end

  def test_load_reads_from_project_config_dir
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "config"))
      File.write(File.join(dir, "config", "rest_requestor_config.yml"), "user_agent: ProjectClient\n")
      result = Dir.chdir(dir) { RestRequestor::Config.load }
      assert_equal "ProjectClient/#{RestRequestor::VERSION}", result[:user_agent]
    end
  end

  def test_load_reads_from_env_var_path
    Dir.mktmpdir do |dir|
      config_path = File.join(dir, "custom_config.yml")
      File.write(config_path, "user_agent: EnvClient\n")
      Dir.mktmpdir do |project_dir|
        orig = ENV["REST_REQUESTOR_CONFIG"]
        ENV["REST_REQUESTOR_CONFIG"] = config_path
        result = Dir.chdir(project_dir) { RestRequestor::Config.load }
        assert_equal "EnvClient/#{RestRequestor::VERSION}", result[:user_agent]
      ensure
        orig ? ENV["REST_REQUESTOR_CONFIG"] = orig : ENV.delete("REST_REQUESTOR_CONFIG")
      end
    end
  end

  def test_project_tier_overrides_env_tier
    Dir.mktmpdir do |dir|
      env_config = File.join(dir, "env_config.yml")
      File.write(env_config, "user_agent: EnvClient\n")

      FileUtils.mkdir_p(File.join(dir, "project", "config"))
      File.write(File.join(dir, "project", "config", "rest_requestor_config.yml"), "user_agent: ProjectClient\n")

      orig = ENV["REST_REQUESTOR_CONFIG"]
      ENV["REST_REQUESTOR_CONFIG"] = env_config
      result = Dir.chdir(File.join(dir, "project")) { RestRequestor::Config.load }
      assert_equal "ProjectClient/#{RestRequestor::VERSION}", result[:user_agent]
    ensure
      orig ? ENV["REST_REQUESTOR_CONFIG"] = orig : ENV.delete("REST_REQUESTOR_CONFIG")
    end
  end

  def test_cascade_merges_settings_across_tiers
    Dir.mktmpdir do |dir|
      # Env tier: sets user_agent and retry_time_limit
      env_config = File.join(dir, "env_config.yml")
      File.write(env_config, "user_agent: BaseApp\nretry_time_limit: 120\n")

      # Project tier: overrides retry_time_limit only; user_agent inherited from env tier
      FileUtils.mkdir_p(File.join(dir, "project", "config"))
      File.write(File.join(dir, "project", "config", "rest_requestor_config.yml"), "retry_time_limit: 30\n")

      orig = ENV["REST_REQUESTOR_CONFIG"]
      ENV["REST_REQUESTOR_CONFIG"] = env_config
      result = Dir.chdir(File.join(dir, "project")) { RestRequestor::Config.load }
      assert_equal "BaseApp/#{RestRequestor::VERSION}", result[:user_agent]
      assert_equal 30.0, result[:retry_time_limit]
    ensure
      orig ? ENV["REST_REQUESTOR_CONFIG"] = orig : ENV.delete("REST_REQUESTOR_CONFIG")
    end
  end

  def test_load_returns_empty_hash_when_no_config_found
    Dir.mktmpdir do |dir|
      orig_xdg = ENV.delete("XDG_CONFIG_HOME")
      orig_env = ENV.delete("REST_REQUESTOR_CONFIG")
      result = Dir.chdir(dir) { RestRequestor::Config.load }
      assert_equal({}, result)
    ensure
      ENV["XDG_CONFIG_HOME"] = orig_xdg if orig_xdg
      ENV["REST_REQUESTOR_CONFIG"] = orig_env if orig_env
    end
  end

  def test_load_skips_malformed_yaml
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "config"))
      File.write(File.join(dir, "config", "rest_requestor_config.yml"), ":: bad: yaml: {{\n")
      result = Dir.chdir(dir) { RestRequestor::Config.load }
      assert_equal({}, result)
    end
  end

  def test_kw_args_override_file_config
    rr = RestRequestor.new(user_agent: "Explicit/1.0")
    assert_equal "Explicit/1.0", rr.options[:user_agent]
  end
end
