# frozen_string_literal: true

require "test_helper"

module MCP
  class ConfigurationTest < ActiveSupport::TestCase
    test "initializes with a default no-op exception reporter" do
      config = Configuration.new
      assert_respond_to config, :exception_reporter

      # The default reporter should be callable but do nothing
      exception = StandardError.new("test error")
      server_context = { test: "context" }

      assert_nothing_raised do
        config.exception_reporter.call(exception, server_context)
      end
    end

    test "allows setting a custom exception reporter" do
      config = Configuration.new
      reported_exception = nil
      reported_context = nil

      config.exception_reporter = ->(exception, server_context) do
        reported_exception = exception
        reported_context = server_context
      end

      test_exception = StandardError.new("test error")
      test_context = { foo: "bar" }

      config.exception_reporter.call(test_exception, test_context)

      assert_equal test_exception, reported_exception
      assert_equal test_context, reported_context
    end

    test "initializes with default protocol version" do
      # The unset pin reads as the version the handshake settles on, which is also the only kind of
      # value the writer accepts: reading back a version that cannot be set again would break code
      # that round-trips the setting.
      config = Configuration.new

      assert_equal Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION, config.protocol_version
      refute_predicate config, :protocol_version?
      assert_nothing_raised { Configuration.new(protocol_version: config.protocol_version) }
    end

    test "uses the default protocol version when protocol_version is set to nil" do
      config = Configuration.new(protocol_version: nil)

      assert_equal Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION, config.protocol_version
    end

    test "raises ArgumentError when setting the draft protocol version" do
      exception = assert_raises(ArgumentError) do
        # DRAFT-2025-v3 is the latest draft protocol version:
        # https://github.com/modelcontextprotocol/modelcontextprotocol/blob/14ec41c/schema/draft/schema.ts#L15
        Configuration.new(protocol_version: "DRAFT-2025-v3")
      end

      assert_equal("protocol_version must be 2025-11-25, 2025-06-18, 2025-03-26, or 2024-11-05", exception.message)
    end

    test "raises ArgumentError when protocol_version is not a supported protocol version" do
      config = Configuration.new
      exception = assert_raises(ArgumentError) do
        custom_version = "2025-03-27"
        config.protocol_version = custom_version
      end
      assert_equal("protocol_version must be 2025-11-25, 2025-06-18, 2025-03-26, or 2024-11-05", exception.message)
    end

    test "exposes the SEP-2575 modern protocol versions" do
      assert_equal "2026-07-28", Configuration::LATEST_MODERN_PROTOCOL_VERSION
      assert_equal ["2026-07-28"], Configuration::SUPPORTED_MODERN_PROTOCOL_VERSIONS
      assert Configuration.modern_protocol_version?("2026-07-28")
      refute Configuration.modern_protocol_version?("2025-11-25")
    end

    test "rejects a modern version as the protocol version pin" do
      # The pin scopes the `initialize` handshake; a modern version has no handshake to pin
      # (its version rides every request in `_meta`), so accepting it would configure nothing.
      # The message names that reason instead of listing the accepted values, because this is
      # the error an upgrade from a release that accepted the value lands on.
      exception = assert_raises(ArgumentError) do
        Configuration.new(protocol_version: Configuration::LATEST_MODERN_PROTOCOL_VERSION)
      end

      assert_includes(exception.message, "is a modern protocol version and cannot be pinned here")
      assert_includes(exception.message, "remove the setting")

      config = Configuration.new
      assert_raises(ArgumentError) { config.protocol_version = "2026-07-28" }
    end

    test "raises ArgumentError when protocol_version is not a boolean value" do
      config = Configuration.new
      exception = assert_raises(ArgumentError) do
        config.validate_tool_call_arguments = "true"
      end
      assert_equal("validate_tool_call_arguments must be a boolean", exception.message)
    end

    test "raises ArgumentError when validate_tool_call_results is not a boolean value" do
      config = Configuration.new
      exception = assert_raises(ArgumentError) do
        config.validate_tool_call_results = "true"
      end
      assert_equal("validate_tool_call_results must be a boolean", exception.message)
    end

    test "merges protocol version from other configuration" do
      config1 = Configuration.new(protocol_version: "2025-03-26")
      config2 = Configuration.new(protocol_version: "2025-06-18")
      config3 = Configuration.new

      merged = config1.merge(config2)
      assert_equal "2025-06-18", merged.protocol_version

      merged = config1.merge(config3)
      assert_equal "2025-03-26", merged.protocol_version

      merged = config3.merge(config1)
      assert_equal "2025-03-26", merged.protocol_version
    end

    test "max_tool_call_argument_elements defaults to 25,000 and nil removes the limit" do
      assert_equal 25_000, Configuration.new.max_tool_call_argument_elements
      assert_equal 5, Configuration.new(max_tool_call_argument_elements: 5).max_tool_call_argument_elements
      assert_nil Configuration.new(max_tool_call_argument_elements: nil).max_tool_call_argument_elements
    end

    test "raises ArgumentError when max_tool_call_argument_elements is not a positive Integer or nil" do
      [0, -1, 1.5, "10", true, false].each do |value|
        error = assert_raises(ArgumentError, value.inspect) { Configuration.new(max_tool_call_argument_elements: value) }
        assert_equal "max_tool_call_argument_elements must be a positive Integer or nil", error.message
      end
    end

    test "merge reads an object that is no Configuration through its readers" do
      settings = Struct.new(:validate_tool_call_arguments, :validate_tool_call_results, :protocol_version) do
        def exception_reporter?
          false
        end
        alias_method :around_request?, :exception_reporter?
        alias_method :instrumentation_callback?, :exception_reporter?
        alias_method :max_tool_call_argument_elements?, :exception_reporter?

        def protocol_version?
          !protocol_version.nil?
        end

        def instrument_server_context?
          true
        end
      end

      merged = Configuration.new(validate_tool_call_arguments: true).merge(settings.new(false, true, "2025-06-18"))

      refute merged.validate_tool_call_arguments
      assert merged.validate_tool_call_results
      assert_predicate merged, :instrument_server_context?
      assert_equal "2025-06-18", merged.protocol_version
    end

    test "merge takes a flag from the reader that a subclass of Configuration overrides" do
      subclass = Class.new(Configuration) do
        def validate_tool_call_arguments
          false
        end

        def validate_tool_call_results
          true
        end

        def instrument_server_context?
          true
        end
      end

      merged = Configuration.new.merge(subclass.new)

      refute merged.validate_tool_call_arguments
      assert merged.validate_tool_call_results
      assert_predicate merged, :instrument_server_context?
    end

    test "merge keeps the flags of self whose readers a subclass of Configuration does not override" do
      subclass = Class.new(Configuration) do
        def validate_tool_call_results
          true
        end
      end
      base = Configuration.new(validate_tool_call_arguments: false, instrument_server_context: true)

      merged = base.merge(subclass.new)

      refute merged.validate_tool_call_arguments
      assert merged.validate_tool_call_results
      assert_predicate merged, :instrument_server_context?
      assert base.merge(subclass.new(validate_tool_call_arguments: true)).validate_tool_call_arguments
    end

    test "merge takes an overridden reader over the value its configuration stores and over the flags of self" do
      subclass = Class.new(Configuration) do
        def validate_tool_call_arguments
          true
        end

        def validate_tool_call_results
          false
        end

        def instrument_server_context?
          false
        end
      end
      flags = { validate_tool_call_arguments: false, validate_tool_call_results: true, instrument_server_context: true }
      base = Configuration.new(**flags)

      [subclass.new, subclass.new(**flags)].each do |configuration|
        merged = base.merge(configuration)

        assert merged.validate_tool_call_arguments
        refute merged.validate_tool_call_results
        refute_predicate merged, :instrument_server_context?
      end
    end

    test "merge takes max_tool_call_argument_elements from the other configuration only when it was set there" do
      five = Configuration.new(max_tool_call_argument_elements: 5)
      unlimited = Configuration.new(max_tool_call_argument_elements: nil)
      unset = Configuration.new

      assert_equal 5, unlimited.merge(five).max_tool_call_argument_elements
      assert_nil five.merge(unlimited).max_tool_call_argument_elements
      assert_equal 5, five.merge(unset).max_tool_call_argument_elements
      assert_nil unlimited.merge(unset).max_tool_call_argument_elements
      assert_equal 5, five.merge(unset).merge(unset).max_tool_call_argument_elements
      assert_equal 25_000, unset.merge(unset).max_tool_call_argument_elements
    end

    test "a configuration restored from a dump keeps max_tool_call_argument_elements as it was set or left out" do
      unset = Marshal.load(Marshal.dump(Configuration.new))
      unlimited = Marshal.load(Marshal.dump(Configuration.new(max_tool_call_argument_elements: nil)))
      five = Configuration.new(max_tool_call_argument_elements: 5)

      assert_equal 25_000, unset.max_tool_call_argument_elements
      assert_equal 5, five.merge(unset).max_tool_call_argument_elements
      assert_nil unlimited.max_tool_call_argument_elements
      assert_nil five.merge(unlimited).max_tool_call_argument_elements
    end

    test "defaults validate_tool_call_arguments to true" do
      config = Configuration.new
      assert config.validate_tool_call_arguments
    end

    test "can set validate_tool_call_arguments to false" do
      config = Configuration.new(validate_tool_call_arguments: false)
      refute config.validate_tool_call_arguments
    end

    test "validate_tool_call_arguments? returns false when set" do
      config = Configuration.new(validate_tool_call_arguments: false)
      refute config.validate_tool_call_arguments?
    end

    test "validate_tool_call_arguments? returns true when not set" do
      config = Configuration.new
      assert config.validate_tool_call_arguments?
    end

    test "merge preserves validate_tool_call_arguments from other config" do
      config1 = Configuration.new(validate_tool_call_arguments: false)
      config2 = Configuration.new(validate_tool_call_arguments: true)
      merged = config1.merge(config2)
      assert merged.validate_tool_call_arguments?
    end

    test "merge keeps the flags of self that the other configuration does not set" do
      base = Configuration.new(validate_tool_call_arguments: false, validate_tool_call_results: true, instrument_server_context: true)
      # A configuration given for another reason, as a server is given one for its `around_request`.
      other = Configuration.new(around_request: ->(_data, &request_handler) { request_handler.call })

      merged = base.merge(other)

      refute merged.validate_tool_call_arguments
      refute_predicate merged, :validate_tool_call_arguments?
      assert merged.validate_tool_call_results
      assert_predicate merged, :instrument_server_context?
      assert_predicate merged, :around_request?
    end

    test "the constructor refuses nil for a flag, and a flag that is not given reads as its default" do
      [:validate_tool_call_arguments, :validate_tool_call_results, :instrument_server_context].each do |flag|
        assert_raises(ArgumentError) { Configuration.new(flag => nil) }
      end

      config = Configuration.new
      assert(config.validate_tool_call_arguments)
      refute(config.validate_tool_call_results)
      refute_predicate(config, :instrument_server_context?)
    end

    test "a flag that is not given is read and merged without a warning" do
      original_verbose = $VERBOSE
      $VERBOSE = true

      assert_silent do
        config = Configuration.new.merge(Configuration.new)
        config.validate_tool_call_arguments?
        config.validate_tool_call_results?
        config.instrument_server_context?
      end
    ensure
      $VERBOSE = original_verbose
    end

    test "a server given a configuration keeps the flags of the global configuration that it does not set" do
      original = MCP.instance_variable_get(:@configuration)
      MCP.instance_variable_set(:@configuration, Configuration.new(validate_tool_call_arguments: false))

      server = Server.new(name: "test_server", configuration: Configuration.new(around_request: ->(_data, &handler) { handler.call }))

      refute(server.configuration.validate_tool_call_arguments)
    ensure
      MCP.instance_variable_set(:@configuration, original)
    end

    test "merge takes a flag the other configuration sets to its default value" do
      base = Configuration.new(validate_tool_call_arguments: false, validate_tool_call_results: true, instrument_server_context: true)
      other = Configuration.new(validate_tool_call_arguments: true, validate_tool_call_results: false, instrument_server_context: false)
      assigned = Configuration.new
      assigned.validate_tool_call_arguments = true
      assigned.validate_tool_call_results = false
      assigned.instrument_server_context = false

      [other, assigned].each do |configuration|
        merged = base.merge(configuration)

        assert merged.validate_tool_call_arguments
        refute merged.validate_tool_call_results
        refute_predicate merged, :instrument_server_context?
      end
    end

    test "merge preserves validate_tool_call_arguments from self when other not set" do
      config1 = Configuration.new(validate_tool_call_arguments: false)
      config2 = Configuration.new
      merged = config2.merge(config1)
      refute merged.validate_tool_call_arguments
    end

    test "defaults instrument_server_context to false" do
      config = Configuration.new

      refute_predicate config, :instrument_server_context?
    end

    test "accepts instrument_server_context in the constructor" do
      config = Configuration.new(instrument_server_context: true)

      assert_predicate config, :instrument_server_context?
    end

    test "raises ArgumentError when instrument_server_context is not a boolean value" do
      config = Configuration.new

      exception = assert_raises(ArgumentError) do
        config.instrument_server_context = "true"
      end
      assert_equal("instrument_server_context must be a boolean", exception.message)
    end

    test "merge carries instrument_server_context from the other configuration" do
      base = Configuration.new(instrument_server_context: true)
      other = Configuration.new(instrument_server_context: false)

      refute_predicate base.merge(other), :instrument_server_context?
      assert_predicate other.merge(base), :instrument_server_context?
    end

    test "defaults validate_tool_call_results to false" do
      config = Configuration.new
      refute config.validate_tool_call_results
    end

    test "can set validate_tool_call_results to true" do
      config = Configuration.new(validate_tool_call_results: true)
      assert config.validate_tool_call_results
    end

    test "validate_tool_call_results? returns false when not set" do
      config = Configuration.new
      refute config.validate_tool_call_results?
    end

    test "validate_tool_call_results? returns true when set" do
      config = Configuration.new(validate_tool_call_results: true)
      assert config.validate_tool_call_results?
    end

    test "merge preserves validate_tool_call_results from other config" do
      config1 = Configuration.new(validate_tool_call_results: true)
      config2 = Configuration.new(validate_tool_call_results: false)
      merged = config1.merge(config2)
      refute merged.validate_tool_call_results?
    end

    test "merge preserves validate_tool_call_results from self when other set" do
      config1 = Configuration.new(validate_tool_call_results: true)
      config2 = Configuration.new
      merged = config2.merge(config1)
      assert merged.validate_tool_call_results
    end

    test "initializes with a default pass-through around_request" do
      config = Configuration.new
      called = false
      config.around_request.call({}) { called = true }
      assert called
    end

    test "allows setting a custom around_request" do
      config = Configuration.new
      call_log = []
      config.around_request = ->(_data, &request_handler) {
        call_log << :before
        request_handler.call
        call_log << :after
      }

      config.around_request.call({}) { call_log << :execute }
      assert_equal([:before, :execute, :after], call_log)
    end

    test "around_request? returns false by default" do
      config = Configuration.new
      refute config.around_request?
    end

    test "around_request? returns true when set" do
      config = Configuration.new
      config.around_request = ->(_data, &request_handler) { request_handler.call }
      assert config.around_request?
    end

    test "merge preserves around_request from other config" do
      custom = ->(_data, &request_handler) { request_handler.call }
      config1 = Configuration.new
      config2 = Configuration.new(around_request: custom)
      merged = config1.merge(config2)
      assert_equal custom, merged.around_request
    end

    test "merge preserves around_request from self when other not set" do
      custom = ->(_data, &request_handler) { request_handler.call }
      config1 = Configuration.new(around_request: custom)
      config2 = Configuration.new
      merged = config1.merge(config2)
      assert_equal custom, merged.around_request
    end

    test "raises ArgumentError when protocol_version is not a supported value" do
      exception = assert_raises(ArgumentError) do
        Configuration.new(protocol_version: "1999-12-31")
      end
      assert_match(/\Aprotocol_version must be/, exception.message)
    end

    test "raises ArgumentError when validate_tool_call_arguments is not a boolean" do
      exception = assert_raises(ArgumentError) do
        Configuration.new(validate_tool_call_arguments: "true")
      end
      assert_equal("validate_tool_call_arguments must be a boolean", exception.message)
    end

    test "raises ArgumentError when validate_tool_call_results is not a boolean" do
      exception = assert_raises(ArgumentError) do
        Configuration.new(validate_tool_call_results: "true")
      end
      assert_equal("validate_tool_call_results must be a boolean", exception.message)
    end
  end
end
