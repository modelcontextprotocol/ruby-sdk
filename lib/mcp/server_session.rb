# frozen_string_literal: true

require_relative "cancellation"
require_relative "client_capabilities"
require_relative "methods"

module MCP
  # Holds per-connection state for a single client session.
  # Created by the transport layer; delegates request handling to the shared `Server`.
  class ServerSession
    ERAS = [:legacy, :modern].freeze

    # A form holds a few fields, so this is only a bound on what validating a reply can cost.
    MAX_ELICITATION_CONTENT_ELEMENTS = Configuration::DEFAULT_MAX_TOOL_CALL_ARGUMENT_ELEMENTS
    private_constant :MAX_ELICITATION_CONTENT_ELEMENTS

    attr_reader :session_id, :client, :logging_message_notification, :protocol_version

    # Connection-era lock of the dual-era serving model (SEP-2575): `nil` until the first era-distinctive message succeeds,
    # then `:legacy` or `:modern` for the connection's lifetime. Modern-era transports construct their per-request sessions
    # with `era: :modern` up front.
    attr_reader :era

    def initialize(server:, transport:, session_id: nil, era: nil)
      validate_era!(era) if era

      @server = server
      @transport = transport
      @session_id = session_id
      @era = era
      @client = nil
      @client_capabilities = nil
      @logging_message_notification = nil
      @protocol_version = nil
      @incoming_cancelled = false
      @incoming_cancel_reason = nil
      @in_flight = {}
      @in_flight_mutex = Mutex.new
      @last_request_finished_at = nil
      @initialized = false
    end

    # Whether `initialize` has already completed for this session.
    def initialized?
      @initialized
    end

    # Called by `Server#init` after a successful `initialize` response, so subsequent
    # `initialize` requests on the same session can be rejected per MCP spec
    # (the initialization phase MUST be the first interaction).
    def mark_initialized!(protocol_version: nil)
      @initialized = true
      @protocol_version = protocol_version
      # A successful `initialize` is the legacy-distinctive message of the dual-era serving model (SEP-2575),
      # so it also locks the connection era.
      @era ||= :legacy
    end

    # One-shot era lock. Locking the already-locked era is a no-op; flipping an established era raises,
    # because a connection can never change eras.
    def lock_era!(era)
      validate_era!(era)
      return if @era == era
      raise "Session era already locked to #{@era}" if @era

      @era = era
    end

    # Registers a `Cancellation` token for an in-flight request, or returns `nil` when `request_id` is already in flight.
    # The request id is the only key that routes request-scoped notifications, server-to-client requests,
    # and `notifications/cancelled` back to the request that caused them, so a second live request under the same id
    # has no destination of its own. Rather than let the newcomer displace the registration, report the collision
    # and leave the first request intact; the caller turns that into an Invalid Request.
    #
    # Once `cancel_all_incoming` has run, the token comes back already cancelled with its reason and is not tracked:
    # a transport can hand a request to a session it is ending, and that request must not outlive the session.
    def register_in_flight(request_id)
      return if request_id.nil?

      # Looked up on each report rather than here: the reporter can be replaced while the request is in flight.
      reporter = ->(exception, context) { @server.configuration.exception_reporter.call(exception, context) }
      cancellation = Cancellation.new(request_id: request_id, exception_reporter: reporter)
      cancel_reason = nil
      admission = @in_flight_mutex.synchronize do
        if @incoming_cancelled
          cancel_reason = @incoming_cancel_reason
          :cancelled
        elsif @in_flight.key?(request_id)
          nil
        else
          @in_flight[request_id] = cancellation
          :registered
        end
      end

      cancellation.cancel(reason: cancel_reason) if admission == :cancelled
      cancellation if admission
    end

    # Removes an in-flight registration. Passing the `Cancellation` that `register_in_flight` returned removes
    # the entry only while it is still that one, so a request can never evict a registration it does not own.
    def unregister_in_flight(request_id, cancellation: nil)
      return if request_id.nil?

      @in_flight_mutex.synchronize do
        next if cancellation && !@in_flight[request_id].equal?(cancellation)

        @last_request_finished_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) if @in_flight.delete(request_id)
      end
    end

    # What a transport needs to tell whether the session is idle, read in one step so the two cannot disagree:
    # whether a request is still in flight, and the monotonic clock reading at which the last one finished
    # (`nil` when none has).
    #
    # @api private
    def in_flight_activity
      @in_flight_mutex.synchronize { [!@in_flight.empty?, @last_request_finished_at] }
    end

    # Whether `request_id` is currently in flight, so a transport can refuse a colliding request
    # before registering any state of its own for it.
    def in_flight?(request_id)
      !lookup_in_flight(request_id).nil?
    end

    def lookup_in_flight(request_id)
      @in_flight_mutex.synchronize { @in_flight[request_id] }
    end

    # Flips the `Cancellation` for a matching in-flight request received from the peer.
    # Silently ignores unknown IDs per MCP spec (cancellation utilities, item 5).
    def cancel_incoming(request_id:, reason: nil)
      cancellation = lookup_in_flight(request_id)
      cancellation&.cancel(reason: reason)
    end

    # Flips the `Cancellation` of every request still in flight, for a transport ending the session they belong to:
    # their handlers observe it as they would `notifications/cancelled`, and their responses are suppressed the same way.
    # Requests registered afterwards are cancelled as they register. The cancellations run outside the registry lock,
    # since each fires its `on_cancel` hooks synchronously. One that raises does not keep the rest from being cancelled:
    # the first error is raised once all of them are.
    def cancel_all_incoming(reason: nil)
      cancellations = @in_flight_mutex.synchronize do
        @incoming_cancelled = true
        @incoming_cancel_reason = reason
        @in_flight.values
      end

      first_error = nil

      cancellations.each do |cancellation|
        cancellation.cancel(reason: reason)
      rescue StandardError => e
        first_error ||= e
      end

      raise first_error if first_error
    end

    # Sends `notifications/cancelled` to the peer for a previously-issued request.
    # Also unblocks any transport-level `send_request` waiting on a response for `request_id`.
    def cancel_request(request_id:, reason: nil)
      send_peer_cancellation(nested_request_id: request_id, reason: reason)
    end

    # Accepts the request either as a positional Hash or as bare keyword arguments (`session.handle(jsonrpc: "2.0", ...)`),
    # a calling style that predates this method having keyword parameters. `auth_info:` is honored only alongside a positional request:
    # in the bare-keyword style every keyword belongs to the request body, and the body is attacker-authored JSON,
    # so a captured `auth_info` keyword is folded back into the request rather than trusted as a verified credential.
    def handle(request = nil, auth_info: nil, **request_keywords)
      if request.nil?
        request = request_keywords
        request[:auth_info] = auth_info unless auth_info.nil?
        auth_info = nil
      end

      @server.handle(request, session: self, auth_info: auth_info)
    end

    def handle_json(request_json, auth_info: nil)
      @server.handle_json(request_json, session: self, auth_info: auth_info)
    end

    # Called by `Server#init` during the initialization handshake.
    def store_client_info(client:, capabilities: nil)
      @client = client
      @client_capabilities = capabilities
    end

    # Called by `Server#configure_logging_level`.
    def configure_logging(logging_message_notification)
      @logging_message_notification = logging_message_notification
    end

    # Returns per-session client capabilities, falling back to global.
    def client_capabilities
      @client_capabilities || @server.client_capabilities
    end

    # Sends a `roots/list` request scoped to this session.
    #
    # Per SEP-2260, the request must be associated with an originating client
    # request; prefer `server_context.list_roots` inside a handler, which stamps
    # the association automatically.
    # @deprecated MCP Roots (`roots/list` and
    #   `notifications/roots/list_changed`) is deprecated as of MCP protocol
    #   version 2026-07-28 (SEP-2577). Use tool parameters, resource URIs,
    #   server configuration, or environment variables instead.
    def list_roots(related_request_id: nil, timeout: nil)
      warn_unassociated_request(__method__, related_request_id)

      unless ClientCapabilities.value(client_capabilities, :roots)
        raise "Client does not support roots."
      end

      send_to_transport_request(Methods::ROOTS_LIST, nil, related_request_id: related_request_id, timeout: timeout)
    end

    # Sends a `ping` request scoped to this session.
    def ping(related_request_id: nil, timeout: nil)
      result = send_to_transport_request(Methods::PING, nil, related_request_id: related_request_id, timeout: timeout)
      raise Server::ValidationError, "Response validation failed: invalid `result`" unless result.is_a?(Hash)

      result
    end

    # Sends a `sampling/createMessage` request scoped to this session.
    #
    # Per SEP-2260, the request must be associated with an originating client
    # request; prefer `server_context.create_sampling_message` inside a handler,
    # which stamps the association automatically.
    # @deprecated MCP Sampling (`sampling/createMessage`) is deprecated as of
    #   MCP protocol version 2026-07-28 (SEP-2577). Use direct LLM provider
    #   APIs instead.
    def create_sampling_message(related_request_id: nil, timeout: nil, **kwargs)
      warn_unassociated_request(__method__, related_request_id)

      params = @server.build_sampling_params(client_capabilities, **kwargs)
      send_to_transport_request(
        Methods::SAMPLING_CREATE_MESSAGE,
        params,
        related_request_id: related_request_id,
        timeout: timeout,
      )
    end

    # Sends an `elicitation/create` request (form mode) scoped to this session.
    #
    # Per SEP-2260, the request must be associated with an originating client
    # request; prefer `server_context.create_form_elicitation` inside a handler,
    # which stamps the association automatically.
    def create_form_elicitation(message:, requested_schema:, related_request_id: nil, timeout: nil)
      warn_unassociated_request(__method__, related_request_id)

      unless ClientCapabilities.elicitation?(client_capabilities, :form)
        # A client that declared the capability without form mode is told which mode is missing.
        if ClientCapabilities.value(client_capabilities, :elicitation).is_a?(Hash)
          raise "Client does not support form mode elicitation. " \
            "The client must declare the `elicitation.form` capability, or `elicitation` without a mode, during initialization."
        end

        raise "Client does not support elicitation. " \
          "The client must declare the `elicitation` capability during initialization."
      end

      params = { mode: "form", message: message, requestedSchema: requested_schema }
      send_to_transport_request(
        Methods::ELICITATION_CREATE,
        params,
        related_request_id: related_request_id,
        timeout: timeout,
      )
    end

    # Sends an `elicitation/create` request (URL mode) scoped to this session.
    #
    # Per SEP-2260, the request must be associated with an originating client
    # request; prefer `server_context.create_url_elicitation` inside a handler,
    # which stamps the association automatically.
    def create_url_elicitation(message:, url:, elicitation_id:, related_request_id: nil, timeout: nil)
      warn_unassociated_request(__method__, related_request_id)

      unless ClientCapabilities.elicitation?(client_capabilities, :url)
        raise "Client does not support URL mode elicitation. " \
          "The client must declare the `elicitation.url` capability during initialization."
      end

      params = { mode: "url", message: message, url: url, elicitationId: elicitation_id }
      send_to_transport_request(
        Methods::ELICITATION_CREATE,
        params,
        related_request_id: related_request_id,
        timeout: timeout,
      )
    end

    # Sends an embedded SEP-2322 `inputRequests` entry as a real server-to-client request on the legacy wire,
    # for the server's dual-era fulfilment shim.
    # The entry is forwarded verbatim - per the spec, clients treat each entry exactly like the equivalent
    # standalone request - and stays associated with the originating client request per SEP-2260.
    # Returns the client's result.
    def fulfill_input_request(method, params, related_request_id:)
      send_to_transport_request(method, params, related_request_id: related_request_id)
    end

    # Sends `notifications/cancelled` to the peer for a nested server-to-client request
    # that was started inside a now-cancelled parent request. `related_request_id`
    # is the parent request id so the notification is routed to the same stream
    # (e.g. the parent's POST response stream on `StreamableHTTPTransport`) rather than
    # the GET SSE stream.
    def send_peer_cancellation(nested_request_id:, related_request_id: nil, reason: nil)
      params = { requestId: nested_request_id }
      params[:reason] = reason if reason

      # A notification that cannot be sent must not keep the local `send_request` waiting until its timeout.
      begin
        send_to_transport(Methods::NOTIFICATIONS_CANCELLED, params, related_request_id: related_request_id)
      rescue => e
        @server.configuration.exception_reporter.call(e, { notification: "cancelled", request_id: nested_request_id })
      end

      if @transport.respond_to?(:cancel_pending_request)
        @transport.cancel_pending_request(nested_request_id, reason: reason)
      end
    rescue => e
      @server.configuration.exception_reporter.call(e, { notification: "cancelled", request_id: nested_request_id })
    end

    # Sends an elicitation complete notification scoped to this session.
    # The 2026-07-28 revision removed the notification.
    def notify_elicitation_complete(elicitation_id:)
      return false if @era == :modern

      send_to_transport(Methods::NOTIFICATIONS_ELICITATION_COMPLETE, { elicitationId: elicitation_id })
    rescue => e
      @server.configuration.exception_reporter.call(e, { notification: "elicitation_complete" })
    end

    # Sends a resource updated notification to this session only.
    def notify_resources_updated(uri:)
      send_to_transport(Methods::NOTIFICATIONS_RESOURCES_UPDATED, { "uri" => uri })
    rescue => e
      @server.configuration.exception_reporter.call(e, { notification: "resources_updated" })
    end

    # Sends a progress notification to this session only.
    def notify_progress(progress_token:, progress:, total: nil, message: nil, related_request_id: nil)
      params = {
        "progressToken" => progress_token,
        "progress" => progress,
        "total" => total,
        "message" => message,
      }.compact

      send_to_transport(Methods::NOTIFICATIONS_PROGRESS, params, related_request_id: related_request_id)
    rescue => e
      @server.configuration.exception_reporter.call(e, { notification: "progress" })
    end

    # Sends a log message notification to this session only.
    # @deprecated MCP Logging (`logging/setLevel` and `notifications/message`)
    #   is deprecated as of MCP protocol version 2026-07-28 (SEP-2577).
    #   Use stderr or OpenTelemetry instead.
    def notify_log_message(data:, level:, logger: nil, related_request_id: nil)
      # In the modern lifecycle, log delivery is authorized per request through the `_meta` envelope's `logLevel` member
      # (applied via `configure_logging`); without it no `notifications/message` is sent, and the server-wide level
      # does not apply (SEP-2575).
      effective_logging = if @era == :modern
        @logging_message_notification
      else
        @logging_message_notification || @server.logging_message_notification
      end

      return unless effective_logging&.should_notify?(level)

      params = { "data" => data, "level" => level }
      params["logger"] = logger if logger

      send_to_transport(Methods::NOTIFICATIONS_MESSAGE, params, related_request_id: related_request_id)
    rescue => e
      @server.configuration.exception_reporter.call(e, { notification: "log_message" })
    end

    # Closes the SSE connection of the request `related_request_id` without ending the request (SEP-1699), so
    # the client polls the stream by reconnecting with `Last-Event-ID`; prefer `server_context.close_sse_stream`
    # inside a handler, which names the current request. Returns `false` on a transport without resumable streams.
    def close_sse_stream(related_request_id:)
      return false unless @transport.respond_to?(:close_sse_stream)

      @transport.close_sse_stream(@session_id, related_request_id)
    end

    # Closes the session's standalone GET stream the same way.
    def close_standalone_sse_stream
      return false unless @transport.respond_to?(:close_standalone_sse_stream)

      @transport.close_standalone_sse_stream(@session_id)
    end

    private

    def validate_era!(era)
      raise ArgumentError, "era must be one of #{ERAS.inspect}" unless ERAS.include?(era)
    end

    # Forwards `send_notification` to the transport with only the kwargs the transport's method signature
    # actually accepts. Custom transports that implement the abstract `send_notification(method, params = nil)`
    # contract continue to work unchanged; bundled transports that declare `session_id:` / `related_request_id:`
    # receive the session-scoped routing information.
    def send_to_transport(method, params, related_request_id: nil)
      kwargs = {
        session_id: @session_id,
        related_request_id: related_request_id,
      }.compact

      forward_to_transport(@transport.method(:send_notification), method, params, kwargs)
    end

    # Forwards `send_request` to the transport with only the kwargs the transport's method signature
    # actually accepts. Custom transports that implement the abstract `send_request(method, params = nil)`
    # contract continue to work; bundled transports that declare `session_id:` / `related_request_id:` /
    # `parent_cancellation:` / `server_session:` receive the nested-cancellation plumbing.
    # When `related_request_id` names an in-flight request, its `Cancellation` token is looked up
    # so that cancelling the parent also cancels this nested server-to-client request.
    def send_to_transport_request(method, params, related_request_id: nil, timeout: nil)
      parent_cancellation = related_request_id ? lookup_in_flight(related_request_id) : nil

      kwargs = {
        session_id: @session_id,
        related_request_id: related_request_id,
        parent_cancellation: parent_cancellation,
        server_session: self,
        timeout: timeout,
      }.compact

      result = forward_to_transport(@transport.method(:send_request), method, params, kwargs)
      validate_elicitation_result!(result, params || {}) if method == Methods::ELICITATION_CREATE
      result
    end

    # Validate before returning to a handler or replaying a legacy input_required result.
    def validate_elicitation_result!(result, params)
      raise Server::ValidationError, "Response validation failed: invalid `result`" unless result.is_a?(Hash)

      action = result[:action] || result["action"]
      raise Server::ValidationError, "Response validation failed: invalid `action`" unless ["accept", "decline", "cancel"].include?(action)
      return unless action == "accept"
      return if (params[:mode] || params["mode"]) == "url"

      requested_schema = params[:requestedSchema] || params["requestedSchema"]
      return unless requested_schema

      content = result.fetch(:content) { result["content"] }
      return if content.nil?

      if JsonElements.exceed?(content, MAX_ELICITATION_CONTENT_ELEMENTS)
        raise Server::ValidationError, "Response validation failed: `content` contains more than the maximum of #{MAX_ELICITATION_CONTENT_ELEMENTS} elements"
      end

      Tool::OutputSchema.new(requested_schema).validate_result(content)
    rescue Tool::OutputSchema::ValidationError => e
      raise Server::ValidationError, "Response validation failed: #{e.message}"
    end

    # Calls `transport_method(method, params, **supported)` where `supported` contains only the keys
    # the transport's method signature accepts. This keeps bundled transports (which declare the new kwargs)
    # working while preserving compatibility with custom transports that implement only the abstract
    # `(method, params = nil)` contract.
    def forward_to_transport(transport_method, method, params, kwargs)
      parameters = transport_method.parameters
      accepts_keyrest = parameters.any? { |type, _| type == :keyrest }
      supported = if accepts_keyrest
        kwargs
      else
        allowed = parameters.filter_map { |type, name| name if type == :key || type == :keyreq }
        kwargs.slice(*allowed)
      end

      # Always splat `**supported` even when empty: on Ruby 2.7 the bare `transport_method.call(method, params)`
      # form would let the trailing `params` Hash be auto-promoted to keyword arguments when the receiver
      # accepts `**kwargs`, breaking handlers that rely on `params` arriving as a positional Hash.
      # The explicit splat suppresses that conversion and is a no-op when `supported` is empty.
      transport_method.call(method, params, **supported)
    end

    # Per SEP-2260, servers MUST send `roots/list`, `sampling/createMessage`, and `elicitation/create` only
    # in association with an originating client request (`ping` is exempt). A request without `related_request_id:` is
    # delivered on the standalone GET stream by the Streamable HTTP transport, which the 2026-07-28 spec forbids;
    # warn so callers migrate to the `server_context` helpers before this becomes an error.
    # https://github.com/modelcontextprotocol/modelcontextprotocol/pull/2260
    def warn_unassociated_request(method_name, related_request_id)
      return if related_request_id

      warn(
        "Calling `ServerSession##{method_name}` without `related_request_id:` is deprecated (SEP-2260): " \
          "server-to-client #{method_name} requests must be associated with an originating client request. " \
          "Use `server_context.#{method_name}` inside a handler, or pass `related_request_id:` explicitly.",
        uplevel: 2,
      )
    end
  end
end
