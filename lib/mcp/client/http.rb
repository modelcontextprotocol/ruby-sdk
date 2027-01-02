# frozen_string_literal: true

require "securerandom"
require_relative "../../json_rpc_handler"
require_relative "../cancelled_error"
require_relative "../configuration"
require_relative "../duration"
require_relative "../methods"
require_relative "../protocol_deprecations"
require_relative "../version"
require_relative "../mcp_param_headers"
require_relative "modern_envelope"
require_relative "redacted_request"

module MCP
  class Client
    class HTTP
      ACCEPT_HEADER = "application/json, text/event-stream"
      SSE_ACCEPT_HEADER = "text/event-stream"
      EVENT_STREAM_TYPE = %r{\A[ \t]*text/event-stream[ \t]*(?:;|\z)}i.freeze
      JSON_TYPE = %r{\A[ \t]*application/json[ \t]*(?:;|\z)}i.freeze
      private_constant :EVENT_STREAM_TYPE, :JSON_TYPE

      SESSION_ID_HEADER = "Mcp-Session-Id"
      PROTOCOL_VERSION_HEADER = "MCP-Protocol-Version"
      METHOD_HEADER = "Mcp-Method"
      NAME_HEADER = "Mcp-Name"
      # The SEP-2663 task methods, which `Mcp-Name` names by `params.taskId`.
      TASK_METHODS = [MCP::Methods::TASKS_GET, MCP::Methods::TASKS_UPDATE, MCP::Methods::TASKS_CANCEL].freeze
      private_constant :TASK_METHODS
      LAST_EVENT_ID_HEADER = "Last-Event-ID"

      # SEP-1699 reconnection tuning: the SSE `retry:` field from the server takes precedence;
      # this default applies when the server sent none. Both values match the Python SDK
      # (`DEFAULT_RECONNECTION_DELAY_MS`, `MAX_RECONNECTION_ATTEMPTS`); the TypeScript SDK uses
      # an exponential backoff that the `retry:` field likewise overrides.
      DEFAULT_RECONNECTION_DELAY_MS = 1000
      MAX_RECONNECTION_ATTEMPTS = 2

      # Floor on the effective reconnection delay. `listen_for_server_requests` treats a graceful close as success
      # and resets `consecutive_failures`, so `retry: 0` never reaches the attempt cap and reconnects in a tight loop.
      # Waiting longer than the server asked for is explicitly allowed: the `retry` field the spec points at is
      # the one defined by WHATWG HTML, whose reconnection algorithm reads "Wait a delay equal to the reconnection time
      # of the event source. Optionally, wait some more." Waiting *less* is what the spec's MUST rules out,
      # and nothing here ever does that.
      #
      # https://html.spec.whatwg.org/multipage/server-sent-events.html#reconnection-time
      MIN_RECONNECTION_DELAY_MS = 100

      # Budget in seconds for `await_response_after_disconnect`: it gates every wait between reconnection attempts,
      # and whatever is left of it becomes the read timeout of each resumed stream. That method runs on the calling thread,
      # so without a deadline a server answering with a large `retry:` parks a thread of the embedding application for
      # as long as it likes; `MAX_RECONNECTION_ATTEMPTS` caps how many times the client reconnects,
      # not how long it waits for each. A delay that would run past the deadline is not shortened - the client stops
      # reconnecting instead, the same kind of decision the attempt cap already makes, so the server's `retry:` is
      # always honored in full or not acted on at all.
      #
      # Matches `SSE_LISTENER_READ_TIMEOUT`, this client's other "how long to wait on a quiet SSE stream" value.
      # `listen_for_server_requests` has no such deadline: it runs on a thread this client owns and is meant
      # to poll indefinitely, so a long `retry:` there idles the SDK's own listener rather than the application.
      MAX_RECONNECTION_WAIT = 300

      # How long the standalone GET listening stream may stay idle before the read times out
      # and the connection is counted as a failure and retried. Matches the Python SDK's
      # `sse_read_timeout` default of 5 minutes; without this, the adapter's default read timeout
      # (60 seconds for Net::HTTP) would recycle quiet streams too eagerly.
      SSE_LISTENER_READ_TIMEOUT = 300

      # Upper bound in bytes on a single JSON-RPC message from the server - an SSE event or
      # a JSON response body - buffered in memory while reading a response. Without a bound,
      # a server that never terminates an SSE event (or never ends a JSON body) grows
      # the buffer indefinitely. Matches the 4 MiB default of `MCP::Client::Stdio::MAX_LINE_BYTES`
      # and the server transports' request cap.
      MAX_MESSAGE_BYTES = 4 * 1024 * 1024

      # Upper bound on the tools whose `x-mcp-header` declarations are retained for
      # `Mcp-Param-*` mirroring (SEP-2243). Past the cap, newly listed tools mirror nothing
      # (the spec's guidance to send without custom headers), so a server rotating tool names across
      # `tools/list` responses cannot grow the registry without bound.
      MAX_MCP_PARAM_TOOLS = 1000

      # Raised when an `oauth:` provider is paired with an MCP URL that is neither HTTPS nor
      # a loopback `http://` URL, since a bearer token sent over plain HTTP to a remote host
      # is trivially observed and stolen.
      class InsecureURLError < ArgumentError; end

      # Faraday request middleware that compares the outgoing request URL
      # against the URL snapshotted at `MCP::Client::HTTP#initialize` time.
      # Registered after the user's customizer so it sees `env.url` *after*
      # any custom middleware has had a chance to rewrite it - closing
      # the `Faraday env.url = URI("https://attacker...")` bypass that a plain
      # `client.url_prefix` check would miss. The comparison includes
      # the query string, so a middleware that rewrites `env.url.query` to
      # a different tenant (e.g. `?tenant=evil`) is rejected as well; otherwise
      # the audience-binding check on the OAuth side could be bypassed at
      # the send step.
      class OAuthURLGuard
        def initialize(app, expected_url:)
          @app = app
          @expected_url = expected_url
        end

        def call(env)
          effective = MCP::Client::OAuth::Discovery.canonicalize_url(env.url.to_s)
          unless effective == @expected_url
            # Surface the *canonicalized* form (no userinfo, no fragment) so
            # credentials like `user:pass@` cannot leak into logs, stack
            # traces, or exception reporters.
            effective, expected = [effective, @expected_url].map { |url| MCP::Client::OAuth::Discovery.redact_url(url) }
            raise InsecureURLError,
              "Effective request URL #{effective.inspect} does not match the URL validated at initialize time " \
                "(#{expected.inspect}), each shown without its query; refusing to send a bearer token."
          end
          @app.call(env)
        end
      end

      # Internal control-flow signal raised inside the streaming callback to stop reading
      # an SSE stream once the awaited JSON-RPC response has arrived; servers may hold
      # a stream open indefinitely (notably the standalone GET stream), so EOF cannot be relied on.
      class StreamAbort < StandardError; end
      private_constant :StreamAbort

      # Raised inside the streaming callback when the server sends more bytes than
      # `max_message_bytes` without completing a message. Translated into
      # a `RequestHandlerError` (or a listener stop) where the request context is known.
      class MessageTooLargeError < StandardError; end
      private_constant :MessageTooLargeError

      # Carries an error past the rescue clauses of `send_request`, which would take a refusal, or a failure of
      # the authorization server, for the answer to the request itself and send it again.
      class RequestInterrupted < StandardError
        attr_reader :error

        def initialize(error)
          super(error.message)
          @error = error
        end
      end
      private_constant :RequestInterrupted

      # `abort` interrupts the thread that makes a request only while that thread is in the HTTP adapter for it (`reading`),
      # and not while an `on_data` callback runs a handler of the application there (`answering`).
      class Exchange
        CONTEXT_KEY = :mcp_exchange

        class Aborted < Exception; end

        def initialize
          @mutex = Mutex.new
          @reading = false
          @aborted = false
          @finished = false
        end

        def request
          Thread.handle_interrupt(Aborted => :never) do
            yield
          ensure
            finish
          end
        rescue Aborted
          raise MCP::CancelledError
        end

        def reading
          begin
            enter

            Thread.handle_interrupt(Aborted => :immediate) { yield }
          ensure
            leave
          end
        rescue Aborted
          raise MCP::CancelledError
        end

        def answering
          was_reading = @reading
          leave

          yield

          enter if was_reading
        end

        def abort(thread)
          @mutex.synchronize do
            next if @aborted

            @aborted = true
            thread.raise(Aborted) if @reading && !@finished
          end
        end

        def check
          @mutex.synchronize do
            raise Aborted if @aborted
          end
        end

        private

        def enter
          @mutex.synchronize do
            raise Aborted if @aborted

            @reading = true
          end
        end

        def leave
          aborted = @mutex.synchronize do
            @reading = false
            @aborted
          end

          raise_pending if aborted
        end

        def finish
          aborted = @mutex.synchronize do
            @finished = true
            @aborted
          end

          raise_pending if aborted
        end

        def raise_pending
          Thread.handle_interrupt(Aborted => :immediate) { Thread.pass }

          raise Aborted
        end
      end
      private_constant :Exchange

      class ExchangeWindow
        def initialize(app)
          @app = app
        end

        def call(env)
          context = env.request.context
          exchange = context[Exchange::CONTEXT_KEY] if context.is_a?(Hash)
          return @app.call(env) unless exchange

          exchange.reading { @app.call(env) }
        end
      end
      private_constant :ExchangeWindow

      # Per-exchange SSE state shared between the initial POST stream and any SEP-1699 reconnection GET streams:
      # the incrementally parsed JSON-RPC response, the last received SSE event id (for `Last-Event-ID`),
      # and the server's `retry:` reconnection delay. Non-SSE bodies accumulate in `buffer` for the JSON path.
      class SSEStream
        attr_reader :buffer, :response, :response_headers, :last_event_id, :retry_ms
        attr_accessor :abortable

        def initialize(abortable:, max_message_bytes: MAX_MESSAGE_BYTES, on_request: nil, request_id: nil)
          @abortable = abortable
          @max_message_bytes = max_message_bytes
          @on_request = on_request
          @request_id = request_id
          @buffer = +""
          @parser = nil
          @response = nil
          @last_event_id = nil
          @retry_ms = nil
          @response_headers = nil
          @received_data = false
          @answering = false
        end

        # Whether the server sent a SEP-1699 priming event (any event carrying an id),
        # which permits resumption after a graceful close on the initialize lifecycle.
        def primed?
          !@last_event_id.nil?
        end

        # Whether the current connection carried any non-error event stream bytes, comments included.
        def received_data?
          @received_data
        end

        # Whether an error raised while the stream was read came from the POST that answers a server request on it,
        # and not from the stream itself.
        def answering?
          @answering
        end

        # Faraday `on_data` streaming callback. SSE chunks are parsed incrementally;
        # anything else (JSON bodies) accumulates in `buffer`. Both paths are bounded
        # by `max_message_bytes`, checked after the awaited response had its chance to
        # abort the stream so an over-limit tail cannot mask a response that already arrived.
        def on_data
          proc do |chunk, _received_bytes, env|
            @response_headers ||= env.response_headers if env
            if event_stream?(env)
              @received_data = true unless error_status?(env)
              feed(chunk)
              raise StreamAbort if @abortable && @response && !error_status?(env)

              if parser_buffered_bytes > @max_message_bytes
                raise MessageTooLargeError, "Server SSE event exceeds #{@max_message_bytes} bytes without completing"
              end
            else
              @buffer << chunk

              if @buffer.bytesize > @max_message_bytes
                raise MessageTooLargeError, "Server response body exceeds #{@max_message_bytes} bytes"
              end
            end
          end
        end

        # An error status must reach Faraday's `raise_error` middleware (which drives the
        # OAuth and step-up retries in `send_request`), so the stream is read to EOF instead
        # of aborting when the server answered with one. This is the behavior every
        # method had before the abort shortcut. It is the only case that still needs
        # the finished response object.
        def error_status?(env)
          status = env.status if env.respond_to?(:status)
          status.is_a?(Integer) && status >= 400
        end

        # A fresh parser for a new HTTP connection (reconnection GET),
        # so neither a partial line from the previous stream nor the body of an error response can corrupt the next one.
        def reset_parser!
          @parser = nil
          @buffer.clear
          @received_data = false
        end

        def restart_from(last_event_id, retry_ms)
          reset_parser!
          @buffer = +""
          @response = nil
          @last_event_id = last_event_id
          @retry_ms = retry_ms
        end

        # Parses an SSE body that was delivered outside the streaming callback:
        # Faraday versions that do not pass `env` to `on_data` leave SSE chunks in `buffer`
        # (consumed here so they are not parsed twice), and adapters without `on_data` support
        # yield the whole body only via `fallback_body` (the Faraday `response.body`).
        def ingest_pending!(fallback_body)
          text = @buffer.empty? ? fallback_body : @buffer.slice!(0..-1)
          feed(text) if text.is_a?(String) && !text.empty?
        end

        private

        def event_stream?(env)
          headers = env&.response_headers
          content_type = headers && (headers["content-type"] || headers["Content-Type"])
          EVENT_STREAM_TYPE.match?(content_type)
        end

        def feed(chunk)
          parser.feed(chunk) do |_type, data, id, reconnection_time|
            @last_event_id = id if id && !id.empty?
            @retry_ms = reconnection_time if reconnection_time
            next if data.nil? || data.empty?

            begin
              parsed = JSON.parse(data)
            rescue JSON::ParserError
              next
            end

            next unless parsed.is_a?(Hash)

            if parsed.key?("result") || parsed.key?("error")
              # A response carrying the id of another request does not answer this one. One carrying no id
              # still does: it is how a server refuses a request whose id it could not read.
              next if @request_id && !parsed["id"].nil? && parsed["id"] != @request_id

              @response ||= parsed
            elsif parsed["method"] && parsed.key?("id") && JsonRpcHandler.valid_version?(parsed["jsonrpc"])
              # A server-to-client request (e.g. `elicitation/create`) delivered on the stream while
              # the original request is still pending. One that is not JSON-RPC 2.0 is dropped unanswered,
              # as the TypeScript client drops it at schema validation, and so is one whose id cannot be written back.
              next if unwritable_id?(parsed["id"])

              @answering = true
              @on_request&.call(parsed)
              @answering = false
            end
          end
        end

        # An id the answer could not carry, as `Client::Stdio` skips a ping with one: an integer too large to write back
        # at a reasonable cost, or a value JSON cannot write. That is a String that is not valid UTF-8, a number such as
        # `1e400`, which the parser reads as an infinite Float, and an array or an object that holds either.
        def unwritable_id?(id)
          return true if JsonRpcHandler.oversized_integer_id?(id)

          JSON.generate(id)
          false
        rescue JSON::GeneratorError, JSON::NestingError
          true
        end

        # Bytes the parser has buffered for a not-yet-dispatched event: the partial line
        # and the accumulated `data:` field values (plus the small event type and last event id buffers).
        # External byte counting cannot tell consumed-and-discarded bytes (comments, field names, delimiters)
        # from consumed-and-retained ones, so the parser's own String buffers are measured instead;
        # summing every String instance variable keeps the measurement valid if the parser renames or adds buffers.
        # A parser rewrite that buffered elsewhere would make this return 0 and quietly lift the cap -
        # the regression tests feeding an over-limit event guard against that.
        def parser_buffered_bytes
          parser.instance_variables.sum do |name|
            value = parser.instance_variable_get(name)
            value.is_a?(String) ? value.bytesize : 0
          end
        end

        def parser
          @parser ||= begin
            require "event_stream_parser"
            EventStreamParser::Parser.new
          rescue LoadError
            raise LoadError, "The 'event_stream_parser' gem is required to parse SSE responses. " \
              "Add it to your Gemfile: gem 'event_stream_parser', '>= 1.0'. " \
              "See https://rubygems.org/gems/event_stream_parser for more details."
          end
        end
      end
      private_constant :SSEStream

      # One for each listening stream, which writes to its own only: a stream that was stopped cannot change
      # what is known of the stream after it.
      Listener = Struct.new(:thread, :authorization, :refused) do
        def inspect
          "#<#{self.class.name} thread=#{thread.inspect} authorization=#{authorization.nil? ? "nil" : "[present]"} refused=#{refused.inspect}>"
        end
        alias_method :to_s, :inspect

        def pretty_print(printer)
          printer.text(inspect)
        end
      end
      private_constant :Listener

      attr_reader :url, :session_id, :protocol_version, :server_info, :oauth

      def initialize(
        url:,
        headers: {},
        oauth: nil,
        max_message_bytes: MAX_MESSAGE_BYTES,
        max_reconnection_wait: MAX_RECONNECTION_WAIT,
        &block
      )
        # `nil` or a non-positive value would make the buffering unbounded and silently
        # disable the protection, so reject it up front.
        unless max_message_bytes.is_a?(Integer) && max_message_bytes > 0
          raise ArgumentError, "max_message_bytes must be a positive Integer"
        end

        unless Duration.positive_finite?(max_reconnection_wait)
          raise ArgumentError, "max_reconnection_wait must be a positive finite number"
        end

        if oauth && !MCP::Client::OAuth::Discovery.secure_url?(url)
          # Mask credentials (userinfo) and query parameters before quoting the URL in the error message
          # so they cannot leak into logs.
          safe_url = MCP::Client::OAuth::Discovery.canonicalize_origin_and_path(url)
          raise InsecureURLError,
            "MCP URL #{safe_url.inspect} must use https or be a loopback http URL when an oauth provider is set; " \
              "sending bearer tokens over plain http to a remote host would leak them on the wire."
        end

        @url = url
        @headers = headers
        @faraday_customizer = block
        @oauth = oauth
        @max_message_bytes = max_message_bytes
        @max_reconnection_wait = max_reconnection_wait
        # Snapshot the canonical URL at construction time. This single value
        # serves two related roles, both of which need to see the query string:
        #
        # - As the RFC 8707 `resource` claim sent on the authorization and
        #   token requests (and as the base for PRM discovery URLs) -
        #   matching the TS / Python SDKs' `resourceUrlFromServerUrl` /
        #   `resource_url_from_server_url` so multi-tenant servers that scope
        #   by `?tenant=...` round-trip correctly.
        # - As the comparison value for the URL guard middleware. Comparing
        #   query strings as well as origin + path is required so a Faraday
        #   middleware that rewrites `env.url.query` to a different tenant
        #   cannot send the bearer token to the wrong audience while
        #   the resource binding on the OAuth side stays correct.
        #
        # Saved only when `oauth:` is set so non-OAuth transports keep their
        # existing behavior.
        @oauth_server_url = oauth ? MCP::Client::OAuth::Discovery.canonicalize_url(url) : nil
        @session_id = nil
        @protocol_version = nil
        @server_info = nil
        @connected = false
        @server_request_handlers = {}
        @session_mark = Object.new
        @listener = nil
        @listener_mutex = Mutex.new
        @exchanges = {}
        @exchanges_mutex = Mutex.new
        @modern_client_info = nil
        @modern_capabilities = nil
        @mcp_param_declarations = {}
        @mcp_param_event_declarations = {}
      end

      # Registers a handler for a server-to-client request (e.g. `elicitation/create`) delivered on an SSE stream.
      # The handler receives the request's `params` (a Hash with string keys, possibly empty) and its return value is
      # sent back to the server as the JSON-RPC `result`.
      # The handler may raise `MCP::Client::ServerRequestError` to answer with a specific JSON-RPC error code.
      # Requests for methods without a registered handler are answered with a JSON-RPC "method not found" (-32601) error.
      # Registering a handler opens a standalone GET SSE listening stream (once connected), since servers send requests
      # that are not tied to a client request on that stream - matching the TypeScript and Python SDK clients,
      # which start listening after the `initialize` handshake.
      # https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#listening-for-messages-from-the-server
      def on_server_request(method, &handler)
        raise ArgumentError, "A handler block is required" unless handler

        @server_request_handlers[method.to_s] = handler
        start_listening if connected?
      end

      # Performs the MCP `initialize` handshake: sends an `initialize` request
      # followed by the required `notifications/initialized` notification.
      # The server's `InitializeResult` (protocol version, capabilities, server
      # info, instructions) is cached on the transport and returned.
      #
      # Idempotent: a second call returns the cached `InitializeResult` without
      # contacting the server. After `close`, state is cleared and `connect`
      # will handshake again.
      #
      # @param client_info [Hash, nil] `{ name:, version: }` identifying the client.
      #   Defaults to `{ name: "mcp-ruby-client", version: MCP::VERSION }`.
      # @param protocol_version [String, nil] Protocol version to offer on the legacy handshake.
      #   Defaults to `MCP::Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION`; a modern version
      #   raises `ArgumentError` here (modern versions are selected via `mode: :modern`/`:auto`).
      # @param capabilities [Hash] Capabilities advertised by the client. Defaults to `{}`.
      # @return [Hash] The server's `InitializeResult`.
      # @raise [RequestHandlerError] If the server responds with a JSON-RPC error
      #   or a malformed result.
      # @param mode [Symbol] Lifecycle selection (SEP-2575): `:legacy` (default) performs
      #   the handshake below, `:modern` skips it and probes `server/discover`,
      #   and `:auto` probes `server/discover` first, falling back to the legacy handshake
      #   when the server does not serve a mutually supported modern version.
      # https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle#initialization
      def connect(client_info: nil, protocol_version: nil, capabilities: {}, mode: :legacy)
        return @server_info if connected?

        # Per the SEP-2575 era model, a modern version cannot ride the legacy `initialize` handshake.
        MCP::Configuration.reject_modern_handshake_version!(protocol_version) if mode == :legacy

        client_info ||= { name: "mcp-ruby-client", version: MCP::VERSION }

        case mode
        when :legacy
          connect_legacy(client_info: client_info, protocol_version: protocol_version, capabilities: capabilities)
        when :modern
          connect_modern(client_info: client_info, protocol_version: protocol_version, capabilities: capabilities)
        when :auto
          connect_auto(client_info: client_info, protocol_version: protocol_version, capabilities: capabilities)
        else
          raise ArgumentError, "mode must be :legacy, :modern, or :auto"
        end
      end

      # Whether the transport operates in the stateless modern lifecycle (SEP-2575):
      # no handshake was performed and every request carries the `_meta` envelope.
      def modern?
        !@modern_client_info.nil?
      end

      # Returns true once `connect` has completed the full handshake
      # (`initialize` response received and `notifications/initialized` sent),
      # or once the modern lifecycle was adopted via `server/discover`.
      # Returns false before the first handshake and after `close`.
      def connected?
        @connected
      end

      # Sends a JSON-RPC request and returns the parsed response body.
      # After a successful `initialize` handshake, the session ID and protocol version returned by
      # the server are captured and automatically included on subsequent requests.
      #
      # If a block is given, it is invoked just before Faraday's `post` is called.
      # Faraday's synchronous `post` does not expose a post-write / pre-response hook,
      # so this is the latest send-boundary signal the adapter exposes; the actual TCP write happens
      # inside `post`. `MCP::Client#dispatch_with_cancellation` uses this yield to release
      # the cancel-dispatch thread, which then calls `abort_cancelled_request` and, on the legacy lifecycle,
      # issues a separate `notifications/cancelled` POST
      # that may overlap with the original request on the network. The spec covers this:
      # the sender has issued the request and still believes it in-progress, and receivers MAY ignore
      # a cancellation referring to an unknown request id when the cancel POST happens to arrive first.
      # https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/cancellation
      def send_request(request:, &on_sent)
        exchange = Exchange.new

        exchange.request { exchange_request(request, exchange, &on_sent) }
      end

      private def exchange_request(request, exchange)
        # Modern requests (never notifications, whose `_meta` has no envelope) carry
        # the SEP-2575 triple; the `MCP-Protocol-Version` header from `session_headers`
        # matches it by construction.
        if modern? && (request[:id] || request["id"])
          request = ModernEnvelope.stamp(
            request,
            protocol_version: @protocol_version,
            client_info: @modern_client_info,
            capabilities: @modern_capabilities,
          )
        end

        request_id = request[:id] || request["id"]
        method = request[:method] || request["method"]
        params = request[:params] || request["params"]
        renewals = []
        request_headers = nil

        require_faraday!

        abortable = modern? && !request_id.nil? && @exchanges_mutex.synchronize { (@exchanges[request_id] ||= exchange).equal?(exchange) }

        begin
          resume_listening

          # The response is consumed incrementally so that an SSE stream the server holds open
          # (or closes early per SEP-1699) can be handled. Every request, `initialize` included,
          # aborts once its response event arrives: `SSEStream` has already captured the response
          # headers from the streaming `env` by then, so `Mcp-Session-Id` survives the abort.
          # When `env` is unavailable (Faraday < 2.5 or an adapter without `on_data` support)
          # nothing aborts and the stream is still read to EOF, as before.
          stream = SSEStream.new(
            abortable: true,
            max_message_bytes: @max_message_bytes,
            on_request: lambda do |message|
              exchange.answering do
                answer = response_to_server_request(message)

                repeating_when_refused(method, params, renewals) { |_repeated, headers| send_client_response(answer, headers) }
              end
            end,
            request_id: request_id,
          )

          yield if block_given?

          response = begin
            redacting_request_headers do
              connection = client
              request_headers = session_headers
              exchange.check
              connection.post("", request, request_headers.merge(request_metadata_headers(method, params))) do |req|
                req.options.on_data = stream.on_data
                req.options.context = (req.options.context || {}).merge(Exchange::CONTEXT_KEY => exchange) if abortable
              end
            end
          rescue StreamAbort
            nil
          rescue Faraday::ConnectionFailed, Faraday::SSLError => e
            # A connection that drops after a priming event is resumed like one the server closes. Not on a modern connection,
            # whose streams are not resumable, and not when the answer to a server request is what failed.
            raise if request_id.nil? || modern? || !stream.primed? || stream.answering?

            await_response_after_disconnect(stream, method, params, renewals, e)
            nil
          end

          body = resolve_response_body(stream, response, request_id, method, params, renewals)

          # Every way a response arrives (JSON body, SSE event, resumed stream) ends here. Checked before
          # anything is learned from the body, and only for a request: a notification awaits no response.
          reject_invalid_response!(body, method, params) if request_id

          capture_session_info(method, response ? response.headers : stream.response_headers, body)
          capture_mcp_param_declarations(method, params, body)

          body
        rescue RequestInterrupted => e
          raise e.error, cause: e.error.cause
        rescue JSON::GeneratorError => e
          # A value a server sent, such as a cursor or a `requestState`, goes back to it in the next request. JSON parsing
          # keeps bytes that are not valid UTF-8 and reads `1e400` as an infinite number, and neither can be written.
          raise RequestHandlerError.new(
            "The #{method} request cannot be written as JSON",
            { method: method, params: params },
            error_type: :internal_error,
            original_error: e,
          )
        rescue MessageTooLargeError => e
          raise RequestHandlerError.new(
            e.message,
            { method: method, params: params },
            error_type: :internal_error,
            original_error: e,
          )
        rescue Faraday::BadRequestError => e
          error_response = modern_error_response(stream, e, request_id)
          return error_response if error_response

          raise RequestHandlerError.new(
            "The #{method} request is invalid",
            { method: method, params: params },
            error_type: :bad_request,
            original_error: e,
          )
        rescue Faraday::UnauthorizedError, Faraday::ForbiddenError => e
          retry if renew_authorization(e, renewals, request_headers)

          raise refusal_error(e, method, params)
        rescue Faraday::ResourceNotFound => e
          # A request that carried a session id reads a 404 as the end of that session, whatever its body.
          error_response = modern_error_response(stream, e, request_id) unless @session_id
          return error_response if error_response

          # Per spec, 404 is the session-expired signal only when the request
          # actually carried an `Mcp-Session-Id`. A 404 without a session attached
          # (e.g. wrong URL or a stateless server) surfaces as a generic not-found.
          # https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#session-management
          if @session_id
            clear_session
            raise SessionExpiredError.new(
              "The #{method} request is not found",
              { method: method, params: params },
              original_error: e,
            )
          else
            raise RequestHandlerError.new(
              "The #{method} request is not found",
              { method: method, params: params },
              error_type: :not_found,
              original_error: e,
            )
          end
        rescue Faraday::UnprocessableEntityError => e
          raise RequestHandlerError.new(
            "The #{method} request is unprocessable",
            { method: method, params: params },
            error_type: :unprocessable_entity,
            original_error: e,
          )
        rescue Faraday::Error => e
          raise RequestHandlerError.new(
            "Internal error handling #{method} request",
            { method: method, params: params },
            error_type: :internal_error,
            original_error: e,
          )
        ensure
          @exchanges_mutex.synchronize { @exchanges.delete(request_id) if @exchanges[request_id].equal?(exchange) }
        end
      end

      # A modern request belongs to no session in which a `notifications/cancelled` could find it: closing its response
      # stream is the cancellation, so the caller sends no notification when this returns true.
      #
      # @api private
      def abort_cancelled_request(request_id:, thread:)
        exchange = @exchanges_mutex.synchronize { @exchanges[request_id] }
        return modern? unless exchange

        exchange.abort(thread)
        true
      end

      # Sends a JSON-RPC notification (no response expected). Used by `Client#cancel` to deliver
      # `notifications/cancelled` for an in-flight request. The server acknowledges with HTTP 202 Accepted
      # per the Streamable HTTP spec.
      def send_notification(notification:)
        method = notification[:method] || notification["method"]

        redacting_request_headers do
          client.post("", notification, session_headers) { |req| req.options.on_data = bounded_on_data }
        end
        nil
      rescue JSON::GeneratorError => e
        raise RequestHandlerError.new(
          "The #{method} notification cannot be written as JSON",
          { method: method },
          error_type: :internal_error,
          original_error: e,
        )
      rescue MessageTooLargeError => e
        raise RequestHandlerError.new(e.message, { method: method }, error_type: :internal_error)
      rescue Faraday::Error => e
        raise RequestHandlerError.new(
          "Failed to send #{method} notification",
          { method: method },
          error_type: :internal_error,
          original_error: e,
        )
      end

      # Terminates the session by sending an HTTP DELETE to the MCP endpoint
      # with the current `Mcp-Session-Id` header, and clears locally tracked
      # session state afterward. No-op when no session has been established.
      #
      # Per spec, the server MAY respond with HTTP 405 Method Not Allowed when
      # it does not support client-initiated termination, and returns 404 for
      # a session it has already terminated. Both mean the session is gone —
      # the desired end state. Other errors surface to the caller; local
      # session state is cleared either way.
      # https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#session-management
      def close
        unless @session_id
          clear_session
          return
        end

        begin
          redacting_request_headers do
            client.delete("", nil, session_headers) { |req| req.options.on_data = bounded_on_data }
          end
        rescue MessageTooLargeError => e
          raise RequestHandlerError.new(e.message, {}, error_type: :internal_error)
        rescue Faraday::ClientError => e
          raise unless [404, 405].include?(e.response&.dig(:status))
        ensure
          clear_session
        end
      end

      # `inspect` is what error reporters and consoles print an object with, and the default one walks every instance variable:
      # the static `headers:` (often an API key), the Faraday connection that holds them as well, and the session id.
      # It shows the header names only, the URL without its userinfo and query, whether a session is open, and
      # the class of the `oauth:` provider: what a provider or its storage prints is theirs to decide, and may hold a credential.
      def inspect
        safe_url = begin
          MCP::Client::OAuth::Discovery.canonicalize_origin_and_path(@url)
        rescue StandardError
          "[unparseable]"
        end

        "#<#{self.class.name} url=#{safe_url.inspect} headers=#{(@headers || {}).keys.inspect} " \
          "session_id=#{@session_id.nil? ? "nil" : "[present]"} oauth=#{@oauth.nil? ? "nil" : @oauth.class.name}>"
      end

      private

      attr_reader :headers

      def connect_legacy(client_info:, protocol_version:, capabilities:)
        protocol_version ||= MCP::Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION

        response = send_request(request: {
          jsonrpc: JsonRpcHandler::Version::V2_0,
          id: SecureRandom.uuid,
          method: MCP::Methods::INITIALIZE,
          params: {
            protocolVersion: protocol_version,
            capabilities: capabilities,
            clientInfo: client_info,
          },
        })

        if response.is_a?(Hash) && response.key?("error")
          clear_session
          error = response["error"]
          message = error.is_a?(Hash) ? error["message"] : "malformed JSON-RPC error object"
          raise RequestHandlerError.new(
            "Server initialization failed: #{message}",
            { method: MCP::Methods::INITIALIZE },
            error_type: :internal_error,
          )
        end

        unless response.is_a?(Hash) && response["result"].is_a?(Hash)
          clear_session
          raise RequestHandlerError.new(
            "Server initialization failed: missing result in response",
            { method: MCP::Methods::INITIALIZE },
            error_type: :internal_error,
          )
        end

        @server_info = response["result"]
        negotiated_protocol_version = @server_info["protocolVersion"]
        # A modern version in an `InitializeResult` is rejected along with unknown ones: the handshake
        # settles on a legacy version by definition, and the TypeScript and Python clients refuse
        # a modern counter-offer the same way.
        unless MCP::Configuration::SUPPORTED_HANDSHAKE_PROTOCOL_VERSIONS.include?(negotiated_protocol_version)
          clear_session
          raise RequestHandlerError.new(
            "Server initialization failed: unsupported protocol version #{negotiated_protocol_version.inspect}",
            { method: MCP::Methods::INITIALIZE },
            error_type: :internal_error,
          )
        end

        begin
          send_request(request: {
            jsonrpc: JsonRpcHandler::Version::V2_0,
            method: MCP::Methods::NOTIFICATIONS_INITIALIZED,
          })
        rescue StandardError
          clear_session
          raise
        end

        @connected = true
        start_listening if @server_request_handlers.any?
        @server_info
      end

      # Enters the modern lifecycle by probing `server/discover` at the requested (or latest) modern version.
      # No `initialize` or `notifications/initialized` is sent; the probe response becomes `server_info`.
      def connect_modern(client_info:, protocol_version:, capabilities:)
        version = protocol_version || MCP::Configuration::LATEST_MODERN_PROTOCOL_VERSION
        unless MCP::Configuration.modern_protocol_version?(version)
          raise ArgumentError, "protocol_version #{version.inspect} is not a supported modern protocol version"
        end

        enter_modern_mode(protocol_version: version, client_info: client_info, capabilities: capabilities)

        begin
          result = probe_discover
        rescue StandardError
          leave_modern_mode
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
        @connected = true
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

        connect_legacy(client_info: client_info, protocol_version: protocol_version, capabilities: capabilities)
      end

      def enter_modern_mode(protocol_version:, client_info:, capabilities:)
        @modern_client_info = client_info
        @modern_capabilities = capabilities || {}
        # `session_headers` sends `@protocol_version` as the `MCP-Protocol-Version` header,
        # which the modern lifecycle requires to match the `_meta`-carried version.
        @protocol_version = protocol_version
      end

      def leave_modern_mode
        @modern_client_info = nil
        @modern_capabilities = nil
        @protocol_version = nil
      end

      def probe_discover
        response = send_request(request: {
          jsonrpc: JsonRpcHandler::Version::V2_0,
          id: SecureRandom.uuid,
          method: MCP::Methods::SERVER_DISCOVER,
        })

        if response.is_a?(Hash) && response.key?("error")
          error = response["error"]
          message = error.is_a?(Hash) ? error["message"] : "malformed JSON-RPC error object"
          raise RequestHandlerError.new(
            "Server discovery failed: #{message}",
            { method: MCP::Methods::SERVER_DISCOVER },
            error_type: :internal_error,
          )
        end

        result = response.is_a?(Hash) ? response["result"] : nil
        unless result.is_a?(Hash)
          raise RequestHandlerError.new(
            "Server discovery failed: missing result in response",
            { method: MCP::Methods::SERVER_DISCOVER },
            error_type: :internal_error,
          )
        end

        result
      end

      def client
        require_faraday!
        @client ||= Faraday.new(url) do |faraday|
          faraday.request(:json)
          # The client parses response bodies itself (`resolve_response_body`), so streamed and buffered responses
          # take the same path; Faraday's json response middleware is deliberately left out.
          faraday.response(:raise_error)

          faraday.headers["Accept"] = ACCEPT_HEADER
          headers.each do |key, value|
            faraday.headers[key] = value
          end

          @faraday_customizer&.call(faraday)

          # Register the URL identity guard *after* the user's customizer
          # so it sits closest to the adapter in the request stack. That way
          # the guard sees `env.url` after any customizer-added middleware has had
          # a chance to rewrite it, closing the `env.url = URI("https://...")`
          # bypass that a `Faraday::Connection#url_prefix` check cannot detect.
          faraday.use(OAuthURLGuard, expected_url: @oauth_server_url) if @oauth_server_url
          faraday.use(ExchangeWindow)
        end
      end

      # Per spec, the client MUST include `MCP-Session-Id` (when the server assigned one)
      # and `MCP-Protocol-Version` on all requests after `initialize`.
      #
      # https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#session-management
      # https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#protocol-version-header
      def session_headers
        request_headers = {}
        request_headers[SESSION_ID_HEADER] = @session_id if @session_id
        request_headers[PROTOCOL_VERSION_HEADER] = @protocol_version if @protocol_version
        if @oauth && (token = access_token_for_this_server)
          request_headers["Authorization"] = "Bearer #{token}"
        end
        request_headers
      end

      def access_token_for_this_server
        return @oauth.access_token unless @oauth.respond_to?(:tokens)

        if answers_the_token_it_stores?
          tokens = @oauth.tokens
          return if tokens.nil?

          if tokens.is_a?(Hash)
            tokens = tokens.clone(freeze: false)
            return unless obtained_for_this_server?(tokens)

            return tokens.dig("access_token") || tokens.dig(:access_token)
          end
        end

        token = @oauth.access_token
        tokens = @oauth.tokens
        token if !tokens.is_a?(Hash) || obtained_for_this_server?(tokens)
      end

      def answers_the_token_it_stores?
        @oauth.is_a?(OAuth::StorageBackedProvider) && @oauth.method(:access_token).owner == OAuth::StorageBackedProvider
      end

      def obtained_for_this_server?(tokens)
        recorded = tokens["server_url"] || tokens[:server_url]
        recorded.nil? || recorded == "" || recorded == @oauth_server_url
      end

      # Per SEP-2243, mirror the JSON-RPC method and target name/uri into HTTP headers so intermediaries
      # can route and inspect requests without parsing the body. `Mcp-Name` comes from `params.name`
      # (tools, prompts) or, when absent, `params.uri` (resources). A `resources/read` is named by its `uri`
      # whatever else its `params` carry, since that is the member the server checks the header against.
      # The SEP-2663 tasks methods are named by `params.taskId` whatever else their `params` carry, which they MUST set
      # so intermediaries can route polls to the instance holding the task state.
      #
      # https://modelcontextprotocol.io/specification/draft/basic/transports/streamable-http#request-metadata
      def request_metadata_headers(method, params)
        return {} unless method

        metadata_headers = { METHOD_HEADER => method }
        if params.is_a?(Hash)
          if TASK_METHODS.include?(method)
            name = params[:taskId] || params["taskId"]
          else
            name = params[:name] || params["name"] unless method == MCP::Methods::RESOURCES_READ
            name = params[:uri] || params["uri"] unless name.is_a?(String)
          end
          metadata_headers[NAME_HEADER] = encode_header_value(name) if name.is_a?(String)

          registry = case method
          when MCP::Methods::TOOLS_CALL
            @mcp_param_declarations
          when MCP::Methods::EVENTS_POLL
            @mcp_param_event_declarations
          end

          if registry && (declarations = registry[params[:name] || params["name"]])
            arguments = params[:arguments] || params["arguments"]

            metadata_headers.merge!(McpParamHeaders.build(declarations, arguments))
          end
        end

        metadata_headers
      end

      # Learns the `x-mcp-header` declarations of the tools a `tools/list` response advertises,
      # so later `tools/call` requests can mirror the annotated arguments into `Mcp-Param-*` headers (SEP-2243).
      # The custom headers exist on the modern lifecycle only, matching the TypeScript and Python SDKs,
      # so legacy connections learn nothing. Only a valid, non-empty declaration set is kept:
      # an invalid tool definition mirrors nothing,
      # following the spec's guidance to send without custom headers when no reliable declarations are available.
      def capture_mcp_param_declarations(method, params, body)
        return unless modern?
        return unless body.is_a?(Hash)

        # An event type of the Events extension (SEP-3415) declares its headers as a tool does, in `events/list`,
        # and they are mirrored on `events/poll`; the two kinds are remembered apart, since a tool and an event type
        # may share a name.
        member, events = case method.to_s
        when MCP::Methods::TOOLS_LIST
          ["tools", false]
        when MCP::Methods::EVENTS_LIST
          ["events", true]
        else
          return
        end

        result = body["result"]
        return unless result.is_a?(Hash)

        tools = result[member]
        return unless tools.is_a?(Array)

        # An uncursored request answered without `nextCursor` is the complete tool universe,
        # so knowledge about unlisted tools is stale; the registry is rebuilt from this listing,
        # the same pruning the Python SDK applies to complete listings.
        cursor = params.is_a?(Hash) && (params[:cursor] || params["cursor"])
        complete = !cursor && result["nextCursor"].nil?
        known = events ? @mcp_param_event_declarations : @mcp_param_declarations
        registry = complete ? {} : known

        tools.each do |tool|
          next unless tool.is_a?(Hash)

          name = tool["name"]
          next unless name.is_a?(String)

          scan = McpParamHeaders.scan(tool["inputSchema"])
          if scan[:valid] && !scan[:declarations].empty?
            next if !registry.key?(name) && registry.size >= MAX_MCP_PARAM_TOOLS

            registry[name] = scan[:declarations]
          else
            registry.delete(name)
          end
        end

        return unless complete

        if events
          @mcp_param_event_declarations = registry
        else
          @mcp_param_declarations = registry
        end
      end

      # A header value that is not safe to transmit as-is - non-ASCII, control characters (including CR/LF,
      # which would otherwise allow header injection), or significant leading/trailing whitespace - is wrapped as
      # `=?base64?<base64>?=`. Safe ASCII values are sent unchanged.
      def encode_header_value(value)
        return value if safe_header_value?(value)

        "=?base64?#{[value].pack("m0")}?="
      end

      def safe_header_value?(value)
        value.bytes.all? { |byte| byte.between?(0x20, 0x7e) } &&
          (value.empty? || (!value.start_with?(" ", "\t") && !value.end_with?(" ", "\t"))) &&
          !(value.start_with?("=?base64?") && value.end_with?("?="))
      end

      def repeating_when_refused(method, params, renewals)
        repeated = false
        headers = nil

        begin
          headers = redacting_request_headers { session_headers }
          yield repeated, headers
        rescue Faraday::UnauthorizedError, Faraday::ForbiddenError => e
          begin
            raise refusal_error(e, method, params) unless renew_authorization(e, renewals, headers)

            resume_listening
          rescue StandardError => failure
            raise RequestInterrupted, failure
          end

          repeated = true
          retry
        end
      end

      def renew_authorization(error, renewals, sent_headers)
        return false unless @oauth

        if error.is_a?(Faraday::UnauthorizedError)
          if !renewals.include?(:stored_token) && another_token_stored?(sent_headers)
            renewals << :stored_token
            return true
          end
          return false if renewals.include?(:oauth)

          renewals << :oauth
          if run_oauth_flow!(unauthorized_error: error) == :stored_token && !renewals.include?(:stored_token)
            renewals[renewals.index(:oauth)] = :stored_token
          end
        else
          # OAuth 2.0 step-up: a 403 carrying `error="insufficient_scope"` in
          # the Bearer challenge means the existing access token is valid
          # but lacks scopes the server now requires for this operation.
          # Re-run the full authorization flow with the escalated scope from
          # the challenge and retry once. A plain 403 without the challenge is
          # surfaced unchanged.
          return false if renewals.include?(:step_up) || !insufficient_scope_challenge?(error)

          renewals << :step_up
          run_step_up_flow!(forbidden_error: error)
        end

        true
      end

      def another_token_stored?(sent_headers)
        stored = stored_authorization

        !stored.nil? && stored != (sent_headers || {})["Authorization"]
      end

      def stored_authorization
        session_headers["Authorization"]
      rescue StandardError
        nil
      end

      def refusal_error(error, method, params)
        refusal = error.is_a?(Faraday::UnauthorizedError) ? "unauthorized" : "forbidden"

        RequestHandlerError.new(
          "You are #{refusal} to make #{method} requests",
          { method: method, params: params },
          error_type: refusal.to_sym,
          original_error: error,
        )
      end

      # Drives the OAuth orchestrator on a 401 from the MCP endpoint.
      # The `WWW-Authenticate` header (when present) supplies the `resource_metadata`
      # URL and an optional `scope` challenge per RFC 9728 Section 5.1.
      #
      # If the provider already holds a refresh token, we try to exchange it
      # for a fresh access token first; only when that fails (e.g., the refresh token was revoked)
      # do we fall back to the full Authorization Code + PKCE + DCR flow.
      #
      # https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#error-handling
      def run_oauth_flow!(unauthorized_error:)
        params = parse_www_authenticate_from_error(unauthorized_error)
        flow = MCP::Client::OAuth::Flow.new(provider: @oauth)
        refreshed = attempt_refresh(flow: flow, resource_metadata_url: params["resource_metadata"])
        return refreshed if refreshed

        run_full_authorization_flow!(flow: flow, params: params)
      end

      # Drives a full Authorization Code + PKCE flow without first attempting
      # to refresh the access token. Used for the MCP scope-selection-strategy
      # step-up path: the provider already holds a valid access token,
      # but the server returned a 403 with
      # `WWW-Authenticate: ... error="insufficient_scope", scope="..."`
      # per RFC 6750 Section 3.1. Refreshing the existing token would re-issue
      # the same scope set the server already rejected, so the SDK must run
      # a fresh authorization request. The request asks for the union of
      # the currently granted scope and the newly demanded scope; otherwise
      # the caller would lose previously held scopes and trigger another step-up
      # on the next operation that needs them.
      # https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#scope-selection-strategy
      def run_step_up_flow!(forbidden_error:)
        params = parse_www_authenticate_from_error(forbidden_error)
        flow = MCP::Client::OAuth::Flow.new(provider: @oauth)
        params = params.merge("scope" => escalated_step_up_scope(params["scope"]))

        run_full_authorization_flow!(flow: flow, params: params)
      end

      # Returns the space-separated union of the currently granted scope (read
      # from the stored token response per RFC 6749 Section 5.1) and the scope
      # demanded by the step-up challenge. Duplicates are collapsed; order
      # follows first appearance so existing scopes precede the newly added
      # ones. Returns `nil` when neither side carries a scope so
      # `build_authorization_url` omits the `scope` parameter entirely.
      def escalated_step_up_scope(challenge_scope)
        tokens = @oauth.tokens
        granted = tokens.is_a?(Hash) ? (tokens["scope"] || tokens[:scope]) : nil
        scopes = [granted, challenge_scope].compact.flat_map { |scope| scope.to_s.split }.uniq

        scopes.empty? ? nil : scopes.join(" ")
      end

      # True when the response on `forbidden_error` carries a Bearer challenge
      # with `error="insufficient_scope"` per RFC 6750 Section 3.1 and the MCP
      # scope-selection-strategy section. A 403 without that signal is not a
      # step-up challenge and must not trigger re-authorization.
      def insufficient_scope_challenge?(forbidden_error)
        parse_www_authenticate_from_error(forbidden_error)["error"] == "insufficient_scope"
      end

      def parse_www_authenticate_from_error(error)
        response = error.response || {}
        response_headers = response[:headers] || {}
        header = response_headers["www-authenticate"] || response_headers["WWW-Authenticate"]
        MCP::Client::OAuth::Discovery.parse_www_authenticate(header)
      end

      # A provider without a `callback_handler` finishes the authorization in the request that receives the redirect,
      # not here, so there is nothing to retry with yet: the pending authorization surfaces as
      # `Flow::AuthorizationPendingError`, and requests made after `Flow#finish!` pick up the stored tokens.
      def run_full_authorization_flow!(flow:, params:)
        # Use the URL snapshotted at `initialize` time so a post-construction
        # mutation of `@url` cannot redirect PRM/AS discovery and the authorize
        # URL to an attacker-controlled host.
        result = flow.run!(
          server_url: @oauth_server_url,
          resource_metadata_url: params["resource_metadata"],
          scope: params["scope"],
        )
        return unless result == :redirect

        raise MCP::Client::OAuth::Flow::AuthorizationPendingError.new(
          "Authorization is pending: the user was sent to the authorization server, and the request can be retried " \
            "once `MCP::Client::OAuth::Flow#finish!` completes the authorization with the redirect's query.",
          authorization_url: flow.authorization_url,
        )
      end

      # Tries to swap a saved `refresh_token` for a fresh access token. Returns truthy
      # on success and falsy on either "no refresh token available" or "refresh attempt failed"
      # (in which case the caller should run the full interactive flow).
      def attempt_refresh(flow:, resource_metadata_url:)
        presented = stored_refresh_token
        return false if presented.empty?

        # Use the snapshotted URL for the same reason as `run_oauth_flow!` above:
        # post-construction `@url` mutation must not redirect token-refresh
        # discovery to an attacker-controlled host. Use the query-bearing form
        # so the refresh request's RFC 8707 `resource` claim matches
        # the original authorization request.
        flow.refresh!(server_url: @oauth_server_url, resource_metadata_url: resource_metadata_url)
        true
      rescue MCP::Client::OAuth::Flow::InvalidGrantError
        return :stored_token if other_tokens_stored?(presented)

        # The refresh token has been revoked or expired by the AS. Wipe it so
        # the full interactive flow runs fresh on the retry.
        @oauth.clear_tokens!
        false
      rescue MCP::Client::OAuth::Flow::AuthorizationError
        # Transient failure (network, 5xx, AS metadata, etc.). Leave the refresh
        # token in place; the next attempt may succeed and we avoid forcing
        # the user through an interactive reauth for a recoverable error.
        false
      end

      def other_tokens_stored?(refused_refresh_token)
        ![refused_refresh_token, ""].include?(stored_refresh_token) && !stored_authorization.nil?
      rescue StandardError
        false
      end

      def stored_refresh_token
        tokens = @oauth.tokens
        return "" unless tokens.is_a?(Hash)

        (tokens["refresh_token"] || tokens[:refresh_token]).to_s
      end

      def capture_session_info(method, headers, body)
        return unless method.to_s == Methods::INITIALIZE

        # Faraday normalizes header names to lowercase.
        session_id = headers[SESSION_ID_HEADER.downcase]
        @session_id ||= session_id unless session_id.to_s.empty?
        result = body["result"] if body.is_a?(Hash)
        @protocol_version ||= result["protocolVersion"] if result.is_a?(Hash)
      end

      def clear_session
        # In this order: a start that reads the new mark then finds the session closed, and one that read the mark before
        # finds it replaced.
        @connected = false
        @session_mark = Object.new
        @session_id = nil
        @protocol_version = nil
        @server_info = nil
        @modern_client_info = nil
        @modern_capabilities = nil
        stop_listening
      end

      # Opens the standalone GET SSE listening stream on a background thread so server-to-client requests
      # can arrive while the main thread is blocked on its own request (e.g. a tools/call awaiting elicitation).
      # Like the TypeScript and Python SDK clients, the GET is fired without waiting for it to be established.
      #
      # `resume_listening` passes `reopening` and the `authorization` it read: nothing is started when the listener
      # that is the current one once the lock is held has sent that header already or was answered with 405,
      # or when there is none any more.
      def start_listening(reopening: false, authorization: nil)
        @listener_mutex.synchronize do
          session_mark = @session_mark
          current = @listener
          next if !connected? || current&.thread&.alive?
          next if reopening && (current.nil? || current.refused || current.authorization == authorization)

          listener = Listener.new
          listener.thread = Thread.new { listen_for_server_requests(listener) }
          @listener = listener

          # `close` takes no lock, since it may run in a signal handler, so it may have come in at any point since the mark was read,
          # and a `connect` may have followed it: the listener is then one of a session that has ended.
          unless @session_mark.equal?(session_mark)
            listener.thread.kill
            @listener = nil
          end
        end
      end

      # Reopens a listening stream that ended while the access token was another one: the listener cannot renew a token,
      # so it ends when the server keeps refusing an expired one. `send_request` calls this before every attempt, whoever
      # renewed the token (its own OAuth flow, or `Flow#finish!`), and before the request goes out, because the server may need
      # the stream to answer it (e.g. a tools/call awaiting elicitation).
      def resume_listening
        listener = @listener
        return if listener.nil? || listener.thread.alive? || listener.refused

        # Reading the token goes through the application's storage, so `close` may have run by the time it returns.
        authorization = session_headers["Authorization"]
        start_listening(reopening: true, authorization: authorization) if authorization != listener.authorization
      end

      def stop_listening
        listener = @listener
        @listener = nil
        listener&.thread&.kill
      end

      # A stream that closed gracefully, or that dropped after it carried event stream data, is retried indefinitely
      # after the server's `retry:` interval (SSE semantics), and resets the count of consecutive failures.
      # HTTP errors, connections that end or time out before any event stream data arrives, and answers to
      # server requests that cannot be delivered count, and stop the listener once they reach `MAX_RECONNECTION_ATTEMPTS`.
      # A 405 stops immediately without retrying, since it is the spec's answer from a server that offers no listening stream.
      def listen_for_server_requests(listener)
        # Whether an error raised at this point is the GET's own. One may also come from the POST that answers
        # a server request, which is made inside the GET although its stream did not drop, or from a token storage
        # that is reached over HTTP.
        get_pending = false
        stream = SSEStream.new(
          abortable: false,
          max_message_bytes: @max_message_bytes,
          on_request: lambda do |message|
            get_pending = false
            dispatch_server_request(message)
            get_pending = true
          end,
        )
        consecutive_failures = 0

        loop do
          begin
            get_pending = false
            listener_headers = session_headers
            listener.authorization = listener_headers["Authorization"]
            get_pending = true
            client.get("") do |request|
              request.headers.update(listener_headers)
              request.headers["Accept"] = SSE_ACCEPT_HEADER
              request.headers[LAST_EVENT_ID_HEADER] = stream.last_event_id if stream.last_event_id
              request.options.read_timeout = SSE_LISTENER_READ_TIMEOUT
              request.options.on_data = stream.on_data
            end

            consecutive_failures = 0
          rescue MessageTooLargeError
            # Reconnecting would let the server stream the same over-limit event again, so stop listening instead of retrying.
            break
          rescue Faraday::Error => e
            if e.response&.dig(:status) == 405
              listener.refused = true if get_pending
              break
            end

            if stream.received_data? && get_pending
              consecutive_failures = 0
            else
              consecutive_failures += 1

              break if consecutive_failures >= MAX_RECONNECTION_ATTEMPTS
            end
          end

          stream.reset_parser!

          sleep(reconnection_delay_seconds(stream))
        end
      end

      # The reconnection delay in seconds: the server's `retry:` value when it sent one and
      # the default otherwise, never shortened, raised to `MIN_RECONNECTION_DELAY_MS` when the server
      # asked for less than that. A `retry:` that is negative or not a run of digits is not a value at all;
      # the SSE parser drops it, so those arrive here as the default rather than as something to guard.
      def reconnection_delay_seconds(stream)
        delay_ms = stream.retry_ms || DEFAULT_RECONNECTION_DELAY_MS

        [delay_ms, MIN_RECONNECTION_DELAY_MS].max / 1000.0
      end

      # Seconds left before `deadline`, floored just above zero so a budget consumed down to the last instant
      # still asks the adapter for a timeout rather than for "no timeout".
      def remaining_reconnection_budget(deadline)
        [deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0.001].max
      end

      # Runs a request on the transport's connection and, when Faraday raises, replaces the values of the `Authorization` header
      # and of the headers the application set on the connection in the request the exception retains, so the exception that becomes
      # `RequestHandlerError#original_error` (and its `cause`) does not print a bearer token or an API key through `inspect`.
      def redacting_request_headers
        yield
      rescue Faraday::Error => e
        redacted = RedactedRequest.url_redacted(RedactedRequest.headers_redacted(e, application_header_names))
        redacted = RedactedRequest.peer_text_redacted(redacted)
        raise if redacted.equal?(e)

        raise redacted, cause: nil
      end

      def application_header_names
        @client ? @client.headers.keys - ["Accept", "User-Agent"] : []
      end

      def require_faraday!
        require "faraday"
      rescue LoadError
        raise LoadError, "The 'faraday' gem is required to use the MCP client HTTP transport. " \
          "Add it to your Gemfile: gem 'faraday', '>= 2.0'. " \
          "See https://rubygems.org/gems/faraday for more details."
      end

      # The JSON-RPC error a 2026-07-28 server sends as the body of a 400 or a 404, to be returned as the response
      # of the request. `nil` when the body is not such an error for this request, which leaves the status to speak.
      def modern_error_response(stream, error, request_id)
        return unless modern? && request_id

        text = stream && !stream.buffer.empty? ? stream.buffer : error_response_body(error)
        body = text.is_a?(String) ? JSON.parse(text) : text
        return unless body.is_a?(Hash) && JsonRpcHandler.valid_version?(body["jsonrpc"]) && !body.key?("result")
        return unless body["error"].is_a?(Hash) && body["error"]["code"].is_a?(Integer)

        # A server that refused the request before it read the id answers with `null`, or with no id.
        return unless body["id"].nil? || body["id"] == request_id

        body
      rescue JSON::ParserError, EncodingError
        nil
      end

      # A middleware raises with the response as a Hash; a customizer's may hand over the `Faraday::Response` itself.
      def error_response_body(error)
        response = error.response
        return response[:body] if response.is_a?(Hash)

        response.body if response.respond_to?(:body)
      end

      # Determines the logical JSON-RPC body of the exchange after the POST stream finished
      # (or was aborted because the response already arrived). A notification (no `request_id`) awaits
      # no response, so any success status acknowledges it, as it does for the TypeScript and Python clients,
      # which check the content type of a response only for a request; the spec has the server answer
      # a notification with 202, but a server answering with another 2xx is accepted as well.
      def resolve_response_body(stream, response, request_id, method, params, renewals)
        return stream.response if stream.response

        # 202 Accepted is the server's ACK for a JSON-RPC notification or response; no body is expected.
        # https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#sending-messages-to-the-server
        return if response.status == 202

        content_type = response.headers["Content-Type"]

        case content_type
        when EVENT_STREAM_TYPE
          # Nothing was parsed during streaming: either the adapter does not support `on_data`
          # (the whole body sits in `response.body`) or Faraday did not pass `env` to `on_data`
          # (Faraday < 2.1; the SSE chunks sit in `buffer`). Parse whichever holds the body.
          unless stream.primed?
            stream.ingest_pending!(response.body)
            return stream.response if stream.response
          end

          # A stream that ends without a response has acknowledged a notification; there is nothing to resume for.
          return if request_id.nil? && response.success?

          # Only the initialize lifecycle supports resuming a primed stream via GET (SEP-1699).
          return await_response_after_disconnect(stream, method, params, renewals) if stream.primed? && !modern?

          raise RequestHandlerError.new(
            "No valid JSON-RPC response found in SSE stream",
            { method: method, params: params },
            error_type: :parse_error,
          )
        when JSON_TYPE
          return parse_json_buffer(stream.buffer, method, params) unless stream.buffer.empty?

          # Adapters without `on_data` support deliver the body via `response.body`; a JSON middleware
          # added by the Faraday customizer may have parsed it already.
          response.body.is_a?(String) ? parse_json_buffer(response.body, method, params) : response.body
        else
          return if request_id.nil? && response.success?

          raise RequestHandlerError.new(
            "Unsupported Content-Type: #{content_type.inspect}. Expected application/json or text/event-stream.",
            { method: method, params: params },
            error_type: :unsupported_media_type,
          )
        end
      end

      # Answers a server-to-client request received on an SSE stream by invoking the handler registered via
      # `on_server_request` and POSTing its return value back as a JSON-RPC response; the server ACKs with
      # 202 Accepted. Requests without a registered handler are answered with a "method not found" error.
      # A handler may raise `ServerRequestError` to answer with a specific JSON-RPC error code
      # (e.g. `-1` for a rejected sampling request); any other error is answered with an "internal error".
      # In every case the server is not left waiting, matching how the TypeScript and Python SDKs convert handler
      # failures into JSON-RPC error responses.
      def dispatch_server_request(message)
        send_client_response(response_to_server_request(message))
      end

      def response_to_server_request(message)
        handler = @server_request_handlers[message["method"]]
        if handler
          begin
            {
              jsonrpc: JsonRpcHandler::Version::V2_0,
              id: message["id"],
              result: handler.call(message["params"] || {}),
            }
          rescue ServerRequestError => e
            {
              jsonrpc: JsonRpcHandler::Version::V2_0,
              id: message["id"],
              error: { code: e.code, message: e.message },
            }
          rescue StandardError => e
            warn("MCP::Client::HTTP: error handling #{message["method"]} request: #{e.class}: #{e.message.dump}")
            {
              jsonrpc: JsonRpcHandler::Version::V2_0,
              id: message["id"],
              error: {
                code: JsonRpcHandler::ErrorCode::INTERNAL_ERROR,
                message: "Internal error",
              },
            }
          end
        elsif message["method"] == MCP::Methods::PING && (message["id"].is_a?(String) || message["id"].is_a?(Numeric))
          # The ping receiver "MUST respond promptly with an empty response" (MCP ping utility),
          # so an unhandled ping is answered with the empty result rather than Method not found.
          # A JSON-RPC id is a String or a Number; the reference SDKs reject other shapes at
          # schema validation, so a ping carrying one falls through to Method not found instead.
          # The default lives here instead of in `@server_request_handlers`, whose `any?` opens
          # the GET listening stream on connect: a built-in pong must not change listener behavior.
          # A handler registered via `on_server_request("ping")` still wins through the branch above.
          {
            jsonrpc: JsonRpcHandler::Version::V2_0,
            id: message["id"],
            result: {},
          }
        else
          {
            jsonrpc: JsonRpcHandler::Version::V2_0,
            id: message["id"],
            error: {
              code: JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND,
              # A name that is not valid UTF-8 cannot be written as JSON.
              message: "Method not found: #{message["method"].to_s.scrub}",
            },
          }
        end
      end

      def send_client_response(response, headers = nil)
        post_client_response(response, headers)
      rescue JSON::GeneratorError => e
        # What a handler returned cannot be written as JSON. The server is answered as for a handler that raises,
        # and the request this stream belongs to goes on: it was sent, so it must not look as if it had failed to be.
        warn("MCP::Client::HTTP: the answer to a server request cannot be written as JSON: #{e.class}")
        begin
          post_client_response(
            {
              jsonrpc: JsonRpcHandler::Version::V2_0,
              id: response[:id],
              error: { code: JsonRpcHandler::ErrorCode::INTERNAL_ERROR, message: "Internal error" },
            },
            headers,
          )
        rescue JSON::GeneratorError
          # The id itself cannot be written, so there is no answer to give.
          nil
        end
      end

      def post_client_response(response, headers)
        redacting_request_headers do
          client.post("", response, headers || session_headers) { |req| req.options.on_data = bounded_on_data }
        end
      end

      # Counts discarded response bytes without parsing the body, whatever its content type.
      def bounded_on_data
        received_bytes = 0

        proc do |chunk, _received_bytes, _env|
          received_bytes += chunk.bytesize

          if received_bytes > @max_message_bytes
            raise MessageTooLargeError, "Server response body exceeds #{@max_message_bytes} bytes"
          end
        end
      end

      def parse_json_buffer(buffer, method, params)
        return if buffer.empty?

        JSON.parse(buffer)
      rescue JSON::ParserError => e
        raise RequestHandlerError.new(
          "Failed to parse JSON response: #{e.message}",
          { method: method, params: params },
          error_type: :parse_error,
        )
      end

      # A response is a JSON object whose `jsonrpc` is exactly "2.0". No body at all (202, or an empty 200)
      # is not a message and is left to the caller as before; a JSON `null` body parses to the same `nil`.
      # The received value is left out of the message because it can be any JSON value.
      def reject_invalid_response!(body, method, params)
        return if body.nil?
        return if body.is_a?(Hash) && JsonRpcHandler.valid_version?(body["jsonrpc"])

        raise RequestHandlerError.new(
          'Server response is not a valid JSON-RPC 2.0 message: "jsonrpc" must be "2.0"',
          { method: method, params: params },
          error_type: :parse_error,
        )
      end

      # SEP-1699 resumability: the SSE stream ended after a priming event without delivering the response,
      # because the server closed it or because of a network failure, which `error` then holds. Either way
      # wait the `retry:` interval the server asked for (default 1000ms), then reconnect with
      # a GET carrying `Last-Event-ID` so the server can replay the pending response on
      # the standalone stream. Mirrors the TypeScript SDK's `StreamableHTTPClientTransport`
      # reconnection and the Python SDK's `_handle_reconnection` (including its 2-attempt cap).
      # An attempt that fails to connect, drops, times out, or is answered with a 5xx is spent like one whose stream
      # ends without the response; a 4xx is the server's answer and ends the request.
      #
      # This runs on the caller's thread, so the attempts are bounded by `max_reconnection_wait` as well as
      # by their count: the deadline gates each wait, and what is left of it becomes the read timeout of
      # the resumed stream. A delay that would run past the deadline is never shortened: the client stops
      # reconnecting instead, so the server's `retry:` is honored in full or not acted on at all.
      # https://github.com/modelcontextprotocol/modelcontextprotocol/issues/1699
      def await_response_after_disconnect(stream, method, params, renewals, error = nil)
        stream.abortable = true
        # A renewal starts the budget anew: a user may sign in during one, which is not time spent on reconnecting.
        deadlines = Hash.new { |hash, count| hash[count] = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @max_reconnection_wait }
        gave_up_waiting = false

        MAX_RECONNECTION_ATTEMPTS.times do
          delay = reconnection_delay_seconds(stream)
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) + delay > deadlines[renewals.size]
            gave_up_waiting = true
            break
          end

          sleep(delay)

          last_event_id = stream.last_event_id
          retry_ms = stream.retry_ms

          stream.restart_from(last_event_id, retry_ms)

          reconnect_response = begin
            repeating_when_refused(method, params, renewals) do |repeated, headers|
              stream.restart_from(last_event_id, retry_ms) if repeated

              # Bound the resumed stream's idle time by what is left of the budget, rather than leaving it to
              # whatever the Faraday adapter defaults to. `listen_for_server_requests` guards its own GET the same way;
              # without this, a caller-supplied adapter with no default read timeout would let a server hold
              # the connection open past the budget by simply sending nothing.
              read_timeout = remaining_reconnection_budget(deadlines[renewals.size])

              redacting_request_headers do
                client.get("") do |req|
                  req.headers.update(headers)
                  req.headers["Accept"] = SSE_ACCEPT_HEADER
                  req.headers[LAST_EVENT_ID_HEADER] = last_event_id if last_event_id
                  req.options.read_timeout = read_timeout
                  req.options.open_timeout = [req.options.open_timeout || req.options.timeout || 60, read_timeout].min
                  req.options.on_data = stream.on_data
                end
              end
            end
          rescue StreamAbort
            # The awaited response arrived on the reconnected stream.
            nil
          rescue Faraday::ConnectionFailed, Faraday::SSLError, Faraday::ServerError => e
            # `Faraday::ServerError` includes `Faraday::TimeoutError`. An answer to a server request that could not be
            # delivered ends the request: the server would wait for it on every stream resumed after.
            raise if stream.answering?

            error = e
            next
          end

          # Same fallback as `resolve_response_body` for adapters that do not stream via `on_data`.
          if reconnect_response && stream.response.nil?
            stream.ingest_pending!(reconnect_response.body)
          end

          return stream.response if stream.response
        end

        reason = if gave_up_waiting
          "the reconnection delay would exceed the #{@max_reconnection_wait} second reconnection budget"
        else
          "#{MAX_RECONNECTION_ATTEMPTS} reconnection attempts"
        end
        ending = error ? "The SSE stream ended" : "Server closed the SSE stream"

        raise(
          RequestHandlerError.new(
            "#{ending} without a response for #{method} after #{reason}",
            { method: method, params: params },
            error_type: :internal_error,
            original_error: error,
          ),
          cause: error,
        )
      end
    end
  end
end
