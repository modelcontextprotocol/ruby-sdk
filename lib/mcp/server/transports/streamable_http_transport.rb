# frozen_string_literal: true

require "json"
require "set"
require "timeout"
require_relative "../../duration"
require_relative "../../result_type"
require_relative "../../tasks"
require_relative "../../transport"
require_relative "../subscription_bus"

# This file is autoloaded only when `StreamableHTTPTransport` is referenced,
# so the `rack` dependency does not affect `StdioTransport` users.
begin
  require "rack"
rescue LoadError
  raise LoadError, "The 'rack' gem is required to use the StreamableHTTPTransport. " \
    "Add it to your Gemfile: gem 'rack'"
end

module MCP
  class Server
    module Transports
      class StreamableHTTPTransport < Transport
        class InvalidJsonError < StandardError; end

        # `x-accel-buffering: no` tells reverse proxies (nginx and friends) not to buffer the response,
        # which the spec asks of every SSE stream: a buffering proxy holds events back instead of
        # delivering them as they are written, and on a long-lived `subscriptions/listen` stream that
        # also swallows the keepalive frames a dropped peer would otherwise be detected by.
        # The TypeScript and Python SDKs send it on their SSE responses for the same reason.
        #
        # `no-transform` keeps `Rack::Deflater` from calling `each` on a streaming body, which has only `call`.
        SSE_HEADERS = {
          "content-type" => "text/event-stream",
          "cache-control" => "no-cache, no-transform",
          "connection" => "keep-alive",
          "x-accel-buffering" => "no",
        }.freeze

        # Secure defaults for stateful mode. Without a finite idle timeout, sessions live until an explicit client DELETE,
        # so an unauthenticated `initialize` flood retains unbounded `ServerSession` objects until memory is exhausted.
        # These defaults expire idle sessions and cap the concurrent count, like the C# SDK (the only reference SDK that
        # hardens this by default, with a 2h idle timeout and a 10k idle-session count). One difference: at the cap this transport
        # rejects a new `initialize` with 503 (after reclaiming any already-expired slots), whereas the C# SDK evicts
        # the oldest idle session. Rejecting keeps established sessions stable and avoids evicting a legitimate idle session on
        # an attacker's behalf, at the cost of refusing new sessions while genuinely full. Pass `session_idle_timeout: nil` to
        # opt out of expiry and `max_sessions: nil` to opt out of the cap.
        DEFAULT_SESSION_IDLE_TIMEOUT = 1800
        DEFAULT_MAX_SESSIONS = 10_000

        # Cap on concurrent `subscriptions/listen` streams (SEP-2575). Each stream holds an open SSE connection
        # for its lifetime, so without a bound an unauthenticated client can retain unbounded connections,
        # like the session-flood case `DEFAULT_MAX_SESSIONS` guards. A listen request past the cap is rejected with HTTP 503;
        # pass `max_listen_subscriptions: nil` to opt out.
        DEFAULT_MAX_LISTEN_SUBSCRIPTIONS = 1_000

        # Bound on the bytes of resource URIs one `subscriptions/listen` request may name in `resourceSubscriptions`
        # (the sum of their byte lengths after duplicates are dropped). The URIs are held for the life of the stream,
        # so without a bound each stream could retain a request body's worth of URIs and the retained total would be
        # `max_listen_subscriptions` times `max_request_bytes`. 64 KiB names about a thousand ordinary URIs;
        # pass `max_resource_subscription_bytes: nil` to opt out. The specification sets no limit, nor do the TypeScript
        # and Python SDKs; this is the same kind of local safety limit as `max_request_bytes`.
        DEFAULT_MAX_RESOURCE_SUBSCRIPTION_BYTES = 64 * 1024

        # Bound on the number of distinct resource URIs one `subscriptions/listen` request may name. A byte bound does
        # not tightly bound the memory a stream keeps, since each retained URI carries a fixed per-object cost however
        # short it is, so the count is bounded as well. Like `MAX_JSON_NESTING`, it is a structural limit applied
        # whatever `max_resource_subscription_bytes` is, including `nil`.
        MAX_RESOURCE_SUBSCRIPTION_URIS = 1_024

        # Bound on the number of distinct task ids one `subscriptions/listen` request may name in `taskIds` (SEP-2663),
        # for the same reason.
        MAX_TASK_ID_SUBSCRIPTIONS = 1_024

        # Distinguishes "argument omitted, apply the secure default" from an explicit `nil` (opt out of expiry).
        UNSET_IDLE_TIMEOUT = Object.new.freeze
        private_constant :UNSET_IDLE_TIMEOUT

        HOST_HEADER = /\A(?:\[([^\]:]*:[^\]]*)\]|([^:]+))(?::\d*)?\z/.freeze
        private_constant :HOST_HEADER

        # Default deadline in seconds for a server-to-client request (sampling, elicitation, `roots/list`, `ping`).
        # The spec asks implementations to bound every sent request so a peer that never answers cannot exhaust
        # the sender's resources; without one, a client that opens a session and simply never replies parks
        # a worker thread for good.
        #
        # Ten minutes matches the TypeScript SDK, which raises its uniform 60-second request default to 600 seconds
        # for the legs of its legacy `input_required` shim because they are "human-paced, so the 60s protocol default
        # is wrong". Every request this transport can send is that kind of leg: someone answering an elicitation
        # prompt, or the client's own model producing a sample. (The Python SDK leaves the deadline unset and bounds
        # nothing by default.) Deployments that want a tighter bound pass a smaller value here; a single handler
        # that legitimately waits longer passes `timeout:`.
        #
        # https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle#timeouts
        DEFAULT_SERVER_TO_CLIENT_REQUEST_TIMEOUT = 600

        # Default upper bound on the JSON-RPC request body. `handle_post` reads the whole body into memory and parses it,
        # so without a cap a single unauthenticated POST can allocate gigabytes and OOM the worker. 4 MiB comfortably fits
        # a typical JSON-RPC request (a 4 MiB JSON string decodes to ~3 MiB of base64 payload); raise `max_request_bytes:`
        # for unusually large payloads. Matches the TypeScript SDK's 4 MB default.
        DEFAULT_MAX_REQUEST_BYTES = 4 * 1024 * 1024

        # Bound on the body of an `initialize` request in stateful mode. Its `clientInfo` and `capabilities` are
        # kept for the life of the session, so without a bound of its own each session could retain a whole
        # `max_request_bytes` body and the retained total would be `max_sessions` times that. An ordinary
        # `initialize` is under 2 KiB; 64 KiB leaves room for large `experimental` capabilities. Pass
        # `max_initialize_request_bytes: nil` to opt out. The TypeScript and Python SDKs keep the initialize
        # data whole with no bound of their own; this is the same kind of local safety limit as `max_request_bytes`.
        DEFAULT_MAX_INITIALIZE_REQUEST_BYTES = 64 * 1024

        # Bound on the number of JSON values (objects, arrays, keys, and scalars) in the `params` of an `initialize`
        # request in stateful mode. A byte bound alone does not tightly bound the memory a session keeps: a body of
        # many small values parses into far more objects than its size suggests, so the parsed structure is bounded
        # as well. Like `MAX_JSON_NESTING`, it is a structural limit applied whatever `max_initialize_request_bytes`
        # is, including `nil`. An ordinary `initialize` holds a few dozen values.
        MAX_INITIALIZE_PARAMS_VALUES = 1_024

        # Conservative bound on JSON nesting depth, so a deeply nested body cannot exhaust
        # the stack or amplify parse cost (complements the byte cap).
        MAX_JSON_NESTING = 64

        # Cap on the notifications buffered for one modern request (SEP-2575). The sink holds them
        # in memory until the handler returns, so a handler that emits notifications in proportion to
        # client-supplied input would otherwise let one request grow memory without bound.
        # Notifications past the cap are not delivered and the notify helpers report `false`,
        # the same non-delivery degradation they have on every other undeliverable path.
        MAX_MODERN_REQUEST_NOTIFICATIONS = 1_000

        # Interval in seconds between SSE keepalive comment frames on a `subscriptions/listen` stream.
        # Without them a silently dropped connection holds its slot until the next fan-out write fails,
        # so on a quiet server a dead peer would occupy a `max_listen_subscriptions` slot indefinitely.
        # The periodic write detects the dead peer and frees the slot. Matches the TypeScript SDK's
        # 15-second default; pass `listen_keepalive_interval: nil` when an upstream proxy pings the stream.
        DEFAULT_LISTEN_KEEPALIVE_INTERVAL = 15

        GET_KEEPALIVE_INTERVAL = 30
        private_constant :GET_KEEPALIVE_INTERVAL

        # The shortest wait the listen keepalive makes when a stream's deadline is nearer than the interval.
        LISTEN_DEADLINE_WAIT_FLOOR = 0.01

        # How long an authenticated SSE stream may stay open before it is closed and the client has to present its token again.
        # Bearer enforcement is per HTTP request, and a stream is one request, so without this an open stream outlives
        # every later token check. The token's own expiry usually arrives first; the cap is what bounds a stream whose token reports
        # no expiry at all (`exp` is optional in an RFC 7662 introspection response). Neither the specification nor the reference SDKs
        # put a ceiling on a stream, so the value comes from this transport instead: it matches `DEFAULT_SESSION_IDLE_TIMEOUT`,
        # because a handshake session already ends after that long without a request, which would leave a longer cap inert,
        # and a sessionless `subscriptions/listen` stream has no other bound at all.
        DEFAULT_MAX_STREAM_LIFETIME = DEFAULT_SESSION_IDLE_TIMEOUT

        # Creates a Streamable HTTP transport that can be mounted as a Rack app.
        # Timeouts and keepalive intervals take positive, finite durations in seconds. Optional bounds accept nil.
        #
        # @param server [MCP::Server] the server whose requests this transport dispatches.
        # @param stateless [Boolean] when `true`, no session is issued and each POST is self-contained.
        # @param enable_json_response [Boolean] when `true`, a request is answered with a single JSON
        #   object instead of an SSE stream.
        # @param session_idle_timeout [Numeric, nil] seconds before an idle session is reaped; defaults
        #   to `DEFAULT_SESSION_IDLE_TIMEOUT` (1800) in stateful mode, and an explicit `nil` disables
        #   expiry. A session is not idle while one of its requests is running. Not supported in stateless mode.
        # @param max_sessions [Integer, nil] cap on the concurrent session count in stateful mode; a new
        #   `initialize` past the cap is rejected with HTTP 503, and `nil` disables the cap.
        # @param allowed_origins [Array<String>, :any, nil] extra `Origin` values accepted in addition to
        #   same-origin requests, for DNS rebinding protection; `:any` accepts every `Origin` while
        #   the `Host` check stays on, for a server whose every request carries a credential the browser
        #   does not attach on its own (a bearer token, not a cookie).
        # @param allowed_hosts [Array<String>, nil] extra `Host` values accepted beyond the loopback
        #   defaults (`127.0.0.1`, `::1`, `localhost`); each entry matches a bare host name (any port)
        #   or a full `host:port`.
        # @param dns_rebinding_protection [Boolean] when `true` (default), validates the `Host` and
        #   `Origin` headers to prevent DNS rebinding; pass `false` when an upstream proxy already
        #   validates them.
        # @param session_request_validator [#call, nil] An optional
        #   `->(request, session_id) { true | false }` invoked on every non-`initialize` POST, GET, and DELETE
        #   against an existing session (regular requests, notifications, and client responses alike).
        #   Returning a falsy value rejects the request with HTTP 403. The SDK issues a random `SecureRandom.uuid`
        #   session ID and otherwise only checks existence/idle-timeout, so binding a session to a user is
        #   the deploying application's responsibility (the transport never receives the authenticated identity
        #   on its own); this is the seam to enforce ownership and mitigate session poisoning. Without a validator,
        #   ownership is not enforced.
        # @param max_request_bytes [Integer] upper bound in bytes on a POST request body; larger
        #   requests are rejected with HTTP 413. Defaults to 4 MiB.
        # @param max_initialize_request_bytes [Integer, nil] upper bound in bytes on the body of an `initialize`
        #   request in stateful mode, whose `clientInfo` and `capabilities` the session keeps; a larger one is
        #   rejected with HTTP 413 before any session is created. Defaults to `DEFAULT_MAX_INITIALIZE_REQUEST_BYTES`
        #   (64 KiB), and `nil` disables this bound, leaving `max_request_bytes` as the only cap on the body; `params`
        #   holding more than `MAX_INITIALIZE_PARAMS_VALUES` JSON values are rejected the same way either way.
        #   Neither applies in stateless mode, which retains nothing.
        # @param max_listen_subscriptions [Integer, nil] cap on concurrent `subscriptions/listen`
        #   streams; a listen request past the cap is rejected with HTTP 503, and `nil` disables
        #   the cap.
        # @param max_resource_subscription_bytes [Integer, nil] bound on the total byte length of the distinct
        #   resource URIs one `subscriptions/listen` request names in `resourceSubscriptions`; a request over
        #   the bound is rejected with HTTP 400 and JSON-RPC `-32602`.
        #   Defaults to `DEFAULT_MAX_RESOURCE_SUBSCRIPTION_BYTES` (64 KiB), and `nil` disables the bound.
        # @param listen_keepalive_interval [Numeric, nil] seconds between SSE keepalive comment frames
        #   on a `subscriptions/listen` stream; the periodic write frees the stream's slot when the peer
        #   has gone away. Defaults to `DEFAULT_LISTEN_KEEPALIVE_INTERVAL` (15); pass `nil` to disable
        #   when an upstream proxy already keeps the stream alive.
        # @param serve_subscriptions_listen [Boolean] whether `subscriptions/listen` opens a stream.
        #   A host that buffers responses and cannot serve an open SSE stream (e.g. the Rails controller pattern,
        #   which builds a fresh transport per request and renders the body) passes `false`:
        #   the method then answers 404 with JSON-RPC `-32601` like any unimplemented method,
        #   and `Server#discover` stops advertising the `listChanged`/`subscribe` capability flags,
        #   keeping the advertisement and the actual behavior in agreement. Defaults to `true`.
        # @param stream_request_notifications [Boolean] whether a 2026-07-28 request that asks for progress
        #   (`_meta.progressToken` on a `tools/call`, `prompts/get` or `resources/read`) gets the notifications of its handler
        #   as they are emitted, on an SSE response held open until the result, instead of all at once after the handler returns.
        #   The handler then runs while the host writes the response body, so the host has to serve a streaming body,
        #   and an error of such a request is answered on the stream, under HTTP 200. A `tools/call` is streamed only when
        #   its tool is known ahead of the handler, which leaves out a server with a `tools_list_handler`.
        #   Keepalive comment frames are written every `listen_keepalive_interval` seconds. Defaults to `false`;
        #   cannot be combined with `serve_subscriptions_listen: false`.
        # @param subscription_bus [#publish, #subscribe] the change-event bus feeding `subscriptions/listen` streams;
        #   defaults to an in-process `SubscriptionBus`. A multi-process deployment passes a bus backed by
        #   its own pub/sub system so changes published in one worker reach the streams the other workers hold.
        #   A `publish` that raises is reported through the exception reporter and does not fail the notifier.
        # @param server_to_client_request_timeout [Numeric] seconds a server-to-client request waits for its
        #   response before the transport stops waiting and raises `MCP::Server::RequestTimeoutError`.
        #   Defaults to `DEFAULT_SERVER_TO_CLIENT_REQUEST_TIMEOUT` (600); individual calls override it with `timeout:`.
        # @param stream_write_timeout [Numeric, nil] seconds a notification, a server-to-client request, a listen
        #   acknowledgement or a keepalive may take to be written to an SSE stream before the stream is dropped as stalled.
        #   These writes are made on behalf of every stream in turn, so a peer that stops reading would otherwise hold
        #   the writer, and the streams after it, for as long as its buffers stay full. The response of a request is not bounded:
        #   it is written on that request's own thread and may be large. The bound is per stream, so several stalled streams delay
        #   a notification by the sum of their waits, once each. Closing a stream is given the same number of seconds, once.
        #   Defaults to `DEFAULT_STREAM_WRITE_TIMEOUT` (10); pass `nil` to wait without limit.
        # @param token_verifier [#verify, nil] enables built-in OAuth 2.1 bearer enforcement: anything responding to
        #   `verify(token) -> MCP::Server::OAuth::AccessToken | nil` (see `MCP::Server::OAuth::TokenVerifier` for
        #   the contract and the built-in JWT/introspection implementations). Every POST, GET, and DELETE is verified
        #   per HTTP request; SSE streams are verified when opened, matching the per-request model of the Python and
        #   TypeScript SDKs. The verified token reaches handlers as `server_context.auth_info`. Without a verifier
        #   the transport still honors a token placed in `env["mcp.auth_info"]` by `MCP::Server::OAuth::Middleware`
        #   or a custom integration.
        # @param required_scopes [Array<String>] scopes the token must include, all of them; a shortfall is
        #   rejected with HTTP 403 `insufficient_scope` (step-up). Requires `token_verifier`.
        # @param resource_metadata [MCP::Server::OAuth::ProtectedResourceMetadata, nil] the RFC 9728 document describing
        #   this resource; its well-known URL and `scopes_supported` feed the `WWW-Authenticate` challenges.
        #   The document itself is served above the transport by `MCP::Server::OAuth::ProtectedResourceMetadataMiddleware`.
        #   Requires `token_verifier`.
        # @param resource_metadata_url [String, nil] explicit challenge URL when the metadata document is served elsewhere;
        #   wins over `resource_metadata.well_known_url`. Requires `token_verifier`.
        # @param scope_matcher [#call, nil] optional `(required_scope, granted_scopes) -> Boolean` for hierarchical scope schemes;
        #   defaults to exact membership. Requires `token_verifier`.
        # @param max_stream_lifetime [Numeric, nil] seconds an authenticated SSE stream may stay open before it is closed
        #   and the client must present its token again, `DEFAULT_MAX_STREAM_LIFETIME` (1800) by default. The token's own
        #   expiry closes the stream earlier when it comes first; the cap is what bounds a stream whose token reports no
        #   expiry. `nil` removes the cap, leaving such a stream open until either side disconnects. Streams opened without
        #   a token are never capped.
        # @param event_store [MCP::Server::Transports::EventStore, nil] enables SSE stream resumability (MCP 2025-11-25,
        #   SEP-1699): every event is stored under the id the store assigns and written with it, each stream opens with
        #   a priming event, and a GET carrying `Last-Event-ID` replays the events of that stream the client missed and
        #   resumes it. The SDK ships no store; `examples/in_memory_event_store.rb` in its repository is one for
        #   a single process. Not supported in stateless mode, which has no sessions to resume.
        # @param retry_interval [Integer, nil] milliseconds the SSE `retry` field of each priming event asks the client to
        #   wait before reconnecting; without it the client applies its own delay. Requires `event_store`.
        def initialize(
          server,
          stateless: false,
          enable_json_response: false,
          session_idle_timeout: UNSET_IDLE_TIMEOUT,
          max_sessions: DEFAULT_MAX_SESSIONS,
          allowed_origins: nil,
          allowed_hosts: nil,
          dns_rebinding_protection: true,
          session_request_validator: nil,
          max_request_bytes: DEFAULT_MAX_REQUEST_BYTES,
          max_initialize_request_bytes: DEFAULT_MAX_INITIALIZE_REQUEST_BYTES,
          max_listen_subscriptions: DEFAULT_MAX_LISTEN_SUBSCRIPTIONS,
          max_resource_subscription_bytes: DEFAULT_MAX_RESOURCE_SUBSCRIPTION_BYTES,
          listen_keepalive_interval: DEFAULT_LISTEN_KEEPALIVE_INTERVAL,
          serve_subscriptions_listen: true,
          stream_request_notifications: false,
          subscription_bus: nil,
          server_to_client_request_timeout: DEFAULT_SERVER_TO_CLIENT_REQUEST_TIMEOUT,
          stream_write_timeout: DEFAULT_STREAM_WRITE_TIMEOUT,
          token_verifier: nil,
          required_scopes: [],
          resource_metadata: nil,
          resource_metadata_url: nil,
          scope_matcher: nil,
          max_stream_lifetime: DEFAULT_MAX_STREAM_LIFETIME,
          event_store: nil,
          retry_interval: nil
        )
          super(server)
          # Maps `session_id` to `{ get_sse_stream: stream_object, server_session: ServerSession, last_active_at: float_from_monotonic_clock, origin: origin_header }`.
          @sessions = {}
          @mutex = Mutex.new

          @stateless = stateless
          @enable_json_response = enable_json_response
          @session_request_validator = session_request_validator
          @dns_rebinding_protection = dns_rebinding_protection

          # A Symbol never equals an `Origin` value, so one other than `:any` would refuse every cross-origin request
          # without a hint that it was mistyped.
          if allowed_origins.is_a?(Symbol) && allowed_origins != :any
            raise ArgumentError, "allowed_origins must be an Array of Origin values or :any (got #{allowed_origins.inspect}); " \
                                 ":any turns Origin validation off, for a server that requires a bearer token on every request"
          end

          # Host names are case-insensitive, so the allow lists are compared down-cased.
          @allowed_hosts = (DEFAULT_LOOPBACK_HOSTS + Array(allowed_hosts)).map(&:downcase).freeze
          @any_origin_allowed = allowed_origins == :any
          @allowed_origins = (@any_origin_allowed ? [] : Array(allowed_origins)).map(&:downcase).freeze
          @pending_responses = {}

          # Maps a key the transport mints for each `subscriptions/listen` stream to
          # `{ request_id: listen_request_id, stream: stream_object, filter: honored_list_changed_flags,
          # resource_uris: Set_of_honored_resource_uris, active: boolean, write_mutex: Mutex,
          # keepalive_wakeup: ConditionVariable }` (SEP-2575). The request id is the client's,
          # unique only among that client's own in-flight requests, so it stamps `subscriptionId` but cannot serve as the key:
          # two clients may pick the same one. Whoever removes an entry signals `keepalive_wakeup` under `@mutex`,
          # so the stream's keepalive thread ends with its slot instead of sleeping out its interval.
          # The registry is per-process (a stream is an open connection); cross-process fan-out goes through
          # `@subscription_bus`.
          @listen_subscriptions = {}

          # Maps a modern request's ephemeral session id to the Array collecting the notifications its handler emits;
          # `handle_modern` registers the sink and flushes it as SSE frames ahead of the final response (SEP-2575).
          # For a request served with `stream_request_notifications:` the sink is instead the open response stream,
          # `{ stream: stream_object, session: ServerSession, write_mutex: Mutex, keepalive_wakeup: ConditionVariable }`,
          # and each notification is written to it as it is emitted.
          @modern_request_sinks = {}

          # Resolve the idle timeout: an explicit value (including `nil` to opt out) wins; otherwise apply the secure default,
          # which does not apply to stateless mode since it retains no sessions.
          @session_idle_timeout = if session_idle_timeout.equal?(UNSET_IDLE_TIMEOUT)
            stateless ? nil : DEFAULT_SESSION_IDLE_TIMEOUT
          else
            session_idle_timeout
          end

          # The value is checked ahead of the mode, so that an invalid one such as `false` is reported as what it is in stateless mode too.
          unless @session_idle_timeout.nil?
            unless Duration.positive_finite?(@session_idle_timeout)
              raise ArgumentError, "session_idle_timeout must be a positive finite number, or nil to disable the timeout."
            end

            raise ArgumentError, "session_idle_timeout is not supported in stateless mode." if @stateless
          end

          unless max_sessions.nil? || (max_sessions.is_a?(Integer) && max_sessions > 0)
            raise ArgumentError, "max_sessions must be a positive Integer or nil"
          end

          # The cap guards the stateful session store; stateless mode keeps none.
          @max_sessions = stateless ? nil : max_sessions

          unless max_request_bytes.is_a?(Integer) && max_request_bytes > 0
            raise ArgumentError, "max_request_bytes must be a positive Integer"
          end

          @max_request_bytes = max_request_bytes

          if !max_initialize_request_bytes.nil? && !(max_initialize_request_bytes.is_a?(Integer) && max_initialize_request_bytes > 0)
            raise ArgumentError, "max_initialize_request_bytes must be a positive Integer or nil"
          end

          # The bound guards what stateful sessions retain; stateless mode keeps none.
          @max_initialize_request_bytes = stateless ? nil : max_initialize_request_bytes

          if !max_listen_subscriptions.nil? && !(max_listen_subscriptions.is_a?(Integer) && max_listen_subscriptions > 0)
            raise ArgumentError, "max_listen_subscriptions must be a positive Integer or nil"
          end

          @max_listen_subscriptions = max_listen_subscriptions

          if !max_resource_subscription_bytes.nil? && !(max_resource_subscription_bytes.is_a?(Integer) && max_resource_subscription_bytes > 0)
            raise ArgumentError, "max_resource_subscription_bytes must be a positive Integer or nil"
          end

          @max_resource_subscription_bytes = max_resource_subscription_bytes

          unless listen_keepalive_interval.nil? || Duration.positive_finite?(listen_keepalive_interval)
            raise ArgumentError, "listen_keepalive_interval must be a positive finite number or nil"
          end

          @listen_keepalive_interval = listen_keepalive_interval
          @serve_subscriptions_listen = serve_subscriptions_listen

          # `serve_subscriptions_listen: false` is how a host says it buffers responses, and a buffered response
          # cannot carry a notification before its handler has returned.
          if stream_request_notifications && !serve_subscriptions_listen
            raise ArgumentError, "stream_request_notifications needs a host that serves streaming responses, " \
                                 "so it cannot be combined with serve_subscriptions_listen: false"
          end

          @stream_request_notifications = stream_request_notifications

          # Only a bus the host passed in reaches another process, so only then is a request for a task
          # that another process runs handed over to it.
          @forwards_task_requests = !subscription_bus.nil?
          # Looked up on each report, since the reporter of a server's configuration can be assigned after the transport is built.
          @subscription_bus = subscription_bus || SubscriptionBus.new(
            exception_reporter: ->(exception, context) { @server.configuration.exception_reporter.call(exception, context) },
          )
          unless @subscription_bus.respond_to?(:publish) && @subscription_bus.respond_to?(:subscribe)
            raise ArgumentError, "subscription_bus must respond to publish and subscribe"
          end

          unless Duration.positive_finite?(server_to_client_request_timeout)
            raise ArgumentError, "server_to_client_request_timeout must be a positive finite number"
          end

          @server_to_client_request_timeout = server_to_client_request_timeout

          unless stream_write_timeout.nil? || Duration.positive_finite?(stream_write_timeout)
            raise ArgumentError, "stream_write_timeout must be a positive finite number or nil"
          end

          @stream_write_timeout = stream_write_timeout

          # Keyed by identity and weak, so a stream is not kept alive for having been recorded here.
          @streams_with_abandoned_close = ObjectSpace::WeakMap.new

          if token_verifier
            @oauth_authenticator = OAuth::Authenticator.new(
              token_verifier: token_verifier,
              required_scopes: required_scopes,
              resource_metadata: resource_metadata,
              resource_metadata_url: resource_metadata_url,
              scope_matcher: scope_matcher,
            )
          elsif !Array(required_scopes).empty? || resource_metadata || resource_metadata_url || scope_matcher
            # OAuth options without a verifier would look protected while enforcing nothing.
            raise ArgumentError,
              "required_scopes, resource_metadata, resource_metadata_url, and scope_matcher require token_verifier"
          else
            @oauth_authenticator = nil
          end

          unless max_stream_lifetime.nil? || Duration.positive_finite?(max_stream_lifetime)
            raise ArgumentError, "max_stream_lifetime must be a positive finite number or nil"
          end

          @max_stream_lifetime = max_stream_lifetime

          if event_store
            raise ArgumentError, "event_store is not supported in stateless mode." if @stateless

            unless event_store.respond_to?(:store_event) && event_store.respond_to?(:events_after)
              raise ArgumentError, "event_store must respond to store_event and events_after (see MCP::Server::Transports::EventStore)"
            end
          end

          @event_store = event_store

          if retry_interval
            # A retry interval without a store would promise a resumable stream the transport cannot resume.
            raise ArgumentError, "retry_interval requires event_store" unless event_store

            unless retry_interval.is_a?(Integer) && retry_interval.positive?
              raise ArgumentError, "retry_interval must be a positive Integer of milliseconds or nil"
            end
          end

          @retry_interval = retry_interval

          # `close` sets the flag and signals the reaper under `@mutex`, so the reaper leaves its wait at once instead of
          # being killed in the middle of a reap.
          @closing = false
          @reaper_wakeup = ConditionVariable.new

          # Local listen streams are fed exclusively through the bus: the in-process default publishes back synchronously,
          # and an external bus hands this listener the events other workers publish too, on the same arrival path.
          # A bus asks its listeners not to raise, and this one may run on the reader thread of a broker, which an exception
          # would end for good: a stream write can fail with an error the delivery does not expect, so it is reported here.
          # The listener checks `@subscription_bus_detached` first, because the transport cannot always take it off the bus:
          # a `subscribe` that raises after registering returns no callable, and the callable of a custom bus can raise.
          # The listener the bus keeps then writes to no stream of a transport that was closed or never built.
          @subscription_bus_detached = false
          begin
            @subscription_bus_unsubscribe = @subscription_bus.subscribe do |event|
              next if @subscription_bus_detached

              deliver_event_to_listen_subscriptions(event)
            rescue => e
              report_subscription_bus_failure(e, "Subscription bus delivery failed")
            end
          rescue StandardError
            @subscription_bus_detached = true
            raise
          end

          # The last step that can fail. A transport that was never built takes its listener off a shared bus,
          # or leaves it inert there when the bus keeps it.
          begin
            start_reaper_thread if @session_idle_timeout
          rescue StandardError
            detach_from_subscription_bus
            raise
          end
        end

        REQUIRED_POST_ACCEPT_TYPES_SSE = ["application/json", "text/event-stream"].freeze
        REQUIRED_POST_ACCEPT_TYPES_JSON = ["application/json"].freeze
        REQUIRED_GET_ACCEPT_TYPES = ["text/event-stream"].freeze
        STREAM_WRITE_ERRORS = [IOError, SystemCallError].freeze

        # Raised from a write the transport pushes onto an SSE stream when it has not finished within `stream_write_timeout:` seconds.
        # An `IOError`, so every path that drops a stream on a failed write drops this one the same way.
        class StreamWriteTimeoutError < IOError; end

        # A write blocks only once the peer's socket buffers are full, which takes a reader already hundreds of kilobytes behind;
        # one that still has not taken the frame after this long is dropped whether it stopped reading or is only that slow.
        DEFAULT_STREAM_WRITE_TIMEOUT = 10

        # How much of the response of a streamed request is written under one `stream_write_timeout:` deadline.
        RESPONSE_FRAME_PIECE_BYTES = 64 * 1024
        private_constant :RESPONSE_FRAME_PIECE_BYTES

        # A client's JSON-RPC error on its way to the `send_request` that waits for it. A type of its own,
        # because a result is handed over as it is and may be an object with an `error` member.
        ClientErrorReply = Struct.new(:code, :message)
        private_constant :ClientErrorReply

        # The first protocol version whose clients parse an SSE event with empty data, which the priming event of
        # SEP-1699 resumability is. A session that negotiated an earlier version gets no priming event and is never
        # asked to resume, since it would have no event id to come back with; its other events still carry ids.
        RESUMABLE_PROTOCOL_VERSION = "2025-11-25"

        # Replay passes a resume makes before it gives up attaching. Each pass takes the events stored since
        # the previous one and a further pass follows whenever that batch was not empty, so a sender that stores
        # at least one event during each write keeps the loop going; after this many passes that each found events,
        # the connection is closed behind the last batch for the client to reconnect from.
        REPLAY_PASS_LIMIT = 16
        SESSION_REAP_INTERVAL = 60
        # Seconds `close` waits for a reap in progress to finish closing its streams before it kills the reaper.
        REAPER_JOIN_TIMEOUT = 5
        # How long `close` waits in all for the closing results of the open `subscriptions/listen` streams
        # before closing the streams still open without one.
        LISTEN_TEARDOWN_TIMEOUT = 5
        # The reason the requests still in flight in a session are cancelled with when the session goes away: terminated by
        # the client's DELETE, expired, torn down with its broken GET stream, or removed by `close`.
        SESSION_TERMINATED_REASON = "Session terminated"
        # The error message a request reusing the id of one in flight in its session is refused with.
        REQUEST_ID_CONFLICT_MESSAGE = "Conflict: Request id is already in flight for this session"

        # Loopback hosts always accepted by DNS rebinding protection. A locally bound MCP server (the canonical pattern) is
        # protected out of the box; non-loopback deployments widen the list via `allowed_hosts:`.
        DEFAULT_LOOPBACK_HOSTS = ["127.0.0.1", "::1", "localhost"].freeze

        # JSON-RPC methods whose target is mirrored into the `Mcp-Name` header (SEP-2575), with the `params` member
        # that names it. The member is fixed per method: a `resources/read` is named by its `uri` whatever else
        # its `params` carry, so a `name` added to them cannot stand in for the URI the header is checked against.
        NAME_MEMBER_BY_METHOD = {
          Methods::TOOLS_CALL => :name,
          Methods::RESOURCES_READ => :uri,
          Methods::PROMPTS_GET => :name,
          # The tasks methods mirror `params.taskId` (SEP-2663).
          Methods::TASKS_GET => :taskId,
          Methods::TASKS_UPDATE => :taskId,
          Methods::TASKS_CANCEL => :taskId,
        }.freeze
        NAME_BEARING_METHODS = NAME_MEMBER_BY_METHOD.keys.freeze

        # Maps broadcast notification methods to the `SubscriptionFilter` field that opts in to them on
        # a `subscriptions/listen` stream (SEP-2575). `notifications/resources/updated` is matched by URI
        # against `resourceSubscriptions` instead.
        LISTEN_FILTER_FIELDS = {
          Methods::NOTIFICATIONS_TOOLS_LIST_CHANGED => :toolsListChanged,
          Methods::NOTIFICATIONS_PROMPTS_LIST_CHANGED => :promptsListChanged,
          Methods::NOTIFICATIONS_RESOURCES_LIST_CHANGED => :resourcesListChanged,
        }.freeze

        # The change notifications, which a modern client receives only on a `subscriptions/listen` stream it opened.
        CHANGE_NOTIFICATIONS = [*LISTEN_FILTER_FIELDS.keys, Methods::NOTIFICATIONS_RESOURCES_UPDATED].freeze
        private_constant :CHANGE_NOTIFICATIONS

        # JSON-RPC error codes that surface as HTTP 400 on the modern path. `-32601` maps to 404
        # (disambiguating an unknown method from a legacy HTTP+SSE 404) and everything else, including internal errors,
        # stays 200, matching the Python SDK's status ladder.
        MODERN_BAD_REQUEST_CODES = [
          ErrorCodes::HEADER_MISMATCH,
          ErrorCodes::MISSING_REQUIRED_CLIENT_CAPABILITY,
          ErrorCodes::UNSUPPORTED_PROTOCOL_VERSION,
          JsonRpcHandler::ErrorCode::PARSE_ERROR,
          JsonRpcHandler::ErrorCode::INVALID_REQUEST,
          JsonRpcHandler::ErrorCode::INVALID_PARAMS,
        ].freeze

        # Rack app interface. This transport can be mounted as a Rack app.
        def call(env)
          handle_request(Rack::Request.new(env))
        end

        # Whether this transport serves the `subscriptions/listen` notification stream (SEP-2575).
        # Gates both the route (a refusing transport answers the method as unimplemented) and
        # the `listChanged`/`subscribe` capability flags `Server#discover` advertises,
        # so the two always agree. Set via the `serve_subscriptions_listen:` constructor keyword.
        def serves_subscriptions_listen?
          @serve_subscriptions_listen
        end

        # Stateless mode has no session streams to deliver notifications on (`send_notification` reports non-delivery),
        # so `Server#init` advertises no `listChanged`/`subscribe` flags there.
        def delivers_notifications?
          !@stateless
        end

        def handle_request(request)
          rebinding_error = validate_dns_rebinding(request)
          return rebinding_error if rebinding_error

          # Bearer enforcement runs after the DNS-rebinding rejection (which must stay the cheapest gate and
          # never trigger verifier work) and before any body read, so an unauthenticated request costs no parsing.
          auth_error = authenticate_request(request)
          return auth_error if auth_error

          # Header-primary era routing (SEP-2575). An `MCP-Protocol-Version` header naming a version outside
          # every supported list routes to the sessionless modern path, so an unknown future version receives
          # the spec-mandated `-32022` with the supported list instead of the legacy path's generic invalid-request error.
          # Requests without the header, or with a stable-only version, take the existing paths untouched.
          # An empty header value is malformed rather than a version claim, so it stays on the legacy path
          # and fails legacy header validation as before.
          #
          # A modern header value (2026-07-28) alone cannot decide the era: sessionless modern traffic carries it,
          # and requests of an established legacy session may stamp it as well (the handshake itself never negotiates it):
          # an `Mcp-Session-Id` binds the request to an established legacy session (POST requests, the GET SSE stream,
          # and DELETE termination keep working), and a session-less POST whose body is `initialize` is
          # the legacy-distinctive handshake. Everything else under a dual-era header is sessionless modern traffic
          # (`server/discover`, envelope-carrying requests, and envelope-missing requests that get the modern path's error shape).
          header_version = request.env["HTTP_MCP_PROTOCOL_VERSION"]
          if header_version && !header_version.empty? && !stable_only_version?(header_version)
            unless MCP::Configuration.modern_protocol_version?(header_version)
              return handle_modern(request, header_version)
            end

            if extract_session_id(request).nil?
              return handle_modern(request, header_version) unless request.env["REQUEST_METHOD"] == "POST"

              # The body is readable only once (Rack 3 inputs need not be rewindable), so the era sniff reads it here,
              # bounded, and hands the string to whichever path serves the request.
              body_string = read_bounded_body(request)
              return payload_too_large_response if body_string.nil?

              unless legacy_handshake_body?(body_string)
                return handle_modern(request, header_version, body_string: body_string)
              end

              return handle_post(request, body_string: body_string)
            end

            # A stateless transport holds no session for the header to name, so it cannot bind the request to
            # the legacy lifecycle: a body carrying the modern `_meta` envelope is served on the modern path,
            # the header ignored as the 2026-07-28 revision asks of a server without sessions.
            # Any other body keeps the legacy path it had, which never looks a session up in this mode.
            if @stateless && request.env["REQUEST_METHOD"] == "POST"
              body_string = read_bounded_body(request)
              return payload_too_large_response if body_string.nil?

              if modern_envelope_body?(body_string)
                return handle_modern(request, header_version, body_string: body_string)
              end

              return handle_post(request, body_string: body_string)
            end
          end

          case request.env["REQUEST_METHOD"]
          when "POST"
            handle_post(request)
          when "GET"
            handle_get(request)
          when "DELETE"
            handle_delete(request)
          else
            method_not_allowed_response
          end
        end

        # The reaper is asked to stop and joined before it is killed: `reap_expired_sessions` removes expired sessions
        # under `@mutex` and closes their streams after releasing it, and a kill landing between the two would leave
        # those streams open with no session left to find them by. Waking the reaper ends its wait at once, and the join
        # lets a reap already past its removal finish its closes before the rest of the transport is torn down.
        # The join is bounded, so a stream whose close never returns cannot hold the shutdown, and a reaper that died
        # with a `StandardError` does not stop the teardown below: `join` re-raises the exception a thread died with,
        # which is not this method's to raise. A reaper still alive after the wait is killed as before, leaving
        # the streams of that reap it had not closed yet as they were.
        # A `close` running on the reaper thread itself, reached from a stream's `close` or from the exception reporter
        # during a reap, neither joins nor kills it: the join would fail on its own thread and the kill would end
        # this teardown with the reap that called it. The reaper leaves its loop on `@closing` once that reap returns.
        def close
          reaper = @mutex.synchronize do
            @closing = true
            @reaper_wakeup.signal
            @reaper_thread
          end

          if reaper && !reaper.equal?(Thread.current)
            begin
              reaper.join(REAPER_JOIN_TIMEOUT)
            rescue StandardError
              # The reaper is gone either way; the exception that ended it is not this method's to report.
            end

            reaper.kill if reaper.alive?
          end
          @reaper_thread = nil

          # Detach from the bus before tearing the streams down, so no new event is handed to this transport;
          # a delivery already in flight is ordered against the teardown by each stream's write mutex and closed flag,
          # not by the unsubscribe. The unsubscribe callable comes from a possibly custom bus;
          # one that raises is reported and must not stop the teardown below.
          detach_from_subscription_bus

          teardown_listen_subscriptions

          removed_sessions = @mutex.synchronize do
            sessions = @sessions.each_key.filter_map { |session_id| cleanup_session_unsafe(session_id) }
            @modern_request_sinks.delete_if do |_id, sink|
              next false unless sink.is_a?(Hash)

              sink[:keepalive_wakeup].signal
              sessions << { server_session: sink[:session], request_stream: sink }
              true
            end
            sessions
          end

          release_sessions(removed_sessions)
        end

        # Sessions a server-wide log broadcast is offered to, each applying its own level or the server default.
        # Public only so that `Server#notify_log_message` can call it. Custom transports may implement this hook;
        # returning `nil` keeps the server-wide filter.
        #
        # @api private
        # @return [Array<ServerSession>]
        def logging_sessions
          @mutex.synchronize do
            @sessions.values.filter_map do |session|
              session[:server_session] if session[:get_sse_stream]
            end
          end
        end

        # Whether a request for a task that another process runs can be handed to that process.
        #
        # @api private
        def forwards_task_requests?
          @forwards_task_requests
        end

        # Hands `event`, a `MCP::Subscriptions::TaskRequest`, to the process that runs its task, and says whether
        # it was published. What `publish` raises is left to the caller, which knows what the request needs.
        #
        # @api private
        def forward_task_request(event)
          return false unless @forwards_task_requests

          @subscription_bus.publish(event)
          true
        end

        def send_notification(method, params = nil, session_id: nil, related_request_id: nil)
          # `subscriptions/listen` streams (SEP-2575) receive matching change notifications regardless of the delivery below:
          # a resource updated by one session's tool call changed globally, so modern subscribers hear about it too.
          # Runs before the per-request sink and the stateless guard because the listen registry does not depend on sessions.
          # The change goes through the subscription bus rather than straight to the streams: the in-process default delivers
          # back synchronously, while an external bus also carries it to the streams other workers hold.
          # A custom bus that raises (a broker outage, say) is reported like a raising listener or unsubscribe,
          # so the session and request deliveries below still run: whatever the failure cost the listen streams,
          # the other streams of this worker should not lose the change as well.
          if (event = subscription_event_for(method, params))
            begin
              @subscription_bus.publish(event)
            rescue => e
              report_subscription_bus_failure(e, "Subscription bus publish failed")
            end
          end

          # `notifications/tasks` is subscription-gated (SEP-2663): clients opt in per task id via `subscriptions/listen`,
          # so it never broadcasts on legacy streams.
          return true if method == Methods::NOTIFICATIONS_TASKS

          notification = {
            jsonrpc: "2.0",
            method: method,
          }
          notification[:params] = params if params

          # A modern request's notifications ride its own response stream (SEP-2575): `handle_modern` registers
          # a per-request sink for its ephemeral session and flushes it as SSE frames ahead of the final response.
          # Checked before the stateless guard, since modern requests are served in stateless deployments too.
          # The sink is bounded; past `MAX_MODERN_REQUEST_NOTIFICATIONS` the notification is dropped as
          # non-delivery (`false`), never handed to the legacy paths below. It holds each notification as JSON,
          # generated here so that one that cannot be generated is dropped on its own instead of failing
          # the whole response when the sink is flushed.
          #
          # A sink that is the open response stream (`stream_request_notifications:`) is written to at once and is not
          # counted: each write waits for the peer, within `stream_write_timeout:`, so nothing accumulates here.
          sink = @mutex.synchronize { session_id && @modern_request_sinks[session_id] }
          if sink
            # Published to the `subscriptions/listen` streams above. The response stream of a request carries only
            # notifications that relate to that request, such as progress and log messages.
            return true if CHANGE_NOTIFICATIONS.include?(method)

            return false if sink.is_a?(Array) && sink.size >= MAX_MODERN_REQUEST_NOTIFICATIONS

            begin
              notification_json = notification.to_json
            rescue JSON::GeneratorError => e
              @server.configuration.exception_reporter.call(e, { session_id: session_id, error: "Failed to generate notification" })
              return false
            end

            return write_to_request_stream(sink, notification_json) unless sink.is_a?(Array)

            sink << notification_json

            return true
          end

          # Stateless mode has no streams to deliver notifications on. Report non-delivery instead of raising
          # so the ephemeral per-request session's notify_* helpers (e.g. progress or log notifications from
          # a tool handler) degrade gracefully rather than spamming the exception reporter on every call.
          return false if @stateless

          if session_id
            deliver_targeted_notification(notification, session_id, related_request_id)
          else
            deliver_broadcast_notification(notification)
          end
        end

        def deliver_targeted_notification(notification, session_id, related_request_id)
          # JSON response mode returns a single JSON object as the POST response,
          # so request-scoped notifications (e.g. progress, log) cannot be delivered
          # alongside it. Session-scoped standalone notifications
          # (e.g. `resources/updated`, `elicitation/complete`) still flow via GET SSE.
          return false if @enable_json_response && related_request_id

          removed_sessions = []
          live = @mutex.synchronize do
            next false unless (session = @sessions[session_id])

            if session_expired?(session)
              cleanup_and_collect_session(session_id, removed_sessions)
              next false
            end

            true
          end

          release_sessions(removed_sessions)
          return false unless live

          store_and_write(session_id, related_request_id, notification.to_json)
        end

        def deliver_broadcast_notification(notification)
          removed_sessions = []

          # Snapshot the sessions under the lock, then write to each outside it. A session whose GET stream is
          # closed at the moment still takes the notification when it has opened that stream before and an event
          # store keeps it for the reconnect; one that never opened the stream has no cursor to resume from.
          targets = @mutex.synchronize do
            expired_session_ids = []

            collected = @sessions.filter_map do |session_id, session|
              next unless session[:get_sse_stream] || (@event_store && session[:get_stream_opened])

              if session_expired?(session)
                expired_session_ids << session_id
                next
              end

              session_id
            end

            expired_session_ids.each do |session_id|
              cleanup_and_collect_session(session_id, removed_sessions)
            end

            collected
          end

          release_sessions(removed_sessions)

          json = notification.to_json
          targets.count do |session_id|
            store_and_write(session_id, nil, json)
          end
        end

        # Removes a stream that failed to accept a write. A request-scoped stream is dropped on its own;
        # a session-scoped (GET SSE) failure tears down the whole session. The `@sessions` mutation runs
        # under `@mutex`, and the affected streams are closed outside it.
        #
        # Only the GET stream the session still holds takes the session down with it, judged under the same hold of
        # the lock that removes the session: the failed write may have been picked for a stream that was detached since,
        # because its token expired and the client reopened, and the stream opened in its place must stay. A failed
        # stream the session no longer holds was closed by whichever path detached it, so there is nothing left to do.
        # With an event store the GET stream is detached instead and the session kept: the client resumes the stream
        # from its last event id (SEP-1699), and the events it misses meanwhile are stored for it.
        def drop_broken_stream(session_id, stream, related_request_id)
          streams_to_close = []
          removed_sessions = []

          @mutex.synchronize do
            session = @sessions[session_id]
            if related_request_id
              # Unregister only our own stream: removing on the id alone would drop whichever stream currently holds it,
              # which is not necessarily the one that failed. The failed stream is closed either way, and a request-scoped
              # failure never reaches the session teardown below.
              registered = session&.dig(:post_request_streams, related_request_id)
              session[:post_request_streams].delete(related_request_id) if registered.equal?(stream)

              streams_to_close << stream
            elsif session && session[:get_sse_stream].equal?(stream)
              if @event_store
                streams_to_close << detach_get_stream(session)
              else
                cleanup_and_collect_session(session_id, removed_sessions)
              end
            end
          end

          close_streams(streams_to_close)
          release_sessions(removed_sessions)
        end

        def close_streams(streams)
          streams.each do |stream|
            close_stream_safely(stream)
          end
        end

        # Sends a server-to-client JSON-RPC request (e.g., `sampling/createMessage`) and blocks until
        # the client responds.
        #
        # Uses a `PendingResponse` for cross-thread synchronization: this method registers one,
        # sends the request via SSE stream, then waits on it. When the client POSTs a response,
        # `handle_response` matches it by `request_id` and resolves the pending response,
        # unblocking this thread. A cancellation and session teardown resolve it the same way.
        #
        # The wait is bounded by `timeout` (defaulting to the transport's `server_to_client_request_timeout`),
        # so a client that never answers cannot park the calling thread for good. On expiry the peer is
        # sent `notifications/cancelled` and `MCP::Server::RequestTimeoutError` is raised.
        def send_request(method, params = nil, session_id: nil, related_request_id: nil, parent_cancellation: nil, server_session: nil, timeout: nil)
          # The modern lifecycle (SEP-2575) forbids server-initiated JSON-RPC requests;
          # multi round-trip `input_required` results (SEP-2322) replace them. A modern session has never reached
          # the rest of this method anyway, since `handle_modern` mints its session without registering it in `@sessions`,
          # but that is incidental: without the rule stated here a modern handler that reaches for elicitation
          # or sampling is told "Session not found: <uuid>", which points at everything except the actual reason.
          # `StdioTransport#send_request` refuses the same way.
          if server_session&.era == :modern
            raise "Server-initiated requests are not available in the modern lifecycle (SEP-2575)."
          end

          if @stateless
            raise "Stateless mode does not support server-to-client requests."
          end

          if @enable_json_response
            raise "JSON response mode does not support server-to-client requests."
          end

          unless session_id
            raise "session_id is required for server-to-client requests."
          end

          request_id = generate_request_id
          pending_response = PendingResponse.new
          wait_timeout = timeout || @server_to_client_request_timeout
          cancel_hook = nil

          request = { jsonrpc: "2.0", id: request_id, method: method }
          request[:params] = params if params

          # Register the pending response under the lock before the request is written, so a response arriving at once finds its entry;
          # the write itself runs outside `@mutex`.
          @mutex.synchronize do
            unless @sessions.key?(session_id)
              raise "Session not found: #{session_id}."
            end

            @pending_responses[request_id] = { queue: pending_response, session_id: session_id }
          end

          # With an event store a request whose stream is disconnected is kept for replay, so the wait below can still
          # be answered once the client resumes the stream (SEP-1699); without one there is nothing the client could
          # come back to, so the wait is not started.
          unless store_and_write(session_id, related_request_id, request.to_json)
            raise "No active stream for #{method} request."
          end

          if parent_cancellation && server_session
            cancel_hook = parent_cancellation.on_cancel do |reason|
              server_session.send_peer_cancellation(
                nested_request_id: request_id,
                related_request_id: related_request_id,
                reason: reason,
              )
            end
          end

          response = pending_response.pop(timeout: wait_timeout) do
            # Expiry cancels as well as stops waiting, so a client that answers late does not act on
            # a request the server has abandoned. Only connections speaking 2025-11-25 or earlier get here:
            # the modern lifecycle forbids server-to-client requests outright, and its sessionless requests
            # never register the session this method looks up. Those revisions ask the sender to "issue
            # a cancellation notification for that request and stop waiting", letting either side send one.
            # (The 2026-07-28 rule reserving `notifications/cancelled` for `subscriptions/listen` teardown
            # governs the era that has no such requests to cancel.) Both reference SDKs send this same
            # courtesy cancel on timeout.
            server_session&.send_peer_cancellation(
              nested_request_id: request_id,
              related_request_id: related_request_id,
              reason: "Timed out after #{wait_timeout} seconds",
            )

            raise RequestTimeoutError.new(
              "#{method} request timed out after #{wait_timeout} seconds",
              request_id: request_id,
              timeout: wait_timeout,
            )
          end

          if response.is_a?(ClientErrorReply)
            raise StandardError, "Client returned an error for #{method} request (code: #{response.code}): #{response.message}"
          end

          if response == :session_closed
            raise "SSE session closed while waiting for #{method} response."
          end

          if response == :cancelled
            reason = @mutex.synchronize { @pending_responses.dig(request_id, :cancel_reason) }
            raise MCP::CancelledError.new(
              "#{method} request was cancelled",
              request_id: request_id,
              reason: reason,
            )
          end

          response
        ensure
          parent_cancellation.off_cancel(cancel_hook) if cancel_hook
          if request_id
            @mutex.synchronize do
              @pending_responses.delete(request_id)
            end
          end
        end

        # Unblocks a `send_request` awaiting a response when the peer is being cancelled.
        # The waiting thread will see `:cancelled` on its queue and raise `MCP::CancelledError`.
        #
        # Race note: this is first-writer-wins on the pending-response queue. If a real response
        # has already been pushed (client responded before the cancel hook fired), that response
        # wins and `:cancelled` is enqueued behind it but never read - `send_request` returns
        # the real response and deletes the pending entry in its `ensure` block. Conversely,
        # if `:cancelled` arrives first, any later client response is silently dropped in `handle_response`
        # because the pending entry has been removed.
        def cancel_pending_request(request_id, reason: nil)
          @mutex.synchronize do
            if (pending = @pending_responses[request_id])
              pending[:cancel_reason] = reason
              pending[:queue].push(:cancelled)
            end
          end
        end

        # Closes the SSE connection of the request `request_id` without ending the request (SEP-1699), so the client reconnects with
        # `Last-Event-ID` after the `retry_interval` and the handler's remaining messages, kept by the event store meanwhile,
        # reach it through the resumed connection. Returns `false` when there is nothing to close: no `event_store:`,
        # a client that negotiated a version before 2025-11-25 (it received no priming event to come back with),
        # a connection whose priming event the store failed to take (the client holds no cursor for it either),
        # an unknown session or request, or a connection already closed. Handlers reach this through `server_context.close_sse_stream`.
        # @api private
        def close_sse_stream(session_id, request_id)
          stream = @mutex.synchronize do
            session = session_id && @sessions[session_id]
            next unless session && resumable_session?(session)

            entry = session.dig(:post_stream_entries, request_id)
            current = session.dig(:post_request_streams, request_id)
            next unless entry && current && entry[:primed_stream].equal?(current)

            session[:post_request_streams].delete(request_id)
          end
          return false unless stream

          close_stream_safely(stream)

          true
        end

        # Closes the session's standalone GET stream the same way, so the client polls for server-initiated messages.
        # @api private
        def close_standalone_sse_stream(session_id)
          stream = @mutex.synchronize do
            session = session_id && @sessions[session_id]
            next unless session && resumable_session?(session)
            next unless session[:get_sse_stream] && session[:get_primed_stream].equal?(session[:get_sse_stream])

            detach_get_stream(session)
          end
          return false unless stream

          close_stream_safely(stream)
          true
        end

        private

        # The wait between reaps is a condition variable wait under `@mutex` rather than a sleep, so `close` can end it
        # by signalling; a spurious wakeup only runs a reap early.
        def start_reaper_thread
          @reaper_thread = Thread.new do
            loop do
              closing = @mutex.synchronize do
                @reaper_wakeup.wait(@mutex, SESSION_REAP_INTERVAL) unless @closing
                @closing
              end

              break if closing

              reap_expired_sessions
            rescue StandardError => e
              @server.configuration.exception_reporter.call(e, error: "Session reaper error")
            end
          end
        end

        def reap_expired_sessions
          return unless @session_idle_timeout

          removed_sessions = @mutex.synchronize do
            @sessions.each_key.filter_map do |session_id|
              next unless session_expired?(@sessions[session_id])

              cleanup_session_unsafe(session_id)
            end
          end

          release_sessions(removed_sessions)
        end

        # One `write` per frame, so the frames of concurrent writers cannot interleave in the middle of each other.
        def send_to_stream(stream, data, event_id: nil)
          stream.write(sse_frame(data, event_id: event_id))
          stream.flush
        end

        def sse_frame(data, event_id: nil)
          message = data.is_a?(String) ? data : data.to_json

          event_id ? "id: #{event_id}\ndata: #{message}\n\n" : "data: #{message}\n\n"
        end

        # The priming event of SEP-1699: an id for the client to resume from, the `retry` field when configured, and
        # empty data. The `data:` line is what makes the event one the client dispatches (and so sees the id of);
        # an id without it would only be noted.
        def send_priming_event_to_stream(stream, event_id)
          fields = ["id: #{event_id}"]
          fields << "retry: #{@retry_interval}" if @retry_interval
          fields << "data:"

          stream.write("#{fields.join("\n")}\n\n")
          stream.flush
        end

        def send_ping_to_stream(stream)
          stream.write(": ping #{Time.now.iso8601}\n\n")
          stream.flush
        end

        # `send_to_stream` and `send_ping_to_stream` for the frames the transport pushes onto a stream on its own: a notification,
        # a server-to-client request, a listen acknowledgement, a keepalive. One thread writes them to stream after stream,
        # and a keepalive write holds its stream's write mutex, so a peer that stopped reading would stall the notifications of
        # every other client, and each thread that sends one, for as long as its buffers stay full.
        # The write is given `stream_write_timeout:` seconds; past that it fails as a write to a broken stream does, and the caller drops the stream.
        #
        # The deadline may cut a frame short, so the stream is closed here, before the error leaves: a listen stream is written under its write mutex,
        # which the error releases on its way out, ahead of the caller's removal of the entry, and a writer waiting on that mutex would otherwise put
        # its frame after the cut one. Closed first, every later write fails as on any closed stream. The entry of a listen stream, passed as `subscription`,
        # is marked closed as well, still under its write mutex, so those writers skip it even when the close itself had to be abandoned.
        #
        #
        # The deadline interrupts the write with the exception `Timeout` raises on its own, which no `rescue` of an `IOError` or a `StandardError` inside
        # a stream implementation catches, and becomes `StreamWriteTimeoutError` only here, where it leaves the write.
        def push_to_stream(stream, data, event_id: nil, subscription: nil)
          within_stream_write_timeout(stream, subscription) { send_to_stream(stream, data, event_id: event_id) }
        end

        def push_ping_to_stream(stream, subscription: nil)
          within_stream_write_timeout(stream, subscription) { send_ping_to_stream(stream) }
        end

        def within_stream_write_timeout(stream, subscription, &block)
          return yield unless @stream_write_timeout

          begin
            Timeout.timeout(@stream_write_timeout, &block)
          rescue Timeout::Error
            subscription[:closed] = true if subscription
            close_stream_safely(stream)

            raise StreamWriteTimeoutError, "SSE stream write did not finish within #{@stream_write_timeout} seconds"
          end
        end

        # Serves one request of the stateless modern lifecycle (MCP 2026-07-28, SEP-2575):
        # a single POST/JSON exchange with no session. The modern path never consults
        # `@sessions` or `@enable_json_response`, and never issues or accepts an `Mcp-Session-Id`;
        # one that a stateless transport receives is ignored, since it names no session there.
        # GET (the legacy listening stream, replaced by `subscriptions/listen`)
        # and DELETE (session termination) have no modern meaning.
        def handle_modern(request, header_version, body_string: nil)
          return method_not_allowed_response unless request.env["REQUEST_METHOD"] == "POST"

          accept_error = validate_accept_header(request, REQUIRED_POST_ACCEPT_TYPES_SSE)
          return accept_error if accept_error

          content_type_error = validate_content_type(request)
          return content_type_error if content_type_error

          if body_string.nil?
            body_string = read_bounded_body(request)
            return payload_too_large_response if body_string.nil?
          end

          begin
            body = parse_request_body(body_string)
          rescue InvalidJsonError
            return invalid_json_response
          end

          unless body.is_a?(Hash)
            return invalid_request_response("Invalid Request: JSON-RPC body must be a single request object")
          end

          return oversized_id_response if JsonRpcHandler.oversized_integer_id?(body[:id])

          # The version check precedes everything else that depends on request content,
          # so a client probing with an unknown future version always receives the `-32022` signal
          # (with the supported list to select from) rather than an incidental error.
          unless MCP::Configuration.modern_protocol_version?(header_version)
            return json_rpc_error_response(
              status: 400,
              code: ErrorCodes::UNSUPPORTED_PROTOCOL_VERSION,
              message: "Unsupported protocol version",
              data: {
                supported: MCP::Configuration::SUPPORTED_MODERN_PROTOCOL_VERSIONS,
                requested: printable_value(header_version),
              },
              id: echoable_id(body[:id]),
            )
          end

          # A stateless transport has no session the header could name, so there it is ignored (see `handle_request`).
          if !@stateless && extract_session_id(request)
            return json_rpc_error_response(
              status: 400,
              code: JsonRpcHandler::ErrorCode::INVALID_REQUEST,
              message: "Bad Request: Mcp-Session-Id is not accepted in the modern lifecycle",
              id: echoable_id(body[:id]),
            )
          end

          mismatch_error = validate_modern_headers(request, body, header_version)
          return mismatch_error if mismatch_error

          # `subscriptions/listen` is a long-lived notification stream served at the transport layer;
          # it never dispatches through `Server#handle`. A transport constructed with
          # `serve_subscriptions_listen: false` skips the interception, so the method falls through
          # to the dispatcher as unimplemented (404 with `-32601`) - the refusal a host that cannot
          # serve an open SSE stream needs, instead of a `Proc` body it can never call.
          if body[:method] == Methods::SUBSCRIPTIONS_LISTEN && serves_subscriptions_listen?
            return handle_subscriptions_listen(body, auth_info: request.env[OAuth::ENV_KEY])
          end

          # SEP-2243 custom headers: the `Mcp-Param-*` headers of a `tools/call` are checked against the body by
          # the dispatcher, on the tool it resolved for this call, so a disagreement is refused without the tool ever running.
          # The refusal is answered from here, as a plain JSON 400 whatever the handler had emitted until then.
          header_mismatch = nil
          tool_call_check = lambda do |tool, params|
            header_mismatch = mcp_param_header_mismatch(tool, params, request)
          end

          session = modern_session
          auth_info = request.env[OAuth::ENV_KEY]
          if stream_modern_request?(body, request)
            return streamed_modern_response(body, body_string, session, auth_info, tool_call_check)
          end

          notifications = @mutex.synchronize { @modern_request_sinks[session.session_id] = [] }
          begin
            response = @server.handle(body, session: session, auth_info: auth_info, tool_call_check: tool_call_check)
          ensure
            @mutex.synchronize { @modern_request_sinks.delete(session.session_id) }
          end

          return header_mismatch_response(header_mismatch, body[:id]) if header_mismatch

          # `nil` covers notifications and cancellation-suppressed responses; ack with 202 like the legacy notification path.
          return handle_accepted if response.nil?

          response, response_json = modern_response_json(response)

          # Notifications a handler emitted during the request ride the request's own response stream as SSE frames ahead of
          # the final response (SEP-2575); a request that emitted none keeps the single JSON exchange and its HTTP status ladder.
          # Delivery is buffered: frames flush after the handler returns, preserving order but not real-time interleaving,
          # and the sink grows with the handler's notification count. `stream_request_notifications:` delivers them as
          # they are emitted instead, for the requests `stream_modern_request?` selects.
          if notifications.empty?
            [modern_http_status(response), { "content-type" => "application/json" }, [response_json]]
          else
            frames = notifications + [response_json]
            sse_body = frames.map { |frame| "event: message\ndata: #{frame}\n\n" }.join
            [200, SSE_HEADERS.dup, [sse_body]]
          end
        rescue StandardError => e
          @server.configuration.exception_reporter.call(e, { request: body_string })
          json_rpc_error_response(
            status: 500,
            code: JsonRpcHandler::ErrorCode::INTERNAL_ERROR,
            message: "Internal server error",
          )
        end

        # A response that cannot be generated answers its request with Internal error, as `JsonRpcHandler.handle_json`
        # does on the legacy paths, instead of failing the whole exchange with a 500. Returns the response that was
        # generated along with its JSON.
        def modern_response_json(response)
          [response, response.to_json]
        rescue JSON::GeneratorError => e
          @server.configuration.exception_reporter.call(e, { error: "Failed to generate response" })
          response = JsonRpcHandler.encodable_response(response)

          [response, response.to_json]
        end

        # The methods whose handlers report progress.
        STREAMED_MODERN_METHODS = [Methods::TOOLS_CALL, Methods::PROMPTS_GET, Methods::RESOURCES_READ].freeze
        private_constant :STREAMED_MODERN_METHODS

        # Whether this request is answered on an open SSE stream (`stream_request_notifications:`): one that asks for progress,
        # of a method whose handler can report it. Opening the stream commits HTTP 200 before the handler runs,
        # so every other request keeps the buffered exchange and the status its answer maps to.
        #
        # The answers the spec ties to a status of their own are therefore ruled out here, ahead of the stream,
        # wherever they can be told without running the request: a request that is not valid JSON-RPC (400),
        # a method the server does not implement (404), an envelope that is missing or malformed (400),
        # and for a `tools/call` the header mismatch of SEP-2243 (400).
        # The headers are checked only on a tool that is known without running the request: with a `tools_list_handler`
        # the tool is the one the block returns for this very dispatch, which nothing ahead of the dispatch can stand in for.
        # A tool that is not found, a disagreement, or an error while looking leaves the request to the buffered exchange,
        # which answers it as it always has. What only the handler can decide, such as a client capability it finds missing,
        # is answered on the stream.
        def stream_modern_request?(body, request)
          return false unless @stream_request_notifications
          return false if body[:id].nil? || !STREAMED_MODERN_METHODS.include?(body[:method])
          return false unless JsonRpcHandler.valid_version?(body[:jsonrpc]) && JsonRpcHandler.valid_id?(body[:id])

          params = body[:params]
          meta = params[:_meta] if params.is_a?(Hash)
          progress_token = meta[:progressToken] if meta.is_a?(Hash)
          return false unless progress_token.is_a?(String) || progress_token.is_a?(Integer)
          return false unless @server.implements_method?(body[:method])
          return false unless RequestEnvelope.modern?(params)

          RequestEnvelope.parse!(params, request: params)
          return true unless body[:method] == Methods::TOOLS_CALL

          tool = @server.tool_known_ahead_of_dispatch(params[:name])

          !tool.nil? && mcp_param_header_mismatch(tool, params, request).nil?
        rescue StandardError
          false
        end

        # The Rack streaming body of a request served with `stream_request_notifications:`. As `ListenStreamBody`,
        # it responds to `call` and not to `each`, and `first` turns the buffered-host mistake into guidance.
        class RequestStreamBody
          def initialize(&block)
            @block = block
          end

          def call(stream)
            @block.call(stream)
          end

          def first
            raise <<~MESSAGE
              The request was answered with a streaming SSE body, which cannot be buffered into a JSON response. \
              A host that cannot hold an SSE response open should construct the transport without `stream_request_notifications: true`.
              See the Rails (controller) section at https://ruby.sdk.modelcontextprotocol.io/server/transports/ for the hosting patterns.
            MESSAGE
          end
        end
        private_constant :RequestStreamBody

        # Answers a request on an SSE stream that stays open while its handler runs. The handler runs inside the body,
        # on the thread the host writes the response from, not on one of the transport's own: an application keeps
        # its thread-bound state, and nothing outlives the response.
        #
        # The stream is the request's notification sink for as long as the handler runs, and the response is its last frame.
        # A request whose response is suppressed (it was cancelled) ends the stream without one.
        def streamed_modern_response(body, body_string, session, auth_info, tool_call_check)
          response_body = RequestStreamBody.new do |stream|
            sink = { stream: stream, session: session, write_mutex: Mutex.new, keepalive_wakeup: ConditionVariable.new }

            registered = @mutex.synchronize { @modern_request_sinks[session.session_id] = sink unless @closing }
            next close_stream_safely(stream) unless registered

            begin
              start_request_stream_keepalive_thread(session.session_id, sink)

              response = @server.handle(body, session: session, auth_info: auth_info, tool_call_check: tool_call_check)

              finish_request_stream(sink, response)
            rescue StandardError => e
              @server.configuration.exception_reporter.call(e, { request: body_string })

              finish_request_stream(sink, {
                jsonrpc: "2.0",
                id: echoable_id(body[:id]),
                error: { code: JsonRpcHandler::ErrorCode::INTERNAL_ERROR, message: "Internal server error" },
              })
            ensure
              removed = @mutex.synchronize { @modern_request_sinks.delete(session.session_id) }
              if removed
                sink[:keepalive_wakeup].signal
                close_request_stream(sink)
              end
            end
          end

          [200, SSE_HEADERS.dup, response_body]
        end

        def close_request_stream(sink)
          sink[:write_mutex].synchronize { sink[:closed] = true }
          close_stream_safely(sink[:stream])
        end

        # Writes one frame to the response stream of a streamed request, under its write mutex so that it cannot land
        # inside a keepalive or after the response. Returns whether the frame was written.
        #
        # A write that fails or stalls past `stream_write_timeout:` means the client is no longer reading. On this
        # lifecycle closing the response stream is how a client cancels its request, so the request is cancelled:
        # its handler observes it as it would `notifications/cancelled`, and nothing more is written.
        def write_to_request_stream(sink, data)
          guarded_request_stream_write(sink) { push_to_stream(sink[:stream], data, subscription: sink) }
        end

        # The stream is marked closed before the write mutex is released, so a writer waiting on that mutex cannot put
        # its frame after one that failed part way. The cancellation runs outside the mutex: it calls the hooks of
        # the handler, which may themselves try to notify.
        def guarded_request_stream_write(sink)
          outcome = sink[:write_mutex].synchronize do
            next :skipped if sink[:closed]

            begin
              yield

              :written
            rescue *STREAM_WRITE_ERRORS
              sink[:closed] = true

              :failed
            end
          end

          sink[:session].cancel_all_incoming(reason: "The response stream was closed") if outcome == :failed

          outcome == :written
        end

        # The response may be large, so it is not held to one deadline as the frames above are: it is written in pieces,
        # each given `stream_write_timeout:` seconds. A client that takes each piece in that time receives all of it,
        # however long the whole takes, and one that does not is dropped. Nothing else would end this stream: it belongs
        # to no session, so until the write returns it holds the thread that serves the request and the keepalive waiting
        # on the mutex.
        def finish_request_stream(sink, response)
          return if response.nil?

          _response, response_json = modern_response_json(response)
          frame = sse_frame(response_json)

          sink[:write_mutex].synchronize do
            next if sink[:closed]

            sink[:closed] = true

            stream = sink[:stream]
            offset = 0

            while offset < frame.bytesize
              piece = frame.byteslice(offset, RESPONSE_FRAME_PIECE_BYTES)
              within_stream_write_timeout(stream, sink) { stream.write(piece) }
              offset += piece.bytesize
            end

            within_stream_write_timeout(stream, sink) { stream.flush }
          end
        rescue *STREAM_WRITE_ERRORS
          # The client went away before its response, or stopped reading it; there is no one left to answer.
        end

        # Writes keepalive comment frames to the response stream of a streamed request while its handler is quiet, so
        # an intermediary does not time the response out and a client that went away is noticed, and its request cancelled,
        # without waiting for the next notification. Ends with the request: `streamed_modern_response` removes the sink and
        # signals the wait.
        def start_request_stream_keepalive_thread(session_id, sink)
          return unless @listen_keepalive_interval

          Thread.new do
            loop do
              registered = @mutex.synchronize do
                next false unless @modern_request_sinks[session_id].equal?(sink)

                sink[:keepalive_wakeup].wait(@mutex, @listen_keepalive_interval)
                @modern_request_sinks[session_id].equal?(sink)
              end

              break unless registered

              # A stream that is closed gets no more frames, so there is nothing left to keep alive.
              break unless guarded_request_stream_write(sink) { push_ping_to_stream(sink[:stream], subscription: sink) }
            end
          rescue StandardError => e
            @server.configuration.exception_reporter.call(e, { session_id: session_id, error: "Request stream keepalive failed" })
          end
        end

        # Enforces the SEP-2575 header/body match rules (`-32020`, HTTP 400): the `MCP-Protocol-Version` header
        # MUST match the `_meta`-carried version, and the `Mcp-Method` / `Mcp-Name` mirror headers MUST be present
        # and match the body.
        def validate_modern_headers(request, body, header_version)
          params = body[:params]
          meta_version = params.is_a?(Hash) && params[:_meta].is_a?(Hash) ? params.dig(:_meta, :"io.modelcontextprotocol/protocolVersion") : nil
          if meta_version && meta_version != header_version
            return header_mismatch_response(
              "MCP-Protocol-Version header value '#{printable_value(header_version)}' does not match body value '#{printable_value(meta_version)}'",
              body[:id],
            )
          end

          # `Mcp-Method` is required on every modern POST and `Mcp-Name` on the name-bearing methods:
          # the spec lists a missing required standard header among the validation failures that MUST be rejected,
          # and the TypeScript SDK enforces presence the same way. Absence cannot be treated as "nothing to compare":
          # the headers exist so intermediaries can route without parsing bodies, and a client that omits them
          # defeats that contract silently.
          method_header = request.env["HTTP_MCP_METHOD"]
          if method_header.to_s.empty?
            return header_mismatch_response(
              "Mcp-Method header is required on the modern path",
              body[:id],
            )
          end
          if method_header != body[:method]
            return header_mismatch_response(
              "Mcp-Method header value '#{printable_value(method_header)}' does not match body value '#{printable_value(body[:method])}'",
              body[:id],
            )
          end

          name_member = name_member_for(body[:method])
          if name_member
            body_name = params.is_a?(Hash) ? params[name_member] : nil
            name_header = request.env["HTTP_MCP_NAME"]
            if body_name
              if name_header.to_s.empty?
                return header_mismatch_response(
                  "Mcp-Name header is required for `#{printable_value(body[:method])}`",
                  body[:id],
                )
              end

              decoded_name = decode_header_value(name_header)
              if decoded_name != body_name
                return header_mismatch_response(
                  "Mcp-Name header value '#{printable_value(decoded_name)}' does not match body value '#{printable_value(body_name)}'",
                  body[:id],
                )
              end
            end
          end

          nil
        end

        # `events/poll` of the Events extension (SEP-3415) names its event type in `Mcp-Name` as well, on a server that
        # serves events; on one that does not, the method does not exist and is answered as such, not for its headers.
        def name_member_for(method)
          return :name if method == Methods::EVENTS_POLL && !@server.events.nil?

          NAME_MEMBER_BY_METHOD[method]
        end

        # Enforces the SEP-2243 server behavior for custom headers (`-32020`, HTTP 400) on a modern `tools/call`: each
        # `x-mcp-header` parameter of the called tool must have its `Mcp-Param-{Name}` header present exactly when the body
        # carries a value for it, agreeing with that value once a `=?base64?...?=` sentinel is decoded, and a malformed
        # sentinel is refused outright. The comparison runs before the tool does, on the schema the server serves this caller
        # in `tools/list`, so the body a handler acts on is the one an intermediary routed on: the dispatcher calls this
        # with the tool it resolved for the call, which with a `tools_list_handler` is the one the block returned.
        # A tool that is not found never reaches it, one whose declarations are invalid (a conforming client drops such
        # a tool and sends no headers for it) is not checked, and headers for parameters no declaration names are ignored,
        # as the spec asks of any server that does not recognize them. The message names the header and the argument,
        # not their values; `nil` means the headers agree.
        #
        # Rack folds header names into `HTTP_` keys with `-` as `_`, so `Mcp-Param-Region-A` and `Mcp-Param-Region_A` land
        # on one key; a token that differs only in that way is the schema author's choice, and the value still has to
        # agree with the body.
        def mcp_param_header_mismatch(tool, params, request)
          return unless params.is_a?(Hash)

          scan = tool.input_schema.mcp_param_headers
          return unless scan[:valid] && !scan[:declarations].empty?

          arguments = params[:arguments] || {}
          return unless arguments.is_a?(Hash)

          McpParamHeaders.mismatch(scan[:declarations], arguments) do |header_name|
            header_bytes(request, "HTTP_#{header_name.upcase.tr("-", "_")}")
          end
        end

        # Serves `subscriptions/listen` (SEP-2575): opens a long-lived SSE stream whose first message is
        # `notifications/subscriptions/acknowledged` with the subset of requested notification types
        # the server agreed to honor. Notifications delivered on the stream carry `io.modelcontextprotocol/subscriptionId`
        # (= the listen request id) in `_meta`. A graceful teardown (transport `close`) sends a `SubscriptionsListenResult`
        # response; an abrupt disconnect sends nothing. A keepalive comment frame is written every
        # `listen_keepalive_interval` seconds so a dropped connection frees its slot.
        def handle_subscriptions_listen(body, auth_info: nil)
          request_id = body[:id]
          params = body[:params]

          # The method is served here instead of through `Server#handle`, so the envelope checks `JsonRpcHandler` makes
          # for every other request are made here.
          unless JsonRpcHandler.valid_version?(body[:jsonrpc])
            return invalid_request_response("Invalid Request: JSON-RPC version must be 2.0", request_id: echoable_id(request_id))
          end

          # A listen frame without an id could never receive stream teardown correlation.
          unless request_id
            return invalid_request_response("Invalid Request: subscriptions/listen requires an id")
          end

          # The id is echoed in every message of the stream, so one that the MCP schema does not allow (anything but
          # a String or an Integer) or that cannot be written back as JSON (a String holding bytes that are not valid UTF-8
          # parses, but does not generate) is refused here, while the refusal can still answer without an id, rather than
          # being stamped on the stream or surfacing as a failed write after the stream has been registered.
          unless JsonRpcHandler.valid_id?(request_id)
            return invalid_request_response("Invalid Request: subscriptions/listen id must be a string or an integer")
          end

          begin
            if RequestEnvelope.modern?(params)
              envelope = RequestEnvelope.parse!(params, request: params)
            else
              return invalid_request_response("Invalid Request: modern requests require the SEP-2575 `_meta` envelope")
            end
          rescue Server::RequestHandlerError => e
            return json_rpc_error_response(
              status: 400,
              code: e.error_code || JsonRpcHandler::ErrorCode::INVALID_REQUEST,
              message: e.message,
              data: e.error_data,
              id: request_id,
            )
          end

          filter = params[:notifications]
          unless filter.is_a?(Hash)
            return json_rpc_error_response(
              status: 400,
              code: JsonRpcHandler::ErrorCode::INVALID_PARAMS,
              message: "Invalid params: subscriptions/listen requires a `notifications` filter object",
              id: request_id,
            )
          end

          if (problem = resource_subscriptions_problem(filter))
            return json_rpc_error_response(
              status: 400,
              code: JsonRpcHandler::ErrorCode::INVALID_PARAMS,
              message: "Invalid params: subscriptions/listen #{problem}",
              id: request_id,
            )
          end

          if (problem = task_ids_problem(filter))
            return json_rpc_error_response(
              status: 400,
              code: JsonRpcHandler::ErrorCode::INVALID_PARAMS,
              message: "Invalid params: subscriptions/listen #{problem}",
              id: request_id,
            )
          end

          # Requesting task status notifications requires the tasks extension in the request's client capabilities (SEP-2663 MUST).
          if filter[:taskIds] && !Tasks.declared_by_client?(envelope.client_capabilities)
            return json_rpc_error_response(
              status: 400,
              code: ErrorCodes::MISSING_REQUIRED_CLIENT_CAPABILITY,
              message: "Missing required client capability",
              data: { requiredCapabilities: Tasks.required_capabilities },
              id: request_id,
            )
          end

          # Best-effort cap check before committing to the SSE response; the registration inside
          # `listen_sse_body` re-checks atomically for the race between two concurrent listens
          # crossing the cap together.
          if listen_subscriptions_full?
            return too_many_listen_subscriptions_response(request_id)
          end

          honored = honored_filter(filter, meta: params[:_meta], envelope: envelope, auth_info: auth_info)

          # The acknowledgement echoes the honored filter, whose resource URIs are client-supplied strings,
          # so it is encoded before the stream is committed to: a URI that cannot be written as JSON is
          # refused with a 400 instead of failing the first write after the stream was registered.
          unless (acknowledgement = listen_acknowledgement_json(request_id, honored))
            return json_rpc_error_response(
              status: 400,
              code: JsonRpcHandler::ErrorCode::INVALID_PARAMS,
              message: "Invalid params: subscriptions/listen `notifications` must be valid UTF-8",
              id: request_id,
            )
          end

          [200, SSE_HEADERS.dup, listen_sse_body(request_id, honored, acknowledgement, auth_info)]
        end

        # The `notifications/subscriptions/acknowledged` frame for a listen stream as JSON, or `nil` when
        # the request id or the honored filter holds a string JSON cannot encode.
        def listen_acknowledgement_json(request_id, honored)
          {
            jsonrpc: "2.0",
            method: Methods::NOTIFICATIONS_SUBSCRIPTIONS_ACKNOWLEDGED,
            params: {
              notifications: honored,
              _meta: { RequestEnvelope::SUBSCRIPTION_ID_META_KEY.to_sym => request_id },
            },
          }.to_json
        rescue JSON::GeneratorError
          nil
        end

        # The id a refusal built here can echo: an Integer, or a String that is valid UTF-8. A String holding other
        # bytes would make the body's `to_json` raise, so the refusal carries no id, as for an id it could not read.
        def echoable_id(id)
          return id if id.is_a?(Integer) || (id.is_a?(String) && id.valid_encoding?)

          nil
        end

        # Answered before anything echoes the id: every refusal and response below writes it back.
        def oversized_id_response
          invalid_request_response("Invalid Request: id must be an integer of at most #{JsonRpcHandler::MAX_INTEGER_ID_BITS} bits")
        end

        def listen_subscriptions_full?
          return false unless @max_listen_subscriptions

          @mutex.synchronize { @listen_subscriptions.size >= @max_listen_subscriptions }
        end

        def too_many_listen_subscriptions_response(request_id)
          json_rpc_error_response(
            status: 503,
            code: JsonRpcHandler::ErrorCode::INTERNAL_ERROR,
            message: "Service unavailable: maximum concurrent subscriptions/listen streams (#{@max_listen_subscriptions}) reached",
            id: request_id,
          )
        end

        # The Rack streaming body of a `subscriptions/listen` response. It responds to `call`
        # and deliberately not to `each`, so Rack keeps classifying it as a streaming body;
        # `first` exists only to turn the buffered-host mistake (e.g. `render(json: body.first)`
        # in the Rails controller pattern) from a bare `NoMethodError` into guidance naming the fix.
        class ListenStreamBody
          def initialize(&block)
            @block = block
          end

          def call(stream)
            @block.call(stream)
          end

          def first
            raise <<~MESSAGE
              subscriptions/listen returned a streaming SSE body, which cannot be buffered into a JSON response. \
              A host that cannot hold an SSE response open should construct the transport with `serve_subscriptions_listen: false`, \
              so the method is answered as unimplemented instead.
              See the Rails (controller) section at https://ruby.sdk.modelcontextprotocol.io/server/transports/ for the hosting patterns.
            MESSAGE
          end
        end
        private_constant :ListenStreamBody

        # The body registers the stream and returns, leaving the response open like
        # the legacy GET stream (`create_sse_body`).
        #
        # Registration and activation are split on purpose: the entry is inserted inactive
        # (reserving the cap slot atomically), the acknowledgement is written outside the registry lock,
        # and only then does the entry become eligible for delivery. A concurrent notification between
        # the insert and the acknowledgement write skips the inactive entry,
        # enforcing the SEP-2575 rule that no notification precedes the acknowledgement.
        #
        # The acknowledgement write holds the stream's write mutex, which `teardown_listen_subscriptions` also takes
        # before it marks an entry closed. The two therefore cannot interleave: the acknowledgement either lands
        # before the result, or, if the transport closed first, is not written at all and the stream just closes,
        # so no stream ever carries a result ahead of its acknowledgement.
        #
        # The entry is keyed by an identifier minted here, not by the request id: that id is unique only among
        # the requesting client's own in-flight requests, and two clients that pick the same one must each get
        # their stream, stamped with the id they sent.
        def listen_sse_body(request_id, honored, acknowledgement, auth_info = nil)
          ListenStreamBody.new do |stream|
            subscription_key = SecureRandom.uuid
            subscription = nil
            # The entry keeps the list-changed flags of the honored filter and the URIs as a frozen Set, both built ahead of the registry lock:
            # delivery looks each notification's URI up in constant time, so neither the matching cost nor the lock hold grows with
            # the number of URIs a stream named. The entry does not keep the Array the acknowledgement echoes; that one lives only as long as
            # the host keeps this response body.
            entry_filter = honored.reject { |name, _value| name == :resourceSubscriptions || name == :taskIds }
            resource_uris = Set.new(honored[:resourceSubscriptions] || []).freeze
            task_ids = Set.new(honored[:taskIds] || []).freeze

            @mutex.synchronize do
              next if @closing

              unless @max_listen_subscriptions && @listen_subscriptions.size >= @max_listen_subscriptions
                # The expiry of the token that authenticated the listen request is kept with the stream
                # so the keepalive loop and the delivery path can close the stream once that token expires.
                subscription = {
                  request_id: request_id, stream: stream, filter: entry_filter, resource_uris: resource_uris, task_ids: task_ids, active: false,
                  write_mutex: Mutex.new, keepalive_wakeup: ConditionVariable.new,
                  expires_at: stream_token_expiry(auth_info),
                }
                @listen_subscriptions[subscription_key] = subscription
              end
            end

            if subscription.nil?
              close_stream_safely(stream)
            else
              begin
                acknowledged = subscription[:write_mutex].synchronize do
                  next false if subscription[:closed]

                  push_to_stream(stream, acknowledgement, subscription: subscription)

                  # Set on the entry itself, not through the registry: a concurrent close may already have cleared the registry
                  # while its result write waits on this mutex, and that write must still find the stream acknowledged.
                  # Set under the registry lock as well, since that is the lock the delivery snapshot reads the flag under.
                  # This is the one place a write mutex is held while the registry lock is taken; it stays deadlock-free only
                  # as long as no path takes a write mutex inside `@mutex.synchronize`, so resolve entries under `@mutex`,
                  # release it, then write.
                  @mutex.synchronize { subscription[:active] = true }

                  true
                end

                # An acknowledgement skipped because the entry was marked closed leaves the stream to the path that marked
                # it, the teardown, which closes the stream itself once it holds the write mutex.
                start_listen_keepalive_thread(subscription_key, request_id) if acknowledged
              rescue *STREAM_WRITE_ERRORS
                close_removed_listen_stream(subscription) if remove_listen_subscription(subscription_key)
              end
            end
          end
        end

        # Periodically writes an SSE keepalive comment frame to a listen stream so a silently dropped
        # connection is detected and its slot freed, rather than held until the next fan-out write.
        # Mirrors the legacy GET stream's `start_keepalive_thread`; a comment frame (not a data frame)
        # cannot corrupt an interleaved notification's JSON.
        #
        # The wait between pings is a condition variable wait under `@mutex`, not a plain sleep:
        # the presence check and the wait happen under the same lock that removals signal from,
        # so a removal cannot slip in between them and a thread waiting out its interval wakes
        # at once when its entry goes, whichever path removed it. A thread already past the wait,
        # in a ping, finishes that write first and then finds its entry gone.
        def start_listen_keepalive_thread(subscription_key, request_id)
          return unless @listen_keepalive_interval

          Thread.new do
            loop do
              registered = @mutex.synchronize do
                subscription = @listen_subscriptions[subscription_key]
                next false unless subscription
                # Checked ahead of each tick so the stream does not outlive the token that opened it.
                # Revocation is not re-checked: the reference SDKs verify a stream at open only.
                next false if token_expiry_passed?(subscription[:expires_at])

                # The wait is cut short at the stream's deadline, so the stream ends at that deadline rather than
                # up to one interval after it, and a deadline that passed during the wait ends the loop before the ping.
                subscription[:keepalive_wakeup].wait(@mutex, listen_keepalive_wait(subscription[:expires_at]))

                @listen_subscriptions.key?(subscription_key) && !token_expiry_passed?(subscription[:expires_at])
              end
              break unless registered

              send_listen_keepalive_ping(subscription_key)
            end
          rescue *STREAM_WRITE_ERRORS
            # The peer went away; the ensure frees the slot. A dropped listen stream is the normal
            # way this loop ends, so it is not reported.
          rescue StandardError => e
            # The request id is taken from the caller rather than the registry: a delivery failure may have
            # removed the entry already, and the report should still name the stream.
            @server.configuration.exception_reporter.call(e, { subscription_id: request_id })
          ensure
            # Through the helper, so the entry is marked closed here as it is for every other removal.
            subscription = remove_listen_subscription(subscription_key)
            close_removed_listen_stream(subscription) if subscription
          end
        end

        # Resolves the entry under the registry lock, then writes outside it so a stalled reader cannot
        # block every other subscription on `@mutex`. The write itself holds the stream's write mutex,
        # like notification delivery and the closing result: the comment frame then cannot land between
        # the bytes of a notification or after the closing result, and once teardown has marked
        # the entry closed the ping is skipped. A write error propagates to end the keepalive loop.
        def send_listen_keepalive_ping(subscription_key)
          subscription = @mutex.synchronize { @listen_subscriptions[subscription_key] }
          return unless subscription

          subscription[:write_mutex].synchronize do
            next if subscription[:closed]

            push_ping_to_stream(subscription[:stream], subscription: subscription)
          end
        end

        # The deadline at which a stream authenticated by `auth_info` is closed: whichever comes first of the token's own
        # expiry and `max_stream_lifetime:` seconds from now. Only the deadline is retained with the stream,
        # never the `AccessToken` itself, which would park the raw bearer credential in `@sessions` or `@listen_subscriptions`
        # for the life of the stream. The cap is what bounds a stream whose token reports no expiry (`exp` is optional in
        # an RFC 7662 introspection response), so "a stream does not outlive its credential" holds even when the credential
        # never says when it ends. A stream opened without a token is not capped: there is no credential to bound,
        # and capping it would change a transport used without `token_verifier:`.
        def stream_token_expiry(auth_info)
          return unless auth_info

          deadlines = []
          token_expiry = auth_info.expires_at if auth_info.respond_to?(:expires_at)
          # A custom verifier that breaks the `AccessToken` contract with an expiry that is not a number must not fail
          # the stream while it is being set up: the value is ignored and only the cap applies.
          deadlines << token_expiry if token_expiry.is_a?(Numeric)
          deadlines << Time.now.to_i + @max_stream_lifetime if @max_stream_lifetime

          deadlines.min
        end

        # Same rule as `AccessToken#expired?`: no expiry means the token never expires here.
        def token_expiry_passed?(expires_at)
          !expires_at.nil? && expires_at <= Time.now.to_i
        end

        # Seconds the listen keepalive thread waits before its next tick: the interval, or the time left until
        # the stream's deadline when that comes first. The floor keeps a deadline a few microseconds away from
        # turning into a zero-length wait.
        def listen_keepalive_wait(expires_at)
          return @listen_keepalive_interval if expires_at.nil?

          [[expires_at - Time.now.to_f, LISTEN_DEADLINE_WAIT_FLOOR].max, @listen_keepalive_interval].min
        end

        # Per SEP-2575, the server MUST NOT send notification types the client has not requested,
        # and the acknowledgement only includes types the server actually supports
        # (derived from its declared capabilities). Resource URIs are further narrowed to those
        # the server's `resources_subscribe_handler` accepts; the field is omitted when none remain.
        def honored_filter(filter, meta: nil, envelope: nil, auth_info: nil)
          capabilities = @server.capabilities
          honored = {}
          honored[:toolsListChanged] = true if filter[:toolsListChanged] && capability_flag?(capabilities, :tools, :listChanged)
          honored[:promptsListChanged] = true if filter[:promptsListChanged] && capability_flag?(capabilities, :prompts, :listChanged)
          honored[:resourcesListChanged] = true if filter[:resourcesListChanged] && capability_flag?(capabilities, :resources, :listChanged)

          subscriptions = filter[:resourceSubscriptions]
          if capability_flag?(capabilities, :resources, :subscribe) && subscriptions.is_a?(Array) && !subscriptions.empty?
            uris = @server.subscribable_resource_uris(subscriptions, meta: meta, envelope: envelope, auth_info: auth_info)
            honored[:resourceSubscriptions] = uris unless uris.empty?
          end

          # `notifications/tasks` per task id (SEP-2663), honored only when the server declares the tasks extension,
          # and only for the tasks of the principal that listens: the notification carries the task's result.
          task_ids = filter[:taskIds]
          if capabilities.dig(:extensions, Tasks::EXTENSION_ID) && task_ids.is_a?(Array) && !task_ids.empty?
            owned = @server.owned_task_ids(task_ids, auth_info: auth_info)
            honored[:taskIds] = owned unless owned.empty?
          end

          honored
        end

        # Checks a listen filter's `resourceSubscriptions` against the schema, which types it as an optional array of strings,
        # so a member that is present but `null` is refused like any other non-array; against `MAX_RESOURCE_SUBSCRIPTION_URIS`;
        # and against `max_resource_subscription_bytes`, returning the problem to report or `nil`. Duplicates are dropped before
        # the bounds are measured, since they are dropped before storage too. The checks run whether or not the server declares
        # the `subscribe` capability: a request that violates the schema is invalid regardless of what would be honored,
        # and the bounds are limits on the request itself, like `max_request_bytes`, not on what the server would retain from it.
        def resource_subscriptions_problem(filter)
          return unless filter.key?(:resourceSubscriptions)

          subscriptions = filter[:resourceSubscriptions]
          unless subscriptions.is_a?(Array) && subscriptions.all? { |uri| uri.is_a?(String) }
            return "`resourceSubscriptions` must be an array of strings"
          end

          distinct = subscriptions.uniq
          if distinct.size > MAX_RESOURCE_SUBSCRIPTION_URIS
            return "`resourceSubscriptions` exceeds #{MAX_RESOURCE_SUBSCRIPTION_URIS} URIs"
          end
          return unless @max_resource_subscription_bytes
          return if distinct.sum(&:bytesize) <= @max_resource_subscription_bytes

          "`resourceSubscriptions` exceeds #{@max_resource_subscription_bytes} bytes"
        end

        # Checks a listen filter's `taskIds` (SEP-2663) the way `resource_subscriptions_problem` checks `resourceSubscriptions`:
        # an array of strings, of at most `MAX_TASK_ID_SUBSCRIPTIONS` distinct ids. Returns the problem to report or `nil`.
        def task_ids_problem(filter)
          return unless filter.key?(:taskIds)

          task_ids = filter[:taskIds]
          unless task_ids.is_a?(Array) && task_ids.all? { |task_id| task_id.is_a?(String) }
            return "`taskIds` must be an array of strings"
          end
          return if task_ids.uniq.size <= MAX_TASK_ID_SUBSCRIPTIONS

          "`taskIds` exceeds #{MAX_TASK_ID_SUBSCRIPTIONS} ids"
        end

        # Reads a nested capability flag tolerating both symbol and string keys, since user-supplied capability hashes arrive
        # in either form. The flag that promises delivery (`listChanged` / `subscribe`) decides honoring, the same derivation
        # `Server#discover` uses for its era-aware capability stripping; the mere presence of the primitive's capability is not enough.
        def capability_flag?(capabilities, name, flag)
          value = capabilities[name] || capabilities[name.to_s]
          return false unless value.is_a?(Hash)

          !!(value[flag] || value[flag.to_s])
        end

        # Maps a change notification onto its typed `MCP::Subscriptions` event, or `nil` for methods that do not
        # feed `subscriptions/listen` streams (progress, log, and the other request- or session-scoped notifications).
        def subscription_event_for(method, params)
          Subscriptions.event_from_wire(method, params)
        end

        def detach_from_subscription_bus
          @subscription_bus_detached = true
          unsubscribe = @subscription_bus_unsubscribe
          @subscription_bus_unsubscribe = nil
          unsubscribe&.call
        rescue => e
          report_subscription_bus_failure(e, "Subscription bus unsubscribe failed")
        end

        # A reporter that raises is ignored here, unlike elsewhere in the transport: these reports are made on the reader
        # thread of a broker, which the exception would end, inside `close`, whose teardown it would stop,
        # and ahead of the other deliveries of a change, which it would cost the streams of this worker.
        def report_subscription_bus_failure(exception, error)
          @server.configuration.exception_reporter.call(exception, { error: error })
        rescue StandardError
          nil
        end

        # Delivers a bus event (published locally or by another worker) to the matching listen streams.
        # An event kind this transport does not know is ignored, so a newer publisher sharing the bus
        # does not break an older worker.
        def deliver_event_to_listen_subscriptions(event)
          case event
          when Subscriptions::ToolsListChanged
            deliver_to_listen_subscriptions(Methods::NOTIFICATIONS_TOOLS_LIST_CHANGED, nil)
          when Subscriptions::PromptsListChanged
            deliver_to_listen_subscriptions(Methods::NOTIFICATIONS_PROMPTS_LIST_CHANGED, nil)
          when Subscriptions::ResourcesListChanged
            deliver_to_listen_subscriptions(Methods::NOTIFICATIONS_RESOURCES_LIST_CHANGED, nil)
          when Subscriptions::ResourceUpdated
            deliver_to_listen_subscriptions(Methods::NOTIFICATIONS_RESOURCES_UPDATED, { uri: event.uri })
          when Subscriptions::TaskStatusChanged
            deliver_to_listen_subscriptions(Methods::NOTIFICATIONS_TASKS, event.task)
          when Subscriptions::TaskRequest
            # Every process receives the request; the server acts on it only for a task it runs.
            @server.handle_task_request(event)
          end
        end

        # Fans a notification out to every `subscriptions/listen` stream whose honored filter opted in to it,
        # stamping the correlating `subscriptionId` into `_meta`. Matching against the honored filter
        # (not the requested one) enforces the MUST NOT-send-unrequested-types rule.
        def deliver_to_listen_subscriptions(method, params)
          field = LISTEN_FILTER_FIELDS[method]
          if field.nil? && method != Methods::NOTIFICATIONS_RESOURCES_UPDATED && method != Methods::NOTIFICATIONS_TASKS
            return
          end

          # Only the snapshot of active entries is taken under `@mutex`, one pass over the entries as before;
          # the matching and the stream writes happen outside it, so neither the number of URIs the streams named
          # nor a slow or stalled subscriber can hold the transport's lock, matching the legacy delivery paths.
          # An inactive entry has not finished writing its acknowledgement yet;
          # delivering to it would put a notification ahead of the acknowledgement.
          # An active entry whose token deadline has passed is closed here instead of delivered to, so the deadline
          # holds on a transport whose keepalive is disabled as well. An expired entry still inactive is skipped
          # like any inactive one and caught by the next delivery once its acknowledgement is written.
          expired_keys = []
          candidates = @mutex.synchronize do
            @listen_subscriptions.select do |key, subscription|
              next false unless subscription[:active]
              next true unless token_expiry_passed?(subscription[:expires_at])

              expired_keys << key
              false
            end
          end

          expired_keys.each do |key|
            subscription = remove_listen_subscription(key)

            close_removed_listen_stream(subscription) if subscription
          end

          uri = params.is_a?(Hash) ? params[:uri] || params["uri"] : nil
          task_id = params.is_a?(Hash) ? params[:taskId] || params["taskId"] : nil
          matched = candidates.select do |_key, subscription|
            if field
              subscription[:filter][field]
            elsif method == Methods::NOTIFICATIONS_TASKS
              subscription[:task_ids].include?(task_id)
            else
              subscription[:resource_uris].include?(uri)
            end
          end

          matched.each do |subscription_key, subscription|
            meta = { RequestEnvelope::SUBSCRIPTION_ID_META_KEY.to_sym => subscription[:request_id] }
            # Params that crossed a bus as JSON may carry a `"_meta"` of their own under a String key. Merged with the Symbol key below,
            # the frame would hold two `_meta` members, which the JSON generator refuses or writes twice.
            notification_params = (params || {}).reject { |key, _value| key == "_meta" }.merge(_meta: meta)
            notification = { jsonrpc: "2.0", method: method, params: notification_params }

            begin
              expired = false

              # The per-stream write mutex orders this write against a concurrent graceful teardown:
              # once teardown has marked the entry closed and written its `SubscriptionsListenResult`,
              # a delivery that snapshotted the entry before the registry was cleared skips it instead
              # of writing after the final message.
              subscription[:write_mutex].synchronize do
                next if subscription[:closed]

                if token_expiry_passed?(subscription[:expires_at])
                  expired = true
                  next
                end

                push_to_stream(subscription[:stream], notification, subscription: subscription)
              end

              close_removed_listen_stream(subscription) if expired && remove_listen_subscription(subscription_key)
            rescue *STREAM_WRITE_ERRORS => e
              report_stream_write_failure(e, { subscription_id: subscription[:request_id], error: "Failed to send notification" })

              # Closed only when the removal is this path's own, as every other removal path does: the keepalive loop,
              # a token expiry, or the teardown that removed the entry first closes the stream itself.
              close_removed_listen_stream(subscription) if remove_listen_subscription(subscription_key)
            end
          end
        end

        # Reports a write that failed on one stream of a delivery. A reporter that raises is ignored here, unlike elsewhere in the transport:
        # the exception would leave the failed stream registered and cost the streams the delivery has not reached yet the message.
        def report_stream_write_failure(exception, context)
          @server.configuration.exception_reporter.call(exception, context)
        rescue StandardError
          nil
        end

        def remove_listen_subscription(subscription_key)
          @mutex.synchronize do
            subscription = @listen_subscriptions.delete(subscription_key)
            if subscription
              # Marked closed as teardown does, so a delivery or keepalive that took the entry before the removal skips it under
              # the write mutex instead of writing to a stream being closed. The flag is set without taking the write mutex,
              # which must never be taken inside `@mutex`: a write that checks the flag from here on skips, and one already
              # past its check lands before the stream closes, since `close_removed_listen_stream` waits for the write mutex.
              subscription[:closed] = true
              subscription[:keepalive_wakeup].signal
            end

            subscription
          end
        end

        # Closes a subscription's stream while excluding concurrent writes. The write mutex, taken here outside
        # `@mutex`, makes the close wait for a write already past its `closed` check, so that write completes or fails
        # before the stream is closed, and a write that takes the mutex afterwards sees `closed` and skips. Teardown
        # gets the same ordering by setting `closed` under the write mutex itself.
        def close_removed_listen_stream(subscription)
          subscription[:write_mutex].synchronize { close_stream_safely(subscription[:stream]) }
        end

        # Graceful teardown (SEP-2575): each open listen stream receives its `SubscriptionsListenResult` response
        # before the stream closes. The results are written on a helper thread that is waited for at most `timeout`
        # seconds in all, because a peer that stopped reading stalls the write of its result, or a delivery already
        # holding the stream's write mutex, for as long as its socket buffers stay full. Once the time is up, every stream
        # still open is closed from here: closing a Ruby IO ends a write stalled on it with an `IOError` the helper rescues,
        # while a stream object of another kind may keep the helper blocked, which no longer holds `close`. Either way
        # the stream goes without its result, like one whose acknowledgement was never written. The helper is left
        # to finish on its own rather than killed, so a write mutex is never dropped in the middle of a write.
        def teardown_listen_subscriptions(timeout: LISTEN_TEARDOWN_TIMEOUT)
          removed = @mutex.synchronize do
            subscriptions = @listen_subscriptions.dup
            @listen_subscriptions.clear

            subscriptions.each_value do |subscription|
              subscription[:keepalive_wakeup].signal
            end

            subscriptions
          end
          return if removed.empty?

          # Whichever side takes an entry out of `pending` closes its stream: the helper after the write, or `close` once
          # the time is up. Claiming before closing keeps a stream from being closed by both in either order.
          pending = removed.dup
          pending_mutex = Mutex.new
          writer = Thread.new do
            removed.each do |subscription_key, subscription|
              write_listen_closing_result(subscription)
              close_stream_safely(subscription[:stream]) if pending_mutex.synchronize { pending.delete(subscription_key) }
            end
          end

          begin
            writer.join(timeout)
          rescue StandardError
            # A helper that died with an exception has stopped writing; the streams it did not finish are closed below.
          end

          left = pending_mutex.synchronize do
            subscriptions = pending.values
            pending.clear
            subscriptions
          end
          left.each { |subscription| close_stream_safely(subscription[:stream]) }
        end

        # Marking the entry closed and writing the result under the stream's write mutex orders
        # this against in-flight deliveries and against the acknowledgement write: each one either lands
        # before the result or observes `closed` and skips, keeping the graceful result the stream's final message.
        # The stream is left open for the caller to close.
        def write_listen_closing_result(subscription)
          subscription[:write_mutex].synchronize do
            # Already marked by a write that ran into its deadline: the last frame on the stream may be cut short,
            # and the stream may still be open because its close was abandoned, so the result must not follow it.
            next if subscription[:closed]

            subscription[:closed] = true

            # A stream whose acknowledgement was never written gets no result either: SEP-2575 makes
            # the acknowledgement the first message, so the stream closes abruptly and the client re-sends.
            next unless subscription[:active]

            begin
              send_to_stream(subscription[:stream], {
                jsonrpc: "2.0",
                id: subscription[:request_id],
                result: {
                  # `SubscriptionsListenResult` is served at the transport layer and never
                  # passes through the dispatch path, so the REQUIRED 2026-07-28 `resultType` is
                  # stamped at its construction site.
                  resultType: ResultType::COMPLETE,
                  _meta: { RequestEnvelope::SUBSCRIPTION_ID_META_KEY.to_sym => subscription[:request_id] },
                },
              })
            rescue *STREAM_WRITE_ERRORS
              nil
            end
          end
        rescue StandardError => e
          # Reported rather than raised: on the helper thread an error would end the teardown of every stream after this one,
          # and `close` is past waiting for it by the time a stalled write fails. A reporter that raises is dropped for
          # the same reason.
          begin
            @server.configuration.exception_reporter.call(
              e,
              { subscription_id: subscription[:request_id], error: "Failed to close listen stream" },
            )
          rescue StandardError
            nil
          end
        end

        # A client-supplied value for an error message or `data` member. A header value reaches the transport as
        # ASCII-8BIT from a Rack server, or tagged UTF-8 from a test request or a framework, and a body value comes
        # out of the JSON parser; a value holding bytes that are not valid UTF-8 would make the response's `to_json`
        # raise and turn the intended 400 into a 500 with an exception report. Such bytes are replaced with U+FFFD;
        # a valid value comes through unchanged.
        def printable_value(value)
          value.to_s.dup.force_encoding(Encoding::UTF_8).scrub
        end

        def header_mismatch_response(message, id)
          json_rpc_error_response(
            status: 400,
            code: ErrorCodes::HEADER_MISMATCH,
            message: "Header mismatch: #{message}",
            id: echoable_id(id),
          )
        end

        # Mirrors `MCP::Client::HTTP#encode_header_value`: a value wrapped as `=?base64?<base64>?=` decodes to
        # its original UTF-8 string; anything else is taken verbatim. Duplicated here because the client transport
        # requires faraday, which servers do not depend on.
        def decode_header_value(value)
          match = value.match(/\A=\?base64\?(.*)\?=\z/m)
          return value unless match

          match[1].unpack1("m0").force_encoding(Encoding::UTF_8)
        rescue ArgumentError
          value
        end

        # Each modern request is self-contained: handlers run against an ephemeral per-request `ServerSession` locked to
        # the modern era. The session carries a fresh unregistered `session_id` so notification and server-initiated-request plumbing
        # keyed by session lookup degrades gracefully (delivery returns `false`) instead of broadcasting to unrelated legacy sessions
        # via the `session_id.nil?` branch.
        def modern_session
          ServerSession.new(server: @server, transport: self, session_id: SecureRandom.uuid, era: :modern)
        end

        def modern_http_status(response)
          error_code = response.is_a?(Hash) ? response.dig(:error, :code) : nil
          if error_code.nil?
            200
          elsif error_code == JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND
            404
          elsif MODERN_BAD_REQUEST_CODES.include?(error_code)
            400
          else
            200
          end
        end

        def handle_post(request, body_string: nil)
          required_types = @enable_json_response ? REQUIRED_POST_ACCEPT_TYPES_JSON : REQUIRED_POST_ACCEPT_TYPES_SSE
          accept_error = validate_accept_header(request, required_types)
          return accept_error if accept_error

          content_type_error = validate_content_type(request)
          return content_type_error if content_type_error

          if body_string.nil?
            body_string = read_bounded_body(request)
            return payload_too_large_response if body_string.nil?
          end

          session_id = extract_session_id(request)

          begin
            body = parse_request_body(body_string)
          rescue InvalidJsonError
            return invalid_json_response
          end

          # Streamable HTTP (2025-11-25) requires a single JSON-RPC message object per POST.
          # Batched/array bodies are not supported; reject with `-32600` instead of falling through to
          # a malformed Rack response.
          unless body.is_a?(Hash)
            return invalid_request_response("Invalid Request: JSON-RPC body must be a single request object")
          end

          return oversized_id_response if JsonRpcHandler.oversized_integer_id?(body[:id])

          # Header-primary routing sends sessionless modern traffic to `handle_modern` before this method runs,
          # so a body carrying the modern `_meta` triple (SEP-2575) arrives here in two shapes only.
          # Bound to a session under a dual-era header (2026-07-28), it is a lifecycle violation: the session
          # already negotiated the legacy lifecycle via `initialize`, and a connection can never change eras
          # (mirroring the stdio era lock). Otherwise the header is missing or names a stable-only version,
          # which violates the header/body match requirement and would fall through the legacy path via
          # the header default; reject that as a header mismatch.
          if RequestEnvelope.modern?(body[:params])
            header_version = request.env["HTTP_MCP_PROTOCOL_VERSION"]
            if header_version && MCP::Configuration.modern_protocol_version?(header_version)
              return invalid_request_response(
                "Invalid Request: the session already negotiated the legacy lifecycle via `initialize`",
                request_id: echoable_id(body[:id]),
              )
            end

            return header_mismatch_response(
              "MCP-Protocol-Version header is missing or legacy while the body carries the modern _meta envelope",
              body[:id],
            )
          end

          # The `MCP-Protocol-Version` header is only meaningful after negotiation, so on `initialize`
          # the JSON-RPC body `params.protocolVersion` is authoritative and the header (if any) is ignored.
          # This matches the TypeScript and Python SDKs.
          # `server/discover` (SEP-2575) is likewise exempt: it is sessionless capability discovery that
          # happens before (or instead of) negotiation.
          unless initialize_request?(body) || discover_request?(body)
            return missing_session_id_response if !@stateless && !session_id

            protocol_version_error = validate_protocol_version_header(request)
            return protocol_version_error if protocol_version_error
          end

          if initialize_request?(body)
            # Checked before a session exists: the body's `clientInfo` and `capabilities` are what the session would keep,
            # so an oversized `initialize` is refused outright instead of being stored and capped later.
            if @max_initialize_request_bytes && body_string.bytesize > @max_initialize_request_bytes
              return initialize_too_large_response(body[:id], "body exceeds #{@max_initialize_request_bytes} bytes")
            end

            if !@stateless && json_values_exceed?(body[:params], MAX_INITIALIZE_PARAMS_VALUES)
              return initialize_too_large_response(body[:id], "params exceed #{MAX_INITIALIZE_PARAMS_VALUES} JSON values")
            end

            if !@stateless && session_id
              # An `initialize` request carrying an `Mcp-Session-Id` header is either a duplicate
              # initialization attempt against a live session, or a retry against an unknown/expired
              # one. In the live case, reject with `-32600` so the original session is not abandoned.
              # In the unknown/expired case, return 404 so the client retries from scratch instead
              # of silently inheriting a fresh session under the old ID.
              # The live case is told only to the principal the session is bound to: for any other token the answer
              # is the 404 an unknown session gets, as on every other route, so a guessed session id is not confirmed
              # to exist by an `initialize` either.
              if session_active?(session_id)
                session = @mutex.synchronize { @sessions[session_id] }
                return session_not_found_response unless session && session_principal_matches?(session, request)

                return already_initialized_response(echoable_id(body[:id]))
              end

              return session_not_found_response
            end

            handle_initialization(request, body_string, body)
          else
            # Ownership gate for every request against an existing session, applied uniformly to notifications, client responses,
            # and regular requests. This covers write paths beyond tool calls - notably `notifications/cancelled`, which would
            # otherwise let a stolen session ID cancel a victim's in-flight request. `initialize` is exempt (it establishes the session).
            if !@stateless && session_id
              rejection = session_request_rejection(request, session_id)

              return rejection if rejection
            end

            if notification?(body)
              # Reject a notification carrying an unknown or expired session ID instead of
              # dispatching it against the shared `Server`. Mirrors the response and regular-request
              # branches; without it a custom notification handler could run without a live session.
              return session_not_found_response if !@stateless && !session_active?(session_id)
              return session_not_found_response unless dispatch_notification(body_string, session_id, auth_info: request.env[OAuth::ENV_KEY])

              handle_accepted
            elsif response?(body)
              return session_not_found_response if !@stateless && !session_exists?(session_id)

              handle_response(body, session_id: session_id)
            else
              handle_regular_request(body_string, session_id, related_request_id: body[:id], auth_info: request.env[OAuth::ENV_KEY])
            end
          end
        rescue StandardError => e
          @server.configuration.exception_reporter.call(e, { request: body_string })
          json_rpc_error_response(
            status: 500,
            code: JsonRpcHandler::ErrorCode::INTERNAL_ERROR,
            message: "Internal server error",
          )
        end

        def handle_get(request)
          if @stateless
            return method_not_allowed_response
          end

          accept_error = validate_accept_header(request, REQUIRED_GET_ACCEPT_TYPES)
          return accept_error if accept_error

          session_id = extract_session_id(request)

          return missing_session_id_response unless session_id

          # The ownership gate runs before the session is touched, so a rejected request cannot refresh the idle timer of a session it does not own.
          # The visible outcome is unchanged: an unknown session passes the gate and fails the lookup, and an expired one fails it, both with the same 404.
          rejection = session_request_rejection(request, session_id)
          return rejection if rejection

          error_response = validate_and_touch_session(session_id)
          return error_response if error_response

          protocol_version_error = validate_protocol_version_header(request)
          return protocol_version_error if protocol_version_error

          # A reconnect naming the last event the client received resumes that stream (SEP-1699). Without an event store the header is ignored and
          # a plain stream is opened, since nothing was stored to replay.
          last_event_id = header_bytes(request, "HTTP_LAST_EVENT_ID")

          if @event_store && last_event_id && !last_event_id.empty?
            return resume_sse_stream(session_id, last_event_id, request.env[OAuth::ENV_KEY])
          end

          return session_already_connected_response if live_get_stream?(session_id)

          setup_sse_stream(session_id, request.env[OAuth::ENV_KEY])
        end

        def handle_delete(request)
          success_response = [200, { "content-type" => "application/json" }, [{ success: true }.to_json]]

          if @stateless
            protocol_version_error = validate_protocol_version_header(request)
            return protocol_version_error if protocol_version_error

            # Stateless mode doesn't support sessions, so we can just return a success response
            return success_response
          end

          return missing_session_id_response unless (session_id = extract_session_id(request))
          return session_not_found_response unless session_exists?(session_id)
          rejection = session_request_rejection(request, session_id)
          return rejection if rejection

          protocol_version_error = validate_protocol_version_header(request)
          return protocol_version_error if protocol_version_error

          # The session may be gone by now, removed by the reaper or by the owner's own DELETE since the checks above:
          # a request that terminated nothing answers like one naming an unknown session, so a removal it did not cause
          # confirms nothing about the session having existed.
          return session_not_found_response unless cleanup_session(session_id)

          success_response
        end

        # Removes the session, releases it outside the lock, and returns the removed session, or nil when
        # there was none to remove.
        def cleanup_session(session_id)
          session = @mutex.synchronize do
            cleanup_session_unsafe(session_id)
          end

          release_session(session) if session

          session
        end

        # Removes a session from `@sessions` and returns it. Does not close the stream, cancel the in-flight requests, or wake
        # the threads waiting on the session's server-to-client requests: it collects those waits for `release_session`,
        # which callers must run outside the mutex to avoid holding the lock during potentially blocking I/O and
        # the requests' cancellation hooks. No wait is added once the session is gone, since `send_request` registers one
        # only for a session it finds under the lock.
        def cleanup_session_unsafe(session_id)
          return unless (session = @sessions.delete(session_id))

          session[:get_sse_stream_keepalive_wakeup]&.signal

          session[:pending_response_queues] = @pending_responses.each_value.filter_map do |pending_response|
            pending_response[:queue] if pending_response[:session_id] == session_id
          end

          session
        end

        # Removes a session under `@mutex` and adds it to `removed_sessions`, for the caller to release once outside the lock.
        def cleanup_and_collect_session(session_id, removed_sessions)
          return unless (removed = cleanup_session_unsafe(session_id))

          removed_sessions << removed
        end

        # Ends what a removed session still has running: cancels its in-flight requests, whose handlers observe
        # the termination through `server_context.cancelled?` and whose responses are suppressed as for `notifications/cancelled`,
        # wakes the threads still waiting on its server-to-client requests, and closes its streams. Runs outside `@mutex`:
        # a close can block, and a cancellation fires the request's `on_cancel` hooks synchronously, which may call back into
        # the transport.
        #
        # The cancellation comes first. A close can block for up to `stream_write_timeout:` on a stalled peer, and until
        # the cancellation runs, a request the session still receives is admitted and run as usual. Waking the waits first
        # would likewise tell a request waiting on a nested request only that the session closed, before its own token is
        # cancelled. Cancelling first wakes that wait through the request's cancellation hook, so the request ends cancelled;
        # `:session_closed` then wakes the waits that belong to no request of the session.
        def release_session(session)
          release_sessions([session])
        end

        # Sessions that end together (`close`, the reaper) are all cancelled before the streams of any of them are closed:
        # released one after the other, each session would wait for the closes of those ahead of it, as its own cancellation
        # once waited for its own.
        #
        # A cancellation runs application hooks and can raise (a hook that fails, reported by an exception reporter that fails as well).
        # The sessions are removed from the registry by then, so nothing would come back for what is left:
        # every session is still cancelled and every stream closed, and the first error is raised once that is done.
        def release_sessions(sessions)
          first_error = nil

          sessions.each do |session|
            end_session_requests(session)
          rescue StandardError => e
            first_error ||= e
          end

          raise first_error if first_error
        ensure
          sessions.each do |session|
            close_session_streams(session)
          end
        end

        def end_session_requests(session)
          session[:server_session]&.cancel_all_incoming(reason: SESSION_TERMINATED_REASON)
        ensure
          session[:pending_response_queues]&.each { |queue| queue.push(:session_closed) }
        end

        def close_session_streams(session)
          close_request_stream(session[:request_stream]) if session[:request_stream]
          close_stream_safely(session[:get_sse_stream])
          close_post_request_streams(session)
        end

        # A close can block on the same full buffers a write does (a TLS stream writes its closing alert, a buffered one flushes),
        # and it runs on the threads that deliver to every stream, in places under a stream's write mutex,
        # so it gets `stream_write_timeout:` seconds as well. One that has not finished by then is abandoned,
        # and not tried again: the path that drops a stream after its write timed out closes it a second time,
        # which would wait out the same block once more.
        def close_stream_safely(stream)
          return unless stream
          return stream.close unless @stream_write_timeout
          return if @streams_with_abandoned_close.key?(stream)

          begin
            Timeout.timeout(@stream_write_timeout) { stream.close }
          rescue Timeout::Error
            @streams_with_abandoned_close[stream] = true
          end
        rescue StandardError
          # Ignore close-related errors from already closed/broken streams.
        end

        def close_post_request_streams(session)
          return unless (post_request_streams = session[:post_request_streams])

          post_request_streams.each_value do |stream|
            close_stream_safely(stream)
          end
        end

        def extract_session_id(request)
          request.env["HTTP_MCP_SESSION_ID"]
        end

        # Session-ownership gate for requests against an existing session (the spec's session-binding guidance).
        # The session ID alone is unguessable but not proof of ownership, so a stolen ID must not silently grant access.
        # Three layers, each answering with the rejection response it returns. The built-in layers run before
        # the custom validator so a permissive `session_request_validator` cannot bypass them, and the principal
        # binding runs first of all, so that another principal gets the 404 whatever else its request carries:
        #
        # - Built-in principal binding (active when bearer authentication is in play): a session initialized under
        #   one token identity refuses requests verified as a different one. The answer is the same 404 an unknown session gets,
        #   so a guessed session ID is not confirmed to exist; it carries no `WWW-Authenticate` challenge either,
        #   because the token itself is valid and re-authorization would not help.
        # - Built-in Origin consistency (defense in depth, not authentication): if the session recorded an `Origin`
        #   at `initialize` and this request carries a different one, reject with 403. Both must be present to compare,
        #   so non-browser clients that send no `Origin` are unaffected.
        # - The application-supplied `session_request_validator`, which can enforce ownership policy beyond the built-in layers;
        #   a falsy return rejects with 403.
        #
        # Returns nil when the request may proceed.
        def session_request_rejection(request, session_id)
          session = @mutex.synchronize { @sessions[session_id] }
          return unless session
          return session_not_found_response unless session_principal_matches?(session, request)

          session_origin = session[:origin]
          request_origin = request.env["HTTP_ORIGIN"]
          return forbidden_response if session_origin && request_origin && session_origin != request_origin

          if @session_request_validator && !@session_request_validator.call(request, session_id)
            return forbidden_response
          end

          nil
        end

        # A session bound to a principal at `initialize` only accepts requests verified as the same `issuer`, `subject`,
        # and `client_id` triple (client-credentials tokens without a `sub` bind on `client_id` alone; nil members compare equal).
        # The issuer takes part so a subject and client id pair repeated across identity providers behind a custom verifier
        # does not collide. A token whose subject and client id are both nil records no binding, because there is no identity to compare.
        def session_principal_matches?(session, request)
          return true if session[:auth_subject].nil? && session[:auth_client_id].nil?

          token = request.env[OAuth::ENV_KEY]
          return false if token.nil?

          token.issuer == session[:auth_issuer] && token.subject == session[:auth_subject] && token.client_id == session[:auth_client_id]
        end

        def validate_accept_header(request, required_types)
          accept_header = header_bytes(request, "HTTP_ACCEPT")
          return not_acceptable_response(required_types) unless accept_header

          accepted_ranges = parse_accept_header(accept_header)
          missing_types = required_types.reject { |type| accepted_type?(type, accepted_ranges) }
          return not_acceptable_response(required_types) unless missing_types.empty?

          nil
        end

        # Empty list members (`application/json,,text/event-stream`), which RFC 9110 section 5.6.1.2 has
        # a recipient parse and ignore, are skipped. Each member keeps its quality value so a range with
        # `q=0` is refused (RFC 9110 section 12.4.2); a malformed q value defaults to acceptable.
        # A `q=0` member that also carries other parameters only refuses that parameterised form, so it
        # is skipped (RFC 9110 section 12.5.1).
        def parse_accept_header(header)
          header.split(",").filter_map do |part|
            media_type, *parameters = part.split(";")
            media_type = media_type.to_s.strip.downcase
            next if media_type.empty?

            quality = parse_accept_quality(parameters)
            next if quality.zero? && parameters.any? { |parameter| !quality_parameter?(parameter) }

            [media_type, quality]
          end
        end

        def quality_parameter?(parameter)
          name, = parameter.split("=", 2)
          name&.strip&.downcase == "q"
        end

        def parse_accept_quality(parameters)
          parameters.each do |parameter|
            name, value = parameter.split("=", 2)
            next unless name && value
            next unless name.strip.downcase == "q"

            value = value.strip
            return 0.0 if value.match?(/\A0(?:\.0*)?\z/n)
            return value.to_f if value.match?(/\A(?:0?\.\d+|1(?:\.0*)?)\z/n)

            return 1.0
          end
          1.0
        end

        # A media range matches a required type when it is the exact type, `type/*`, or `*/*`.
        # The most specific matching range decides, so an exact `q=0` overrides an accepting wildcard;
        # matching ranges of equal specificity are decided by the higher quality, whatever their order.
        def accepted_type?(type, accepted_ranges)
          best_specificity = -1
          quality = nil

          accepted_ranges.each do |media_range, range_quality|
            specificity = media_range_specificity(media_range, type)
            next unless specificity

            if specificity > best_specificity ||
                (specificity == best_specificity && range_quality > quality)
              best_specificity = specificity
              quality = range_quality
            end
          end

          !quality.nil? && quality > 0
        end

        def media_range_specificity(media_range, type)
          return 3 if media_range == type
          return 1 if media_range == "*/*"

          range_type, range_subtype = media_range.split("/", 2)
          return unless range_subtype == "*" && range_type == type.split("/", 2).first

          2
        end

        def validate_content_type(request)
          content_type = header_bytes(request, "CONTENT_TYPE")
          media_type = content_type&.split(";")&.first&.strip&.downcase
          return if media_type == "application/json"

          json_rpc_error_response(
            status: 415,
            code: JsonRpcHandler::ErrorCode::INVALID_REQUEST,
            message: "Unsupported Media Type: Content-Type must be application/json",
          )
        end

        def not_acceptable_response(required_types)
          json_rpc_error_response(
            status: 406,
            code: JsonRpcHandler::ErrorCode::INVALID_REQUEST,
            message: "Not Acceptable: Accept header must include #{required_types.join(" and ")}",
          )
        end

        # Reads the request body with a hard byte cap so an unbounded POST cannot exhaust
        # memory. A declared `Content-Length` over the cap is rejected
        # without reading; the actual read is also bounded to one byte past the cap, so
        # a missing or spoofed `Content-Length` (e.g. chunked transfer) is still caught.
        # Returns `nil` when the body exceeds the cap.
        def read_bounded_body(request)
          content_length = request.content_length
          return if content_length && content_length.to_i > @max_request_bytes

          body = request.body.read(@max_request_bytes + 1)
          return "" if body.nil?
          return if body.bytesize > @max_request_bytes

          body
        end

        def payload_too_large_response
          json_rpc_error_response(
            status: 413,
            code: JsonRpcHandler::ErrorCode::INVALID_REQUEST,
            message: "Payload too large: request body exceeds #{@max_request_bytes} bytes",
          )
        end

        def initialize_too_large_response(request_id, reason)
          json_rpc_error_response(
            status: 413,
            code: JsonRpcHandler::ErrorCode::INVALID_REQUEST,
            message: "Payload too large: initialize request #{reason}",
            id: echoable_id(request_id),
          )
        end

        # Counts the JSON values in `value` (every object, array, object key, and scalar) and reports whether
        # they exceed `limit`. The walk is iterative. Every value still queued is at least one more value,
        # so `count + pending.size` never overstates the total, and a container is refused before its members are
        # queued if they would take that sum past the limit; the walk therefore stops as soon as the limit is
        # certain to be passed and never queues more than `limit` values, whatever the shape of the input.
        def json_values_exceed?(value, limit)
          count = 0
          pending = [value]

          until pending.empty?
            current = pending.pop
            count += 1

            case current
            when Hash
              count += current.size
              return true if count + pending.size + current.size > limit

              pending.concat(current.values)
            when Array
              return true if count + pending.size + current.size > limit

              pending.concat(current)
            end
            return true if count + pending.size > limit
          end

          false
        end

        def parse_request_body(body_string)
          # `max_nesting` bounds parse depth; a too-deep body raises `JSON::NestingError`,
          # a subclass of `JSON::ParserError`, so it is caught below as a parse error.
          JSON.parse(body_string, symbolize_names: true, max_nesting: MAX_JSON_NESTING)
        # `symbolize_names` raises `EncodingError`, not `JSON::ParserError`, for a key that is not valid UTF-8.
        rescue JSON::ParserError, TypeError, EncodingError
          raise InvalidJsonError
        end

        def invalid_json_response
          json_rpc_error_response(
            status: 400,
            code: JsonRpcHandler::ErrorCode::PARSE_ERROR,
            message: "Parse error: Invalid JSON",
          )
        end

        def initialize_request?(body)
          body.is_a?(Hash) && body[:method] == Methods::INITIALIZE
        end

        def discover_request?(body)
          body.is_a?(Hash) && body[:method] == Methods::SERVER_DISCOVER
        end

        # A version with no modern meaning, whose header can only accompany legacy traffic.
        # A modern version's header (2026-07-28) can accompany either era's traffic - the handshake never negotiates it,
        # but requests of an established legacy session may stamp it - so that value needs further disambiguation.
        def stable_only_version?(version)
          MCP::Configuration::SUPPORTED_STABLE_PROTOCOL_VERSIONS.include?(version) &&
            !MCP::Configuration.modern_protocol_version?(version)
        end

        # Era sniff for a sessionless POST under a dual-era header version: only an `initialize` body
        # WITHOUT the modern `_meta` envelope is legacy-distinctive. An `initialize` carrying
        # the envelope comes from a modern client naming a method its lifecycle removed, so it stays
        # on the modern path and answers with -32601/404 (SEP-2575).
        # Unparsable or non-object bodies go to the modern path, whose error responses cover them.
        def legacy_handshake_body?(body_string)
          body = parse_request_body(body_string)
          return false unless initialize_request?(body)

          !RequestEnvelope.modern?(body[:params])
        rescue InvalidJsonError
          false
        end

        # Whether a POST body carries the modern `_meta` envelope, which is what makes a request one of
        # the modern lifecycle. Unparsable or non-object bodies do not, and keep the path they had.
        def modern_envelope_body?(body_string)
          body = parse_request_body(body_string)

          body.is_a?(Hash) && RequestEnvelope.modern?(body[:params])
        rescue InvalidJsonError
          false
        end

        def validate_protocol_version_header(request)
          header_value = request.env["HTTP_MCP_PROTOCOL_VERSION"] || MCP::Configuration::DEFAULT_NEGOTIATED_PROTOCOL_VERSION
          return if MCP::Configuration::SUPPORTED_STABLE_PROTOCOL_VERSIONS.include?(header_value)

          supported = MCP::Configuration::SUPPORTED_STABLE_PROTOCOL_VERSIONS.join(", ")
          json_rpc_error_response(
            status: 400,
            code: JsonRpcHandler::ErrorCode::INVALID_REQUEST,
            message: "Bad Request: Unsupported protocol version: #{printable_value(header_value)}. Supported versions: #{supported}",
          )
        end

        # The body leaves the `id` member out when there is no request id to echo, as the MCP schema allows
        # only a string or an integer there.
        def json_rpc_error_response(status:, code:, message:, data: nil, id: nil)
          error = { code: code, message: message }
          error[:data] = data if data
          body = { jsonrpc: "2.0" }
          body[:id] = id unless id.nil?
          body[:error] = error
          [status, { "content-type" => "application/json" }, [body.to_json]]
        end

        # A notification carries no id member at all; a message with `"id": null` is a malformed request,
        # which the server answers with Invalid Request instead of running it unanswered.
        def notification?(body)
          !body.key?(:id) && !!body[:method]
        end

        # Dispatches a client-originated notification (e.g. `notifications/cancelled`,
        # `notifications/initialized`) through the server so it can update session state.
        # Returns false, without dispatching, when the session was removed after the caller checked it,
        # and true otherwise, including when the dispatch raised.
        def dispatch_notification(body_string, session_id, auth_info: nil)
          server_session = nil
          if @stateless
            server_session = ephemeral_session
          elsif session_id
            server_session = @mutex.synchronize { @sessions[session_id]&.dig(:server_session) }
            return false unless server_session
          end

          dispatch_handle_json(body_string, server_session, auth_info: auth_info)
          true
        rescue => e
          @server.configuration.exception_reporter.call(e, { error: "Failed to dispatch notification" })
          true
        end

        def response?(body)
          !!body[:id] && !body[:method]
        end

        # Verifies that the response came from the expected session to prevent
        # cross-session response injection if request IDs are ever leaked.
        def handle_response(body, session_id:)
          request_id = body[:id]
          @mutex.synchronize do
            if (pending_response = @pending_responses[request_id]) && pending_response[:session_id] == session_id
              if body.key?(:error)
                # A malformed `error` member still answers the request as an error, rather than raising here and leaving
                # its `send_request` to wait out its timeout.
                error = body[:error].is_a?(Hash) ? body[:error] : {}
                pending_response[:queue].push(ClientErrorReply.new(error[:code], error[:message]))
              else
                pending_response[:queue].push(body[:result])
              end
            end
          end

          handle_accepted
        end

        def handle_initialization(request, body_string, body)
          session_id = nil
          auth_info = request.env[OAuth::ENV_KEY]

          if @stateless
            server_session = ephemeral_session
          else
            session_id = SecureRandom.uuid
            server_session = ServerSession.new(server: @server, transport: self, session_id: session_id)

            # Cap the concurrent session count so an `initialize` flood cannot retain unbounded sessions until memory is exhausted.
            # The check and insert share the mutex so concurrent initializes cannot race past the limit.
            reclaimed = []
            inserted = @mutex.synchronize do
              # When at the cap, first reclaim slots held by already-expired sessions the 60s reaper has not yet collected,
              # so the cap rejects only when genuinely full rather than up to a reaper interval after sessions expired.
              if @max_sessions && @sessions.size >= @max_sessions
                @sessions.each_key.select { |id| session_expired?(@sessions[id]) }.each do |id|
                  cleanup_and_collect_session(id, reclaimed)
                end
              end

              next false if @max_sessions && @sessions.size >= @max_sessions

              @sessions[session_id] = {
                get_sse_stream: nil,
                server_session: server_session,
                last_active_at: Process.clock_gettime(Process::CLOCK_MONOTONIC),
                # Captured for the built-in Origin-consistency defense in `session_request_rejection`.
                # Not authentication.
                origin: request.env["HTTP_ORIGIN"],
                # Principal binding per the spec's session-binding guidance: the session is bound to the token identity that initialized it,
                # and `session_request_rejection` rejects later requests presenting a token for a different principal. All three fields are nil
                # when the request was not bearer-authenticated, which disables the check.
                auth_issuer: auth_info&.issuer,
                auth_subject: auth_info&.subject,
                auth_client_id: auth_info&.client_id,
                # Orders the session's event storage against a `Last-Event-ID` resume; see `store_and_write`.
                store_mutex: Mutex.new,
                # The stream id the events of the session's GET stream are stored under, fixed for the session's life
                # so a client resuming that stream finds everything it missed under one cursor however often
                # the connection was reopened. The response stream of each request gets its own id in `post_stream_entries`.
                get_stream_id: @event_store && mint_stream_id(session_id),
              }
              true
            end

            release_sessions(reclaimed)
            return too_many_sessions_response unless inserted
          end

          response = server_session.handle_json(body_string, auth_info: auth_info)

          # `initialize_request?` matches on the method alone, so an `initialize` sent without
          # an id (framed as a notification) reaches here. `Server#init` does not run for it, as for
          # any request method without an id, so `response` is nil and the session created above
          # is never initialized. Returning `[200, ..., [nil]]` would place nil in the Rack body (which
          # the web server cannot serialize), and the session would linger uninitialized. Discard it
          # and ack with 202, mirroring the nil-response handling in a regular request.
          if response.nil?
            cleanup_session(session_id) if session_id
            return handle_accepted
          end

          # If `Server#init` produced an error response (e.g., malformed JSON-RPC envelope),
          # `mark_initialized!` was never called. Discard the orphaned session and omit
          # the `Mcp-Session-Id` header so the client retries from a clean state instead of
          # reusing a never-initialized ID that would later look like a duplicate `initialize`.
          if session_id && !server_session.initialized?
            cleanup_session(session_id)
            session_id = nil
          end

          headers = {
            "content-type" => "application/json",
          }

          headers["mcp-session-id"] = session_id if session_id

          [200, headers, [response]]
        end

        def handle_accepted
          [202, {}, []]
        end

        def too_many_sessions_response
          json_rpc_error_response(
            status: 503,
            code: JsonRpcHandler::ErrorCode::INTERNAL_ERROR,
            message: "Service unavailable: maximum concurrent sessions (#{@max_sessions}) reached",
          )
        end

        def handle_regular_request(body_string, session_id, related_request_id: nil, auth_info: nil)
          server_session = nil

          if @stateless
            server_session = ephemeral_session
          elsif session_id
            error_response = validate_and_touch_session(session_id)
            return error_response if error_response

            server_session = @mutex.synchronize { @sessions[session_id]&.dig(:server_session) }
            # The session may have been removed since the check above, by a `DELETE` from another connection or by `close`.
            # The request is refused as one naming an unknown session: dispatched without one, it would run against
            # the shared `Server`, outside the session whose termination cancels it.
            return session_not_found_response unless server_session
          end

          # `Server` refuses a duplicate id as well, but only once the request reaches it. The SSE branch below
          # registers this request's stream under that id first, so without this check the colliding request
          # would take over the routing entry for the moment it takes to be rejected, and its `ensure` would then
          # clear the entry the original request still needs.
          if related_request_id && server_session&.in_flight?(related_request_id)
            return request_id_conflict_response
          end

          if session_id && !@stateless && !@enable_json_response
            handle_request_with_sse_response(body_string, session_id, server_session, related_request_id: related_request_id, auth_info: auth_info)
          else
            response = dispatch_handle_json(body_string, server_session, auth_info: auth_info)

            # `Server#handle_json` returns `nil` when cancellation has suppressed the JSON-RPC response per spec.
            # Mirror the notification path and ack with 202 instead of returning a 200 with a `nil` Rack body,
            # which would produce an empty body the client cannot parse as JSON.
            return handle_accepted if response.nil?

            [200, { "content-type" => "application/json" }, [response]]
          end
        end

        # Returns the POST response as an SSE stream so the server can send
        # JSON-RPC requests and notifications during request processing.
        # https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#sending-messages-to-the-server
        def handle_request_with_sse_response(body_string, session_id, server_session, related_request_id: nil, auth_info: nil)
          body = proc do |stream|
            # The stream id is kept with the request while it is in flight: it marks the request's events in
            # the event store and routes a `Last-Event-ID` resume back to the request (SEP-1699).
            # It is minted whether or not a store is configured, so the registration has one shape.
            stream_id = mint_stream_id(session_id)
            claim = @mutex.synchronize do
              session = @sessions[session_id]
              next unless session && related_request_id

              session[:post_request_streams] ||= {}
              session[:post_stream_entries] ||= {}

              # Claim the id only while it is free. `handle_regular_request` already refused the colliding request,
              # so reaching an occupied slot means a race got past that check; leaving the first stream in place keeps
              # its messages going where they belong, and the request that lost the claim is refused below without
              # running, since it could otherwise register the id before the owner does.
              next :taken if session[:post_request_streams].key?(related_request_id) || session[:post_stream_entries].key?(related_request_id)

              session[:post_request_streams][related_request_id] = stream
              session[:post_stream_entries][related_request_id] = { stream_id: stream_id, resumed: nil }

              :claimed
            end
            claimed = claim == :claimed

            write_priming_event(session_id, related_request_id, stream) if claimed

            begin
              response = if claim == :taken
                request_id_conflict_message(related_request_id)
              else
                dispatch_handle_json(body_string, server_session, auth_info: auth_info)
              end

              if response
                # Written through the registration rather than to `stream`: the response of a request whose connection was
                # closed and resumed meanwhile belongs on the resumed one, and is stored for a client still to reconnect.
                if claimed
                  store_and_write(session_id, related_request_id, response, pushed: false)
                else
                  send_to_stream(stream, response)
                end
              end
            ensure
              resumed = nil

              if claimed
                resumed = @mutex.synchronize do
                  session = @sessions[session_id]
                  entry = session&.dig(:post_stream_entries, related_request_id)
                  # Only retire our own registration: one whose claim has already been replaced must not unregister
                  # the stream that owns it. The live stream is this request's own when it is the one opened here or
                  # the one a resume put in its place.
                  next unless entry && entry[:stream_id] == stream_id

                  session[:post_stream_entries].delete(related_request_id)
                  registered = session[:post_request_streams][related_request_id]
                  if registered.equal?(stream) || (entry[:resumed] && registered.equal?(entry[:resumed]))
                    session[:post_request_streams].delete(related_request_id)
                  end
                  entry[:resumed]
                end
              end

              close_stream_safely(resumed) if resumed
              close_stream_safely(stream)
            end
          end

          [200, SSE_HEADERS.dup, body]
        end

        # Returns the SSE stream available for server-to-client messages.
        # When `related_request_id` is given, returns only the POST response
        # stream for that request (no fallback to GET SSE). This prevents
        # request-scoped messages from leaking to the wrong stream.
        # When `related_request_id` is nil, returns the GET SSE stream, or nil once the token that opened it
        # has expired: that stream is detached from the session and added to `streams_to_close` instead, so its
        # deadline holds at the next write and not only at the keepalive tick. Called under `@mutex`; the caller
        # closes the collected streams outside it.
        def active_stream(session, streams_to_close, related_request_id: nil)
          return session.dig(:post_request_streams, related_request_id) if related_request_id

          stream = session[:get_sse_stream]
          return stream unless stream && token_expiry_passed?(session[:get_sse_stream_expires_at])

          streams_to_close << detach_get_stream(session)
          nil
        end

        def dispatch_handle_json(body_string, server_session, auth_info: nil)
          if server_session
            server_session.handle_json(body_string, auth_info: auth_info)
          else
            @server.handle_json(body_string, auth_info: auth_info)
          end
        end

        def validate_and_touch_session(session_id)
          removed = nil

          response = @mutex.synchronize do
            next session_not_found_response unless (session = @sessions[session_id])
            next unless @session_idle_timeout

            if session_expired?(session)
              removed = cleanup_session_unsafe(session_id)
              next session_not_found_response
            end

            session[:last_active_at] = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            nil
          end

          release_session(removed) if removed

          response
        end

        # Whether the session holds a GET stream whose deadline has not passed. A stream whose token expired may still
        # be attached between its last delivery and its next keepalive tick; it is detached and closed here, so a client
        # reopening the stream with a fresh token is not turned away until one of those noticed.
        def live_get_stream?(session_id)
          detached = nil
          live = @mutex.synchronize do
            session = @sessions[session_id]
            stream = session && session[:get_sse_stream]
            if stream.nil?
              false
            elsif token_expiry_passed?(session[:get_sse_stream_expires_at])
              detached = detach_get_stream(session)
              false
            else
              true
            end
          end

          close_stream_safely(detached) if detached
          live
        end

        def session_exists?(session_id)
          @mutex.synchronize { @sessions.key?(session_id) }
        end

        # Each stateless POST is self-contained (SEP-2567): handlers run against an ephemeral per-request `ServerSession`
        # so client info, logging level, and initialized state never leak onto the shared `Server` instance or across concurrent requests.
        # https://github.com/modelcontextprotocol/modelcontextprotocol/pull/2567
        def ephemeral_session
          ServerSession.new(server: @server, transport: self, session_id: nil)
        end

        # Returns true iff a session exists and is not past its idle timeout. Expired sessions
        # are evicted as a side effect so a live request never observes a zombie session that
        # the reaper hasn't yet pruned. Does NOT update `last_active_at`; callers that are
        # rejecting a request must not extend the session's lifetime.
        def session_active?(session_id)
          removed = nil
          active = @mutex.synchronize do
            next false unless (session = @sessions[session_id])

            if session_expired?(session)
              removed = cleanup_session_unsafe(session_id)
              next false
            end

            true
          end

          release_session(removed) if removed

          active
        end

        # Built-in OAuth 2.1 bearer enforcement (active when `token_verifier:` is configured).
        # Returns nil on success, storing the verified `AccessToken` in `env["mcp.auth_info"]` where the dispatch paths
        # and `session_request_rejection` read it; returns the RFC 6750 challenge response on failure. OPTIONS is exempt:
        # CORS preflights never carry credentials, and rejecting them here would fail CORS closed for browser clients
        # while the transport still answers the preflight itself with 405 (an upstream CORS middleware normally intercepts it).
        def authenticate_request(request)
          return if @oauth_authenticator.nil?
          return if request.env["REQUEST_METHOD"] == "OPTIONS"

          request.env[OAuth::ENV_KEY] = @oauth_authenticator.authenticate(request.env)
          nil
        rescue OAuth::Error => e
          @oauth_authenticator.challenge_response(e)
        rescue => e
          # A misbehaving verifier (e.g. an unreachable JWKS or introspection endpoint) is an internal failure:
          # report it and answer 500 without a challenge, so the client does not discard a perfectly good token.
          @server.configuration.exception_reporter.call(e, { transport: self.class.name })

          [500, { "content-type" => "application/json" }, [{ error: "server_error" }.to_json]]
        end

        # Per MCP 2025-11-25, servers MUST validate the `Origin` header and SHOULD bind only to localhost
        # to prevent DNS rebinding attacks against locally bound MCP servers. Protection is on by default;
        # pass `dns_rebinding_protection: false` to disable it (e.g. when an upstream proxy or middleware already
        # performs the check). The `Host` header is validated against the loopback defaults plus `allowed_hosts:`,
        # and the `Origin` header, when present, must be same-origin or in `allowed_origins:`, unless that is `:any`.
        def validate_dns_rebinding(request)
          return unless @dns_rebinding_protection

          validate_host(request) || validate_origin(request)
        end

        # A header value as bytes. Rack servers hand header values over as ASCII-8BIT, where every byte is valid, but a framework
        # or a test request can tag them UTF-8, and then `downcase`, `split`, and regexps raise on an invalid byte sequence
        # before any rescue applies. Reading the value as bytes puts both on the same footing: a malformed value fails its comparison
        # and gets the rejection that comparison produces, instead of failing the request.
        def header_bytes(request, name)
          request.env[name]&.b
        end

        # Rejects a rebound `Host` (e.g. `evil.example.com` re-pointed at 127.0.0.1).
        # A request without a `Host` header (e.g. HTTP/1.0) is allowed; the rebinding vector this guards against always carries one.
        def validate_host(request)
          host = header_bytes(request, "HTTP_HOST")
          return if host.nil?

          # An `allowed_hosts:` entry matches either the bare host name (any port)
          # or the full `host:port` value, so both `"app.example.com"` and
          # `"app.example.com:8443"` can be configured.
          normalized = host.downcase
          return if @allowed_hosts.include?(request_hostname(normalized)) || @allowed_hosts.include?(normalized)

          forbidden_response("Forbidden: Invalid Host header")
        end

        # A request without an `Origin` header (typical for non-browser MCP clients) is allowed. A browser cross-origin request is
        # rejected unless the origin is same-origin or explicitly allow-listed via `allowed_origins:`.
        #
        # `allowed_origins: :any` skips this check alone. A rebound request names the attacker's host in `Host` and, when it carries one,
        # in `Origin`, so it is same-origin here and `validate_host` is what refuses it; what this check adds is refusing a page on another site
        # that relies on what the browser attaches by itself, which a server requiring a bearer token does not accept.
        # The `Origin` a session was created with still binds its later requests (`session_request_rejection`).
        def validate_origin(request)
          return if @any_origin_allowed

          origin = header_bytes(request, "HTTP_ORIGIN")
          return if origin.nil?
          return if same_origin?(origin, request)
          return if @allowed_origins.include?(origin.downcase)

          forbidden_response("Forbidden: Invalid Origin header")
        end

        # Extracts the host name from a `Host` header value, stripping any port and IPv6 brackets
        # (`[::1]:8080` becomes `::1`, `127.0.0.1:8080` becomes `127.0.0.1`).
        # Returns nil for a value that is not exactly a host and an optional port.
        def request_hostname(host)
          match = HOST_HEADER.match(host)
          match[1] || match[2] if match
        end

        # Compares the `Origin` authority (host:port) against the request's own `Host`.
        # Scheme is not compared (the `Host` header carries none, and `request.scheme` is unreliable behind proxies),
        # but the `Origin`'s scheme is used to drop a redundant default port (`:80` for http, `:443` for https) from
        # both sides so `http://example.com` matches `Host: example.com:80`. Comparison is case-insensitive.
        def same_origin?(origin, request)
          host = header_bytes(request, "HTTP_HOST")
          return false if host.nil?

          normalized = origin.downcase
          return false unless normalized.start_with?("http://", "https://")

          default_port = normalized.start_with?("https://") ? ":443" : ":80"
          authority = normalized.sub(%r{\Ahttps?://}, "")

          authority.delete_suffix(default_port) == host.downcase.delete_suffix(default_port)
        end

        def forbidden_response(message = "Forbidden: session request validation failed")
          json_rpc_error_response(
            status: 403,
            code: JsonRpcHandler::ErrorCode::INVALID_REQUEST,
            message: message,
          )
        end

        def method_not_allowed_response
          json_rpc_error_response(
            status: 405,
            code: JsonRpcHandler::ErrorCode::INVALID_REQUEST,
            message: "Method not allowed",
          )
        end

        def missing_session_id_response
          json_rpc_error_response(
            status: 400,
            code: JsonRpcHandler::ErrorCode::INVALID_REQUEST,
            message: "Missing session ID",
          )
        end

        def session_not_found_response
          json_rpc_error_response(
            status: 404,
            code: JsonRpcHandler::ErrorCode::INVALID_REQUEST,
            message: "Session not found",
          )
        end

        def already_initialized_response(request_id)
          invalid_request_response("Invalid Request: Server already initialized", request_id: request_id)
        end

        def invalid_request_response(message, request_id: nil)
          json_rpc_error_response(
            status: 400,
            code: JsonRpcHandler::ErrorCode::INVALID_REQUEST,
            message: message,
            id: request_id,
          )
        end

        def session_already_connected_response
          json_rpc_error_response(
            status: 409,
            code: JsonRpcHandler::ErrorCode::INVALID_REQUEST,
            message: "Conflict: Only one SSE stream is allowed per session",
          )
        end

        # The POST counterpart of the GET conflict above. A request id already in flight cannot be given
        # a stream of its own, because the id is what routes request-scoped messages back.
        def request_id_conflict_response
          json_rpc_error_response(
            status: 409,
            code: JsonRpcHandler::ErrorCode::INVALID_REQUEST,
            message: REQUEST_ID_CONFLICT_MESSAGE,
          )
        end

        # The same refusal, for a request whose SSE response has already started.
        def request_id_conflict_message(request_id)
          { jsonrpc: "2.0", id: request_id, error: { code: JsonRpcHandler::ErrorCode::INVALID_REQUEST, message: REQUEST_ID_CONFLICT_MESSAGE } }.to_json
        end

        def setup_sse_stream(session_id, auth_info = nil)
          body = create_sse_body(session_id, auth_info)

          [200, SSE_HEADERS.dup, body]
        end

        def create_sse_body(session_id, auth_info = nil)
          proc do |stream|
            stored = store_stream_for_session(session_id, stream, auth_info)
            next unless stored

            write_priming_event(session_id, nil, stream)
            start_keepalive_thread(session_id, stream)
          end
        end

        # The expiry of the token that authenticated the GET is kept with the stream so the keepalive loop and
        # the delivery paths can close the stream once that token expires.
        def store_stream_for_session(session_id, stream, auth_info = nil)
          stored = @mutex.synchronize do
            session = @sessions[session_id]
            next false unless session && !session[:get_sse_stream]

            session[:get_sse_stream] = stream
            session[:get_sse_stream_keepalive_wakeup] = ConditionVariable.new
            session[:get_sse_stream_expires_at] = stream_token_expiry(auth_info)
            # From here on the session's GET stream events are stored, since the client now has the cursor to
            # resume them from.
            session[:get_stream_opened] = true
            true
          end

          # The expiry is nil for a stream opened without a token, and callers read a falsy return as "not stored",
          # so the stream itself is the return value.
          return stream if stored

          # Either the session was removed, or another request already established a stream. The refused stream is
          # closed outside the lock like every other stream this transport closes, so a close that blocks on the peer
          # cannot hold every other session on `@mutex`.
          close_stream_safely(stream)
          nil
        end

        # The thread acts on the stream it was started for and on no other: the session may have detached that
        # stream at a delivery once its token expired and the client may have opened a new one since, which gets
        # a keepalive thread of its own. The loop therefore ends as soon as the session no longer holds this stream,
        # and a loop that did not run to its end (a failed ping, or any other abnormal exit) drops the stream through
        # `drop_broken_stream`, which tears the session down only while it still holds that stream, as before,
        # or detaches the stream alone when an event store lets the client resume it.
        def start_keepalive_thread(session_id, stream)
          Thread.new do
            ended = false

            while session_holds_stream?(session_id, stream)
              # Checked ahead of each tick so the stream does not outlive the token that opened it.
              # Revocation is not re-checked: the reference SDKs verify a stream at open only.
              # An expired token ends the stream alone: every other request of the session is verified on its own,
              # and the client may reopen the stream with a fresh token.
              if get_stream_token_expired?(session_id)
                close_get_stream(session_id, stream)
                break
              end

              wait_for_get_keepalive_tick(session_id, stream)

              send_keepalive_ping(session_id, stream)
            end

            ended = true
          rescue StandardError => e
            @server.configuration.exception_reporter.call(e, { session_id: session_id })
          ensure
            drop_broken_stream(session_id, stream, nil) unless ended
          end
        end

        # Cut short when the session lets go of the stream: a client can open and end sessions far faster than one
        # interval passes, and each would otherwise leave a sleeping thread behind.
        def wait_for_get_keepalive_tick(session_id, stream)
          @mutex.synchronize do
            session = @sessions[session_id]
            next unless session && session[:get_sse_stream].equal?(stream)

            session[:get_sse_stream_keepalive_wakeup].wait(@mutex, GET_KEEPALIVE_INTERVAL)
          end
        end

        def session_holds_stream?(session_id, stream)
          @mutex.synchronize do
            session = @sessions[session_id]
            !session.nil? && session[:get_sse_stream].equal?(stream)
          end
        end

        def get_stream_token_expired?(session_id)
          expires_at = @mutex.synchronize do
            session = @sessions[session_id]
            session && session[:get_sse_stream_expires_at]
          end

          token_expiry_passed?(expires_at)
        end

        # Detaches and closes the session's GET stream when it is still `stream`, leaving the session in place.
        def close_get_stream(session_id, stream)
          detached = @mutex.synchronize do
            session = @sessions[session_id]
            next unless session && session[:get_sse_stream].equal?(stream)

            detach_get_stream(session)
          end

          close_stream_safely(detached) if detached
        end

        # Removes the GET stream and its deadline from `session` under `@mutex`, ends the wait of its keepalive thread,
        # and returns the stream for closing outside the lock.
        def detach_get_stream(session)
          session.delete(:get_sse_stream_keepalive_wakeup)&.signal
          session.delete(:get_sse_stream_expires_at)
          session.delete(:get_sse_stream)
        end

        # Pings `stream` only while the session still holds it, checked under the lock and written outside it so
        # a stalled reader cannot block every other session on `@mutex`: a thread whose stream was detached during
        # its sleep must not write to the one the client opened since, which has a keepalive thread of its own.
        def send_keepalive_ping(session_id, stream)
          return unless session_holds_stream?(session_id, stream)

          push_ping_to_stream(stream)
        rescue *STREAM_WRITE_ERRORS => e
          @server.configuration.exception_reporter.call(
            e,
            { session_id: session_id, error: "Stream closed" },
          )
          raise # Re-raise to exit the keepalive loop
        end

        # A session is idle only while none of its requests is running, and its idle time counts from the later of
        # the last activity that touched it and the end of its last request. `last_active_at` alone is the start of
        # the latest request, so a request longer than the timeout would lose its session, and with it its response,
        # while the client is still waiting for it.
        def session_expired?(session)
          return false unless @session_idle_timeout

          busy, last_request_finished_at = session[:server_session]&.in_flight_activity
          return false if busy

          idle_since = [session[:last_active_at], last_request_finished_at].compact.max
          Process.clock_gettime(Process::CLOCK_MONOTONIC) - idle_since > @session_idle_timeout
        end

        # Stream ids carry the session id, so a `Last-Event-ID` is matched to the session presenting it with
        # a string check, however long ago the request that opened the stream finished.
        def mint_stream_id(session_id)
          "#{session_id}:#{SecureRandom.uuid}"
        end

        def owned_stream_id?(session_id, stream_id)
          stream_id.is_a?(String) && stream_id.start_with?("#{session_id}:")
        end

        def resumable_session?(session)
          !@event_store.nil? && resumable_protocol_version?(session[:server_session].protocol_version)
        end

        # Membership in the supported list keeps an unknown future version out: `initialize` only ever records
        # a negotiated handshake version, so this is belt and braces, as in the TypeScript SDK.
        def resumable_protocol_version?(version)
          version.is_a?(String) &&
            MCP::Configuration::SUPPORTED_STABLE_PROTOCOL_VERSIONS.include?(version) &&
            version >= RESUMABLE_PROTOCOL_VERSION
        end

        # The event store stream the messages for `related_request_id` belong to (the GET stream for `nil`), or `nil`
        # when nothing is to be stored: no store, a request not in flight, or a GET stream the client has not opened
        # yet and so has no cursor into.
        def resolve_stream_id(session, related_request_id)
          return unless @event_store

          if related_request_id
            session.dig(:post_stream_entries, related_request_id, :stream_id)
          elsif session[:get_stream_opened]
            session[:get_stream_id]
          end
        end

        # Runs the block under the session's store lock, which orders the storing of a message and the choice of its
        # stream against a replay pass and the attachment of a resumed stream (see `store_and_write`); `false` when
        # the session is gone. The lock is created on first use, so a session built before this transport kept one is
        # served too. It is held across store calls but never across a stream write, so a stalled reader stalls nobody.
        def with_session_store_lock(session_id)
          lock = @mutex.synchronize do
            session = @sessions[session_id]
            session && (session[:store_mutex] ||= Mutex.new)
          end
          return false unless lock

          lock.synchronize { yield }
          true
        end

        # Delivers `json`, a JSON-RPC message, on the session's stream for `related_request_id` (the GET stream for `nil`).
        # With an event store the message is stored first and written with the id the store assigned, so one written while
        # the stream is disconnected is replayed when the client resumes. The store and the choice of the stream share one hold of
        # the session's store lock, which `replay_and_attach` holds across each replay pass and the attachment of the resumed stream:
        # a message is therefore either in a set that replay writes to the resumed stream or written to that stream by
        # its own sender afterwards, never missed by both or written to it twice. The write itself runs outside every lock.
        # Returns `true` when the message reached a live stream or was stored for the reconnect, `false` otherwise.
        #
        # A message the transport pushes on its own (a notification, a server-to-client request) is written under `stream_write_timeout:`,
        # since its sender writes to stream after stream. `pushed: false` is for the response of a request,
        # written on that request's own thread, which waits for its reader as it did before.
        def store_and_write(session_id, related_request_id, json, pushed: true)
          event_id = nil
          stream = nil
          streams_to_close = []
          locked = with_session_store_lock(session_id) do
            stream_id = @mutex.synchronize do
              session = @sessions[session_id]
              session && resolve_stream_id(session, related_request_id)
            end
            event_id = stream_id && safe_store_event(stream_id, json)

            stream = @mutex.synchronize do
              session = @sessions[session_id]
              session && active_stream(session, streams_to_close, related_request_id: related_request_id)
            end
          end

          close_streams(streams_to_close)
          return false unless locked

          written = false
          if stream
            begin
              if pushed
                push_to_stream(stream, json, event_id: event_id)
              else
                send_to_stream(stream, json, event_id: event_id)
              end

              written = true
            rescue *STREAM_WRITE_ERRORS => e
              report_stream_write_failure(e, { session_id: session_id, error: "Failed to send message" })

              drop_broken_stream(session_id, stream, related_request_id)
            end
          end

          written || !event_id.nil?
        end

        # Opens `stream`, the connection the caller has just put in place for `related_request_id`, with the priming event,
        # stored first so its id is a cursor in the stream like any other. Only for sessions that negotiated
        # `RESUMABLE_PROTOCOL_VERSION` or later.
        #
        # The write has no deadline, since it is made on the thread of the request that opened or resumed the connection,
        # so it goes to that connection and no other: when a later resume has taken its place in the meantime,
        # nothing is written, and that resume primes the connection it attached.
        def write_priming_event(session_id, related_request_id, stream)
          event_id = nil
          streams_to_close = []
          with_session_store_lock(session_id) do
            stream_id = @mutex.synchronize do
              session = @sessions[session_id]
              next unless session && resumable_session?(session)
              next unless active_stream(session, streams_to_close, related_request_id: related_request_id).equal?(stream)

              resolve_stream_id(session, related_request_id)
            end
            event_id = stream_id && safe_store_event(stream_id, nil)
          end
          close_streams(streams_to_close)
          return unless event_id

          send_priming_event_to_stream(stream, event_id)
          mark_primed(session_id, related_request_id, stream)
        rescue *STREAM_WRITE_ERRORS => e
          @server.configuration.exception_reporter.call(e, { session_id: session_id, error: "Failed to send message" })
          drop_broken_stream(session_id, stream, related_request_id)
        end

        # Records that `stream` received its priming event, which `close_sse_stream` and `close_standalone_sse_stream`
        # require before they close it on purpose: a connection without one has given the client no cursor to come
        # back with. Compared by identity, so a connection opened in the stream's place starts unprimed.
        def mark_primed(session_id, related_request_id, stream)
          @mutex.synchronize do
            session = @sessions[session_id]
            next unless session

            if related_request_id
              entry = session.dig(:post_stream_entries, related_request_id)
              entry[:primed_stream] = stream if entry && session.dig(:post_request_streams, related_request_id).equal?(stream)
            elsif session[:get_sse_stream].equal?(stream)
              session[:get_primed_stream] = stream
            end
          end
        end

        # A failing store must not take the request or the session down with it: the frame is written without an id
        # (the client's cursor stays at the previous event, which costs it this one event on resume) and the failure
        # is reported. An id with a line break would end the SSE frame early, so it is refused the same way.
        def safe_store_event(stream_id, message)
          event_id = @event_store.store_event(stream_id, message)
          return event_id if valid_event_id?(event_id)

          report_event_store_failure(ArgumentError.new("event store returned an invalid event id"), stream_id)
          nil
        rescue StandardError => e
          report_event_store_failure(e, stream_id)
          nil
        end

        def safe_events_after(last_event_id)
          replay = @event_store.events_after(last_event_id)
          return unless replay.is_a?(Array) && replay.size == 2 && replay[0].is_a?(String) && replay[1].is_a?(Array)

          replay
        rescue StandardError => e
          report_event_store_failure(e, nil)
          nil
        end

        def valid_event_id?(event_id)
          event_id.is_a?(String) && !event_id.empty? && !event_id.match?(/[\r\n]/)
        end

        def report_event_store_failure(error, stream_id)
          @server.configuration.exception_reporter.call(error, { stream_id: stream_id, error: "Event store failure" })
        end

        # Serves a GET carrying `Last-Event-ID` (SEP-1699): the stream the event belongs to is replayed from that event and,
        # when it is still open on the server side (the session's GET stream, or the response stream of a request still in flight),
        # the new connection takes the old one's place. The stream must belong to this session: an id of another session,
        # or one the store no longer knows, is answered 400 without replaying anything, and the two cases are not told apart.
        def resume_sse_stream(session_id, last_event_id, auth_info)
          replay = safe_events_after(last_event_id)
          return unknown_last_event_id_response unless replay && owned_stream_id?(session_id, replay[0])

          body = proc do |stream|
            replay_and_attach(session_id, last_event_id, stream, auth_info)
          end

          [200, SSE_HEADERS.dup, body]
        end

        # The value is not echoed: it is client-supplied and nothing about it needs confirming.
        def unknown_last_event_id_response
          json_rpc_error_response(
            status: 400,
            code: JsonRpcHandler::ErrorCode::INVALID_REQUEST,
            message: "Bad Request: Unknown Last-Event-ID",
          )
        end

        # Writes the events stored on the stream after `last_event_id` to `stream`, then puts `stream` in place of the connection
        # that stream was last carried by. Each pass takes the events stored since the cursor under the session's store lock
        # and writes them outside it; the pass that finds none left attaches the stream under the same hold, so a message stored
        # between the last replayed event and the attachment is impossible: it is either replayed by a further pass or written to
        # the attached stream by its own sender. A resume whose `REPLAY_PASS_LIMIT` passes all found events is closed behind
        # the last batch instead of attached, so no connection replays without end and the lock is still never held across a write;
        # the client reconnects from its new cursor after `retry`, as after any disconnect.
        def replay_and_attach(session_id, last_event_id, stream, auth_info)
          cursor = last_event_id
          attachment = nil
          passes = 0

          until attachment
            events = []
            passes += 1
            locked = with_session_store_lock(session_id) do
              replay = safe_events_after(cursor)
              stream_id = replay && replay[0]
              if stream_id && owned_stream_id?(session_id, stream_id)
                events = replay[1]
                attachment = attach_resumed_stream(session_id, stream_id, stream, auth_info) if events.empty?
              else
                attachment = :refused
              end
            end
            attachment = :refused unless locked
            attachment ||= :behind if passes >= REPLAY_PASS_LIMIT

            events.each do |event_id, message|
              cursor = event_id
              next unless message.is_a?(String)

              send_to_stream(stream, message, event_id: valid_event_id?(event_id) ? event_id : nil)
            end
          end

          finish_resumed_stream(session_id, stream, attachment)
        rescue *STREAM_WRITE_ERRORS => e
          @server.configuration.exception_reporter.call(e, { session_id: session_id, error: "Failed to replay events" })

          close_stream_safely(stream)
        end

        # Puts `stream` in place of the connection `stream_id` was last carried by, the session's GET stream or
        # the response stream of a request still in flight, and says which; `:retired` for the stream of a request already answered,
        # `:gone` for a session that no longer exists. A connection still attached there is handed back as `replaced` for closing:
        # the client presenting the id of its last event is the one that held it. Called under the session's store lock.
        def attach_resumed_stream(session_id, stream_id, stream, auth_info)
          @mutex.synchronize do
            session = @sessions[session_id]
            next :gone unless session

            if stream_id == session[:get_stream_id]
              replaced = detach_get_stream(session)
              session[:get_sse_stream] = stream
              session[:get_sse_stream_keepalive_wakeup] = ConditionVariable.new
              session[:get_sse_stream_expires_at] = stream_token_expiry(auth_info)
              session[:get_stream_opened] = true
              { kind: :get, replaced: replaced }
            elsif (request_id = request_id_of_stream(session, stream_id))
              replaced = session[:post_request_streams][request_id]
              session[:post_request_streams][request_id] = stream
              session[:post_stream_entries][request_id][:resumed] = stream
              { kind: :post, request_id: request_id, replaced: replaced }
            else
              :retired
            end
          end
        end

        # The stream of a request already answered has nothing more to carry once replayed, so that connection is
        # closed, as the spec asks after the response, and so is one that found events on each of its `REPLAY_PASS_LIMIT`
        # passes, which the client reconnects from its new cursor. An attached stream is primed, giving the client a cursor and
        # the `retry` field again, and a GET stream gets its keepalive.
        def finish_resumed_stream(session_id, stream, attachment)
          unless attachment.is_a?(Hash)
            close_stream_safely(stream)
            return
          end

          close_stream_safely(attachment[:replaced]) if attachment[:replaced]

          if attachment[:kind] == :get
            write_priming_event(session_id, nil, stream)
            start_keepalive_thread(session_id, stream)
          else
            write_priming_event(session_id, attachment[:request_id], stream)
          end
        end

        def request_id_of_stream(session, stream_id)
          entries = session[:post_stream_entries]
          return unless entries

          request_id, = entries.find { |_request_id, entry| entry[:stream_id] == stream_id }
          request_id
        end
      end
    end
  end
end
