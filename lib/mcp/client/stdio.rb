# frozen_string_literal: true

require "io/wait"
require "json"
require "open3"
require "securerandom"
require "timeout"
require_relative "../../json_rpc_handler"
require_relative "../configuration"
require_relative "../duration"
require_relative "../methods"
require_relative "../protocol_deprecations"
require_relative "../version"
require_relative "modern_envelope"

module MCP
  class Client
    class Stdio
      # Seconds to wait for the server process to exit before sending SIGTERM.
      # Matches the Python and TypeScript SDKs' shutdown timeout:
      # https://github.com/modelcontextprotocol/python-sdk/blob/v1.26.0/src/mcp/client/stdio/__init__.py#L48
      # https://github.com/modelcontextprotocol/typescript-sdk/blob/v1.27.1/src/client/stdio.ts#L221
      CLOSE_TIMEOUT = 2
      STDERR_READ_SIZE = 4096
      STDOUT_READ_SIZE = 8192

      # Default upper bound on a single newline-delimited frame read from the
      # server's stdout. CRuby's `IO#gets` without a limit accumulates bytes until a
      # newline arrives, so a spawned server that never emits one can grow a single
      # String until the host process is OOM-killed. 4 MiB is large enough for any
      # realistic JSON-RPC frame, including base64-embedded images.
      MAX_LINE_BYTES = 4 * 1024 * 1024

      # Seconds the `server/discover` probe may wait when no `read_timeout` was configured.
      # A compliant legacy server answers the probe with `-32601` immediately, but a non-compliant one
      # that silently drops unknown methods would otherwise block `connect(mode: :auto)` forever.
      # Matches the C# SDK's `DiscoverProbeTimeout` default.
      DEFAULT_DISCOVER_PROBE_TIMEOUT = 5

      # Inherited Windows environment, including RubyGems paths.
      WINDOWS_INHERITED_ENV_VARS = %w[
        APPDATA HOMEDRIVE HOMEPATH LOCALAPPDATA PATH PATHEXT PROCESSOR_ARCHITECTURE
        SYSTEMDRIVE SYSTEMROOT TEMP USERNAME USERPROFILE GEM_HOME GEM_PATH
      ].freeze

      LOCALE_ENV_VARS = %w[LANG LC_ALL LC_CTYPE].freeze
      private_constant :LOCALE_ENV_VARS

      # Inherited Unix environment, including RubyGems paths.
      UNIX_INHERITED_ENV_VARS = [*%w[HOME LOGNAME PATH SHELL TERM USER GEM_HOME GEM_PATH], *LOCALE_ENV_VARS].freeze

      DEFAULT_INHERITED_ENV_VARS = Gem.win_platform? ? WINDOWS_INHERITED_ENV_VARS : UNIX_INHERITED_ENV_VARS

      # A request awaiting its response. Whichever thread reads the frame that answers it fills in `response`;
      # `error` is set instead when no response can be told apart any more.
      PendingRequest = Struct.new(:id, :method, :params, :response, :error) do
        def settled?
          !response.nil? || !error.nil?
        end

        def fail_with(message, original_error: nil)
          self.error = RequestHandlerError.new(
            message,
            { method: method, params: params },
            error_type: :internal_error,
            original_error: original_error,
          )
        end
      end
      private_constant :PendingRequest

      attr_reader :command, :args, :env, :server_info

      def initialize(command:, args: [], env: nil, inherit_env: false, read_timeout: nil, max_line_bytes: MAX_LINE_BYTES)
        unless max_line_bytes.is_a?(Integer) && max_line_bytes > 0
          raise ArgumentError, "max_line_bytes must be a positive Integer"
        end

        unless read_timeout.nil? || Duration.positive_finite?(read_timeout)
          raise ArgumentError, "read_timeout must be a positive finite number or nil"
        end

        @command = command
        @args = args
        @env = env
        @inherit_env = inherit_env
        @read_timeout = read_timeout
        @max_line_bytes = max_line_bytes
        @stdin = nil
        @stdout = nil
        @stderr = nil
        @wait_thread = nil
        @stderr_thread = nil
        @started = false
        @initialized = false
        @server_info = nil
        @modern_protocol_version = nil
        @modern_client_info = nil
        @modern_capabilities = nil
        # Serializes writes to `@stdin` so a request line and a notification line emitted from
        # different threads (e.g. cancellation) cannot interleave on the wire.
        @write_mutex = Mutex.new
        # Several requests can await a response at once: a cancelled one keeps its thread until the server answers it,
        # which a server that honors the cancellation never does. One thread at a time reads `@stdout` and hands each
        # response to the request it answers, so no thread takes a frame that belongs to another.
        @read_mutex = Mutex.new
        @read_condition = ConditionVariable.new
        @reading = false
        @stdout_ended = false
        @stdin_ended = false
        @pending_requests = {}.compare_by_identity
      end

      # The default `inspect` would print the `env:` given to the server process, which is where its API keys usually go,
      # and the arguments, which can hold one as well. It shows the command, the number of arguments and the names
      # of the variables only.
      def inspect
        "#<#{self.class.name} command=#{@command.inspect} args=#{Array(@args).size} env=#{(@env || {}).keys.inspect} " \
          "started=#{@started}>"
      end

      # Performs the MCP `initialize` handshake: sends an `initialize` request
      # followed by the required `notifications/initialized` notification. The
      # server's `InitializeResult` (protocol version, capabilities, server
      # info, instructions) is cached on the transport and returned.
      #
      # Idempotent: a second call returns the cached `InitializeResult` without
      # contacting the server. After `close`, state is cleared and `connect`
      # will handshake again. Spawns the subprocess via `start` if it has not
      # been started yet.
      #
      # @param client_info [Hash, nil] `{ name:, version: }` identifying the client.
      #   Defaults to `{ name: "mcp-ruby-client", version: MCP::VERSION }`.
      # @param protocol_version [String, nil] Protocol version to offer on the legacy handshake.
      #   Defaults to `MCP::Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION`; a modern version
      #   raises `ArgumentError` here (modern versions are selected via `mode: :modern`/`:auto`).
      # @param capabilities [Hash] Capabilities advertised by the client. Defaults to `{}`.
      # @return [Hash] The server's `InitializeResult`.
      # @raise [RequestHandlerError] If the server responds with a JSON-RPC error,
      #   a malformed result, or an unsupported protocol version.
      # @param mode [Symbol] Lifecycle selection (SEP-2575): `:legacy` (default) performs
      #   the handshake below, `:modern` skips it and probes `server/discover`,
      #   and `:auto` probes `server/discover` first, falling back to the legacy handshake
      #   when the server does not serve a mutually supported modern version.
      # https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle#initialization
      def connect(client_info: nil, protocol_version: nil, capabilities: {}, mode: :legacy)
        return @server_info if connected?

        handshake = handshake_for(mode, protocol_version)
        start unless @started
        client_info ||= { name: "mcp-ruby-client", version: MCP::VERSION }

        handshake.call(client_info: client_info, protocol_version: protocol_version, capabilities: capabilities)
      end

      # Whether the transport operates in the stateless modern lifecycle (SEP-2575):
      # no handshake was performed and every request carries the `_meta` envelope.
      def modern?
        !@modern_client_info.nil?
      end

      # The protocol version in use on this connection, independent of its era:
      # negotiated by `initialize` (legacy) or adopted via `server/discover` (modern).
      # Returns `nil` before `connect` and after `close`.
      def protocol_version
        @modern_protocol_version || (@server_info && @server_info["protocolVersion"])
      end

      # Returns true once `connect` has completed the handshake or adopted the modern lifecycle.
      # Returns false before the handshake and after `close`.
      def connected?
        @initialized || modern?
      end

      # Transports may yield once the request line has been written to `@stdin`.
      # `MCP::Client#dispatch_with_cancellation` uses this signal to ensure a `notifications/cancelled`
      # write does not race ahead of the request write on the wire. The yield happens inside `@write_mutex`,
      # so any subsequent `send_notification` write waits for the mutex and is guaranteed to land after the request.
      def send_request(request:, &on_sent)
        method = request[:method] || request["method"]
        if method == MCP::Methods::SERVER_DISCOVER
          # `server/discover` (SEP-2575) is sessionless capability discovery that
          # works before (or instead of) `connect`.
          start unless @started
        elsif !connected?
          raise "MCP::Client#connect must be called before sending requests."
        end

        exchange(stamp_modern(request), &on_sent)
      end

      # Sends a JSON-RPC notification (no response expected). Used by `Client#cancel` to deliver
      # `notifications/cancelled` for an in-flight request.
      def send_notification(notification:)
        start unless @started
        connect unless connected?

        @write_mutex.synchronize { write_message(notification) }
        nil
      end

      def start
        raise "MCP::Client::Stdio already started" if @started

        spawn_env = inherited_env_vars.to_h { |key| [key, ENV[key]] }.compact.merge(@env || {})
        @stdin, @stdout, @stderr, @wait_thread = Open3.popen3(spawn_env, @command, *@args, unsetenv_others: !@inherit_env)
        @stdout.set_encoding("UTF-8")
        @read_buffer = String.new(encoding: Encoding::BINARY)
        @stdout_ended = false
        @stdin_ended = false
        @stdin.set_encoding("UTF-8")

        # Drain stderr in the background to prevent the pipe buffer from filling up,
        # which would cause the server process to block and deadlock.
        @stderr_thread = Thread.new do
          loop do
            @stderr.readpartial(STDERR_READ_SIZE)
          end
        rescue IOError
          nil
        end

        @started = true
      rescue Errno::ENOENT, Errno::EACCES, Errno::ENOEXEC => e
        raise RequestHandlerError.new(
          "Failed to spawn server process: #{e.message}",
          {},
          error_type: :internal_error,
          original_error: e,
        )
      end

      # Whether the server was started and will send nothing more: its process has ended, or a read has met the end of
      # its output while the process lives on. Neither comes back: only `close` and then `connect` starts another.
      #
      # @api private
      def server_output_ended?
        @started && (@stdout_ended || !@wait_thread.alive?)
      end

      # @api private
      def server_input_ended?
        @started && @stdin_ended
      end

      def close
        return unless @started

        # Before the streams close, so that no waiting request takes over reading from a closed one.
        fail_pending_requests("Transport closed while waiting for server response")
        @stdin.close
        @stdout.close
        @read_buffer.clear
        @stderr.close

        begin
          Timeout.timeout(CLOSE_TIMEOUT) { @wait_thread.value }
        rescue Timeout::Error
          begin
            Process.kill("TERM", @wait_thread.pid)
            Timeout.timeout(CLOSE_TIMEOUT) { @wait_thread.value }
          rescue Timeout::Error
            begin
              Process.kill("KILL", @wait_thread.pid)
            rescue Errno::ESRCH
              nil
            end
          rescue Errno::ESRCH
            nil
          end
        end

        @stderr_thread.join(CLOSE_TIMEOUT)
        @started = false
        @initialized = false
        @server_info = nil
        leave_modern_mode
      end

      private

      def handshake_for(mode, protocol_version)
        case mode
        when :legacy
          MCP::Configuration.reject_modern_handshake_version!(protocol_version)
          method(:connect_legacy)
        when :modern
          if protocol_version && !MCP::Configuration.modern_protocol_version?(protocol_version)
            raise ArgumentError, "protocol_version #{protocol_version.inspect} is not a supported modern protocol version"
          end
          method(:connect_modern)
        when :auto
          method(:connect_auto)
        else
          raise ArgumentError, "mode must be :legacy, :modern, or :auto"
        end
      end

      def connect_legacy(client_info:, protocol_version:, capabilities:)
        protocol_version ||= MCP::Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION

        init_request = {
          jsonrpc: JsonRpcHandler::Version::V2_0,
          id: SecureRandom.uuid,
          method: MCP::Methods::INITIALIZE,
          params: {
            protocolVersion: protocol_version,
            capabilities: capabilities,
            clientInfo: client_info,
          },
        }

        response = exchange(init_request)

        if response.key?("error")
          error = response["error"]
          message = error.is_a?(Hash) ? error["message"] : "malformed JSON-RPC error object"
          raise RequestHandlerError.new(
            "Server initialization failed: #{message}",
            { method: MCP::Methods::INITIALIZE },
            error_type: :internal_error,
          )
        end

        unless response["result"].is_a?(Hash)
          raise RequestHandlerError.new(
            "Server initialization failed: missing result in response",
            { method: MCP::Methods::INITIALIZE },
            error_type: :internal_error,
          )
        end

        @server_info = response["result"]

        negotiated_protocol_version = @server_info["protocolVersion"]
        unless MCP::Configuration::SUPPORTED_HANDSHAKE_PROTOCOL_VERSIONS.include?(negotiated_protocol_version)
          # Per spec, if the client does not support the server's returned protocol version,
          # the client SHOULD disconnect. A modern version is rejected along with unknown ones:
          # the handshake settles on a legacy version by definition, and the TypeScript and Python clients refuse
          # a modern counter-offer the same way. Roll back the cached `InitializeResult` before raising
          # so a retry starts without a stale `server_info`.
          # https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle#version-negotiation
          @server_info = nil
          raise RequestHandlerError.new(
            "Server initialization failed: unsupported protocol version #{negotiated_protocol_version.inspect}",
            { method: MCP::Methods::INITIALIZE },
            error_type: :internal_error,
          )
        end

        begin
          notification = {
            jsonrpc: JsonRpcHandler::Version::V2_0,
            method: MCP::Methods::NOTIFICATIONS_INITIALIZED,
          }
          write_message(notification)
        rescue StandardError
          @server_info = nil
          raise
        end

        @initialized = true
        @server_info
      end

      # Enters the modern lifecycle by probing `server/discover` at the requested (or latest) modern version.
      # No `initialize` or `notifications/initialized` is sent; the probe response becomes `server_info`.
      def connect_modern(client_info:, protocol_version:, capabilities:)
        version = protocol_version || MCP::Configuration::LATEST_MODERN_PROTOCOL_VERSION

        @modern_protocol_version = version
        @modern_client_info = client_info
        @modern_capabilities = capabilities || {}

        begin
          result = with_probe_read_timeout { probe_discover }
        rescue StandardError
          leave_modern_mode
          # Nothing can be sent to a server that ended during the probe, so the next handshake has to start another one.
          close if @started && server_ended?
          raise
        end

        supported = result["supportedVersions"]
        unless supported.is_a?(Array) && supported.include?(version)
          leave_modern_mode
          raise RequestHandlerError.new(
            "Server discovery failed: no mutually supported modern protocol version " \
              "(server supports #{supported.inspect})",
            { method: MCP::Methods::SERVER_DISCOVER },
            error_type: :internal_error,
          )
        end

        # SEP-2577 deprecates roots and sampling at 2026-07-28, the revision every modern connection speaks,
        # so the warning lives here now that the handshake cannot land on one.
        MCP::ProtocolDeprecations.warn_for_client_capabilities(capabilities, protocol_version: version, uplevel: 1)

        @server_info = result
        @server_info
      end

      # Probes `server/discover` and adopts the modern lifecycle when the server serves
      # a mutually supported modern version; otherwise falls back to the legacy handshake.
      # The fallback intentionally covers a successful discovery without a mutual modern
      # version as well: during the 2026-07-28 rollout a server may answer discovery while
      # only serving legacy versions.
      def connect_auto(client_info:, protocol_version:, capabilities:)
        modern_pin = protocol_version if protocol_version && MCP::Configuration.modern_protocol_version?(protocol_version)
        connect_modern(client_info: client_info, protocol_version: modern_pin, capabilities: capabilities)
      rescue RequestHandlerError
        # An explicitly requested modern version is never downgraded by the fallback: the legacy handshake cannot negotiate it,
        # so the probe's failure is the real answer and propagates.
        raise if modern_pin

        # A legacy server may end when its first message is not `initialize`, as those of the Rust SDK before 3.0 do,
        # and the spec asks the client to restart a server that exited.
        # https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio
        start unless @started
        connect_legacy(client_info: client_info, protocol_version: protocol_version, capabilities: capabilities)
      end

      def leave_modern_mode
        @modern_protocol_version = nil
        @modern_client_info = nil
        @modern_capabilities = nil
      end

      # Bounds the probe read when the caller configured no `read_timeout`, and only for the probe:
      # regular requests keep the unbounded default so long-running tools are unaffected.
      # The timeout surfaces as a `RequestHandlerError`, which `connect_auto` treats as legacy evidence
      # and falls back on.
      def with_probe_read_timeout
        return yield if @read_timeout

        @read_timeout = DEFAULT_DISCOVER_PROBE_TIMEOUT
        begin
          yield
        ensure
          @read_timeout = nil
        end
      end

      def probe_discover
        request = {
          jsonrpc: JsonRpcHandler::Version::V2_0,
          id: SecureRandom.uuid,
          method: MCP::Methods::SERVER_DISCOVER,
        }

        response = exchange(stamp_modern(request))

        if response.key?("error")
          error = response["error"]
          message = error.is_a?(Hash) ? error["message"] : "malformed JSON-RPC error object"
          raise RequestHandlerError.new(
            "Server discovery failed: #{message}",
            { method: MCP::Methods::SERVER_DISCOVER },
            error_type: :internal_error,
          )
        end

        result = response["result"]
        unless result.is_a?(Hash)
          raise RequestHandlerError.new(
            "Server discovery failed: missing result in response",
            { method: MCP::Methods::SERVER_DISCOVER },
            error_type: :internal_error,
          )
        end

        result
      end

      # Modern requests (never notifications, whose `_meta` has no envelope) carry the SEP-2575 triple.
      def stamp_modern(request)
        return request unless modern? && (request[:id] || request["id"])

        ModernEnvelope.stamp(
          request,
          protocol_version: @modern_protocol_version,
          client_info: @modern_client_info,
          capabilities: @modern_capabilities,
        )
      end

      def write_message(message)
        ensure_running!
        json = JSON.generate(message)
        @stdin.puts(json)
        @stdin.flush
      rescue JSON::GeneratorError => e
        # As in `MCP::Client::HTTP`: a value a server sent goes back to it, and JSON cannot write every value it parsed.
        raise RequestHandlerError.new(
          "The #{message[:method] || message["method"]} message cannot be written as JSON",
          {},
          error_type: :internal_error,
          original_error: e,
        )
      rescue IOError, Errno::EPIPE => e
        @stdin_ended = true if e.is_a?(Errno::EPIPE)
        raise RequestHandlerError.new(
          "Failed to write to server process",
          {},
          error_type: :internal_error,
          original_error: e,
        )
      end

      # Writes a request and returns its response. The request is registered before it is written,
      # because another thread may be the one that reads the response.
      def exchange(request)
        pending = PendingRequest.new(
          request[:id] || request["id"],
          request[:method] || request["method"],
          request[:params] || request["params"],
        )
        @read_mutex.synchronize { @pending_requests[pending] = true }

        @write_mutex.synchronize do
          write_message(request)
          yield if block_given?
        end
        read_response(pending)
      ensure
        @read_mutex.synchronize { @pending_requests.delete(pending) }
      end

      def read_response(pending)
        deadline = @read_timeout && Process.clock_gettime(Process::CLOCK_MONOTONIC) + @read_timeout
        reading = false
        begin
          reading = await_read_turn(pending, deadline)
          read_frame(pending.method, pending.params, deadline) until pending.settled?
        ensure
          end_read_turn if reading
        end

        raise pending.error if pending.error

        # Nothing else will answer the awaited request, so a response that is not JSON-RPC 2.0 fails it
        # instead of being skipped: without a `read_timeout`, skipping would wait forever.
        unless JsonRpcHandler.valid_version?(pending.response["jsonrpc"])
          raise_invalid_response!(pending.method, pending.params)
        end

        pending.response
      end

      def inherited_env_vars
        return DEFAULT_INHERITED_ENV_VARS if LOCALE_ENV_VARS.none? { |name| @env&.key?(name) }

        DEFAULT_INHERITED_ENV_VARS - LOCALE_ENV_VARS
      end

      # Waits until no other thread reads `@stdout`, and returns true once the caller is the one that does.
      # Returns nil when the thread that was reading settled the request first.
      def await_read_turn(pending, deadline)
        @read_mutex.synchronize do
          while @reading && !pending.settled?
            remaining = deadline && deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            raise_read_timeout!(pending.method, pending.params) if remaining && !remaining.positive?

            @read_condition.wait(@read_mutex, remaining)
          end

          @reading = true unless pending.settled?
        end
      end

      def end_read_turn
        @read_mutex.synchronize do
          @reading = false
          @read_condition.broadcast
        end
      end

      # Reads one frame and answers it, hands it to the request it answers, or skips it.
      def read_frame(method, params, deadline)
        ensure_running!
        line = read_line(method, params, deadline)
        raise_connection_error!(method, params) if line.nil?

        parsed = JSON.parse(strip_frame(line))

        # A frame carrying `method` is a request or notification, never the awaited response,
        # whatever its id says: JSON-RPC id spaces are per sender, so a server-chosen ping id
        # may legitimately collide with the awaited one. Pings are answered;
        # other server-to-client requests over stdio stay unsupported as documented and are refused,
        # so that the server does not wait for an answer; notifications carry no id.
        if parsed.is_a?(Hash) && parsed.key?("method")
          # A JSON-RPC id is a String or a Number, and `jsonrpc` is "2.0"; the reference SDKs reject
          # other shapes at schema validation, so a request carrying one is skipped rather than echoed back.
          if answerable_ping?(parsed)
            answer_ping(parsed)
          elsif answerable_request?(parsed)
            refuse_server_request(parsed)
          end
          return
        end

        # A JSON-RPC message is an object; skip a non-object frame (array or scalar)
        # the same way as a frame without an id.
        return unless parsed.is_a?(Hash) && parsed.key?("id")

        @read_mutex.synchronize do
          pending = @pending_requests.each_key.find { |request| !request.settled? && request.id == parsed["id"] }
          next unless pending

          pending.response = parsed
          @read_condition.broadcast
        end
      rescue JSON::ParserError => e
        # The frame could have answered any of the requests, so none of them can keep waiting for it.
        fail_pending_requests("Failed to parse server response", original_error: e)
      end

      # Wakes no thread itself: the one that reads stops next, and `end_read_turn` wakes the others.
      def fail_pending_requests(message, original_error: nil)
        @read_mutex.synchronize do
          @pending_requests.each_key do |pending|
            pending.fail_with(message, original_error: original_error) unless pending.settled?
          end
        end
      end

      # The ping receiver "MUST respond promptly with an empty response". Answered inline from
      # the read loop, so a keepalive cannot stall unanswered while a response is awaited;
      # between requests nothing reads stdout, and a queued ping is answered on the next read.
      def answer_ping(parsed)
        @write_mutex.synchronize do
          write_message({ jsonrpc: JsonRpcHandler::Version::V2_0, id: parsed["id"], result: {} })
        end
      rescue RequestHandlerError
        # Best effort: a pong cannot be delivered over a broken stdin, and the failure must not
        # surface as an error of the unrelated request whose response the loop is reading.
      end

      def answerable_ping?(parsed)
        parsed["method"] == MCP::Methods::PING && answerable_request?(parsed)
      end

      def answerable_request?(parsed)
        json_rpc_id?(parsed["id"]) && JsonRpcHandler.valid_version?(parsed["jsonrpc"])
      end

      def refuse_server_request(parsed)
        error = { code: JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND, message: "Method not found" }
        @write_mutex.synchronize do
          write_message({ jsonrpc: JsonRpcHandler::Version::V2_0, id: parsed["id"], error: error })
        end
      rescue RequestHandlerError
        # Best effort, as for a pong.
      end

      # An id the pong could not write back is skipped too: a String that is not valid UTF-8,
      # a number such as `1e400`, which the parser reads as an infinite Float that JSON cannot represent,
      # or an integer too large to write back at a reasonable cost.
      def json_rpc_id?(id)
        return !JsonRpcHandler.oversized_integer_id?(id) if id.is_a?(Integer)

        (id.is_a?(String) && id.valid_encoding?) || (id.is_a?(Float) && id.finite?)
      end

      def ensure_running!
        return if @wait_thread.alive?

        raise RequestHandlerError.new(
          "Server process has exited",
          {},
          error_type: :internal_error,
        )
      end

      # The end of `@stdout` counts as well, because it can be seen before the process has been reaped.
      def server_ended?
        !@wait_thread.alive? || (@stdout.wait_readable(0) && @stdout.eof?)
      end

      def remaining_read_time(method, params, deadline)
        return unless deadline

        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return remaining if remaining.positive?

        raise_read_timeout!(method, params)
      end

      def raise_read_timeout!(method, params)
        raise RequestHandlerError.new(
          "Timed out waiting for server response",
          { method: method, params: params },
          error_type: :internal_error,
        )
      end

      # Reads one newline-delimited frame from the server's stdout, bounded by `@max_line_bytes`.
      # Returns the line (including its trailing newline) or `nil` at EOF. Raises when the limit
      # is reached before a newline arrives, which signals a server streaming an unbounded frame.
      # A short final frame without a trailing newline (EOF) is still returned, since its length
      # stays under the limit.
      def read_line(method, params, deadline)
        # Keep both read-ahead and an unfinished frame across calls. After a timeout, the next
        # request can finish and skip the late response instead of parsing its suffix as JSON.
        offset = 0
        loop do
          remaining = remaining_read_time(method, params, deadline)
          newline = @read_buffer.index("\n", offset)
          return @read_buffer.slice!(0, newline + 1) if newline

          offset = @read_buffer.bytesize
          break if offset >= @max_line_bytes

          # Wait, then read what is there, instead of `read_nonblock`: on Windows before Ruby 3.2 a pipe
          # has no non-blocking mode and `read_nonblock` raises `Errno::EBADF`.
          next if remaining && !@stdout.wait_readable(remaining)

          begin
            @read_buffer << @stdout.readpartial([STDOUT_READ_SIZE, @max_line_bytes - offset].min)
          rescue EOFError
            @stdout_ended = true
            return offset.zero? ? nil : @read_buffer.slice!(0, offset)
          end
        end

        # The over-limit frame leaves leftover bytes in the pipe, so the stream is desynced and
        # cannot be resumed. Close before raising so a later `send_request` fails cleanly instead
        # of parsing a truncated frame.
        begin
          close
        rescue StandardError
          nil
        end

        raise RequestHandlerError.new(
          "Server response frame exceeds #{@max_line_bytes} bytes without a newline",
          { method: method, params: params },
          error_type: :internal_error,
        )
      end

      # Strips a frame as bytes. `String#strip` raises for a UTF-8 string
      # holding an invalid byte at either end on every supported Ruby, and anywhere in it from Ruby 3.2 on, which would
      # surface as that exception instead of the client's own error. As bytes, the frame reaches the parser, which
      # refuses what is not JSON with the client's parse failure.
      def strip_frame(line)
        line.b.strip.force_encoding(Encoding::UTF_8)
      end

      def raise_connection_error!(method, params)
        raise RequestHandlerError.new(
          "Server process closed stdout unexpectedly",
          { method: method, params: params },
          error_type: :internal_error,
        )
      end

      # The line framing is intact, so the transport stays usable; the received value is left out of
      # the message because it can be any JSON value.
      def raise_invalid_response!(method, params)
        raise RequestHandlerError.new(
          'Server response is not a valid JSON-RPC 2.0 message: "jsonrpc" must be "2.0"',
          { method: method, params: params },
          error_type: :internal_error,
        )
      end
    end
  end
end
