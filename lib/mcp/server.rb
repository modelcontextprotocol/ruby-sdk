# frozen_string_literal: true

require "securerandom"

require_relative "../json_rpc_handler"
require_relative "cancellation"
require_relative "cancelled_error"
require_relative "client_capabilities"
require_relative "instrumentation"
require_relative "methods"
require_relative "logging_message_notification"
require_relative "progress"
require_relative "protocol_deprecations"
require_relative "server_context"
require_relative "server/capabilities"
require_relative "server/input_required_result"
require_relative "server/oauth"
require_relative "server/pagination"
require_relative "server/pending_response"
require_relative "server/request_state_security"
require_relative "server/subscription_bus"
require_relative "server/task_manager"
require_relative "server/transports"
require_relative "tasks"

module MCP
  class ToolNotUnique < StandardError
    def initialize(duplicated_tool_names)
      super(<<~MESSAGE)
        Tool names should be unique. Use `tool_name` to assign unique names to:
        #{duplicated_tool_names.join(", ")}
      MESSAGE
    end
  end

  class Server
    DEFAULT_VERSION = "0.1.0"

    UNSUPPORTED_PROPERTIES_UNTIL_2025_06_18 = [:description, :icons].freeze
    UNSUPPORTED_PROPERTIES_UNTIL_2025_03_26 = [:title, :websiteUrl].freeze

    # Servers return an array of completion values ranked by relevance, with maximum 100 items per response.
    # https://modelcontextprotocol.io/specification/2025-11-25/server/utilities/completion#completion-results
    MAX_COMPLETION_VALUES = 100

    class RequestHandlerError < StandardError
      attr_reader :error_type, :original_error, :error_code, :error_data

      def initialize(message, request, error_type: :internal_error, original_error: nil, error_code: nil, error_data: nil)
        super(message)
        @request = request
        @error_type = error_type
        @original_error = original_error
        @error_code = error_code
        @error_data = error_data
      end
    end

    class URLElicitationRequiredError < RequestHandlerError
      def initialize(elicitations)
        super(
          "URL elicitation required",
          nil,
          error_type: :url_elicitation_required,
          error_code: -32042,
          error_data: { elicitations: elicitations },
        )
      end
    end

    # Raised when a request carries a protocol version the server does not support under the stateless lifecycle of
    # MCP 2026-07-28 (SEP-2575). Maps to JSON-RPC error `-32022` with `data: { supported: [...], requested: "..." }`
    # so the client can select a mutually supported version and retry.
    #
    # https://github.com/modelcontextprotocol/modelcontextprotocol/pull/2575
    class UnsupportedProtocolVersionError < RequestHandlerError
      # No keyword parameters here: with one present, Ruby 2.7 would split a trailing symbol-keyed `request` Hash
      # into keywords and fail with "unknown keywords".
      def initialize(requested, request = nil)
        super(
          "Unsupported protocol version",
          request,
          error_type: :unsupported_protocol_version,
          error_code: ErrorCodes::UNSUPPORTED_PROTOCOL_VERSION,
          error_data: { supported: Configuration::SUPPORTED_MODERN_PROTOCOL_VERSIONS, requested: requested || "unknown" },
        )
      end
    end

    # Raised when processing a request requires a client capability the request did not declare in `_meta`
    # (`io.modelcontextprotocol/clientCapabilities`). Per SEP-2575, servers MUST NOT rely on capabilities
    # the client has not declared. Maps to JSON-RPC error `-32021` with `data: { requiredCapabilities: {...} }`
    # listing the missing capabilities.
    #
    # https://github.com/modelcontextprotocol/modelcontextprotocol/pull/2575
    class MissingRequiredClientCapabilityError < RequestHandlerError
      def initialize(required_capabilities, request = nil)
        super(
          "Missing required client capability",
          request,
          error_type: :missing_required_client_capability,
          error_code: ErrorCodes::MISSING_REQUIRED_CLIENT_CAPABILITY,
          error_data: { requiredCapabilities: required_capabilities },
        )
      end
    end

    # Raised when a requested resource URI does not exist. Per SEP-2164,
    # resource-not-found errors use the standard JSON-RPC Invalid Params code (-32602)
    # with the requested URI in the error `data` member. Raise this from
    # a `resources_read_handler` block for unknown URIs:
    #
    #   server.resources_read_handler do |params|
    #     raise MCP::Server::ResourceNotFoundError.new(params[:uri], params) unless known?(params[:uri])
    #     do_something(params[:uri])
    #   end
    #
    # https://github.com/modelcontextprotocol/modelcontextprotocol/pull/2164
    class ResourceNotFoundError < RequestHandlerError
      def initialize(uri, request = nil)
        # The explicit `error_code` keeps the descriptive message in the JSON-RPC
        # error response; `error_type: :invalid_params` alone would replace it
        # with the generic "Invalid params" string.
        super(
          "Resource not found: #{uri}",
          request,
          error_type: :invalid_params,
          error_code: JsonRpcHandler::ErrorCode::INVALID_PARAMS,
          error_data: { uri: uri },
        )
      end
    end

    # Raised when a server-to-client request (sampling, elicitation, `roots/list`, `ping`) goes unanswered past its timeout.
    # The spec asks implementations to bound every sent request so a peer that never answers cannot exhaust the sender's resources,
    # and to cancel the request on expiry; the transport sends `notifications/cancelled` before raising this.
    # These requests exist only on connections speaking 2025-11-25 or earlier, since the modern lifecycle forbids them.
    #
    # Left uncaught in a handler, this answers the client's originating request with `-32001` rather than a generic
    # internal error, so the peer that failed to answer can tell a timeout apart from a server fault. The code is not
    # spec-allocated: it sits in the implementation-defined server range and is the value the Python SDK reports for
    # this condition, so a client that already recognizes it there reads the same meaning here.
    #
    # https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle#timeouts
    class RequestTimeoutError < RequestHandlerError
      attr_reader :request_id, :timeout

      def initialize(message, request_id:, timeout:)
        super(message, nil, error_type: :request_timeout, error_code: -32001)
        @request_id = request_id
        @timeout = timeout
      end
    end

    class MethodAlreadyDefinedError < StandardError
      attr_reader :method_name

      def initialize(method_name)
        super("Method #{method_name} already defined")
        @method_name = method_name
      end
    end

    # Raised when a client response fails server-side validation, e.g., a success response
    # whose `result` field is missing or has the wrong type. This is distinct from a
    # client-returned JSON-RPC error.
    class ValidationError < StandardError; end

    include Instrumentation
    include Pagination

    # Allowed values for the SEP-2549 `cacheScope` cache hint.
    CACHE_SCOPES = ["public", "private"].freeze

    # Methods whose results are cacheable per SEP-2549.
    # On the modern wire (2026-07-28) the `ttlMs`/`cacheScope` hints are REQUIRED on these results,
    # so unset hints get the spec defaults there; on stable protocol versions emission stays opt-in
    # via `apply_cache_metadata`.
    CACHEABLE_RESULT_METHODS = [
      Methods::TOOLS_LIST,
      Methods::PROMPTS_LIST,
      Methods::RESOURCES_LIST,
      Methods::RESOURCES_TEMPLATES_LIST,
      Methods::RESOURCES_READ,
      # Both Skills results extend `CacheableResult`, so both carry the hints at 2026-07-28 (SEP-2640).
      Methods::SKILLS_LIST,
      Methods::SKILLS_GET,
    ].freeze

    # Top-level `resources/read` result keys a handler may return with string keys, such as a decoded JSON result.
    READ_RESULT_KEYS = { "contents" => :contents, "ttlMs" => :ttlMs, "cacheScope" => :cacheScope }.freeze
    private_constant :READ_RESULT_KEYS

    # What a `resources/read` answered that was built for the request: by a `resources_read_handler`, or by
    # the `contents` of a class-based resource or template that takes `server_context:`. See `build_read_resource_result`.
    RequestBuiltContents = Struct.new(:contents)
    private_constant :RequestBuiltContents

    attr_accessor :description, :name, :title, :version, :website_url, :instructions, :server_context, :configuration, :transport, :logging_message_notification
    attr_reader :tools, :prompts, :icons, :resources, :resource_templates, :page_size, :client_capabilities, :ttl_ms, :cache_scope, :request_state_security, :capabilities, :task_manager
    # The skills registered with `skills:` as a frozen Array (an empty one when only `skills_handlers` configured
    # the extension), or nil when the server serves no skills.
    attr_reader :skills

    # The event types of the Events extension (SEP-3415) as a frozen Array, or nil when the server serves no events.
    def events
      @event_types&.values&.freeze
    end

    # Replaces the icons advertised in `serverInfo`; a Hash is converted through `Icon.from`.
    def icons=(value)
      @icons = Icon.from_list(value)
    end

    # Replaces the capabilities (a Hash or an `MCP::Server::Capabilities` builder). The Skills extension rules
    # are checked before the value is taken, as at construction: the extension may be declared only when skills
    # are configured, `resources` must be declared alongside it, and `directoryRead` is not served.
    def capabilities=(value)
      candidate = normalize_capabilities(value)
      validate_skills_capabilities!(candidate)
      @capabilities = with_tasks_extension(candidate)
    end

    def initialize(
      description: nil,
      icons: [],
      name: "model_context_protocol",
      title: nil,
      version: DEFAULT_VERSION,
      website_url: nil,
      instructions: nil,
      tools: [],
      prompts: [],
      resources: [],
      resource_templates: [],
      skills: nil,
      events: nil,
      server_context: nil,
      configuration: nil,
      capabilities: nil,
      page_size: nil,
      ttl_ms: nil,
      cache_scope: nil,
      request_state_security: nil,
      input_required_legacy_shim: true,
      task_augmentation: nil,
      task_store: nil,
      task_executor: nil,
      task_ttl_ms: TaskManager::DEFAULT_TTL_MS,
      task_poll_interval_ms: TaskManager::DEFAULT_POLL_INTERVAL_MS,
      max_tasks: TaskManager::DEFAULT_MAX_TASKS,
      transport: nil
    )
      @description = description
      @icons = Icon.from_list(icons)
      @name = name
      @title = title
      @version = version
      @website_url = website_url
      @instructions = instructions
      @tools = tools.to_h { |t| [t.name_value, t] }
      @prompts = prompts.to_h { |p| [p.name_value, p] }
      @resources = resources.dup
      @resource_templates = resource_templates.dup
      # Skills (SEP-2640): `nil`, whether omitted or supplied, means the extension is not served; an empty Array
      # serves an empty catalog. The file map of directory-backed skills is built once here and never changes.
      @skills_configured = !skills.nil?
      @skills = skills.nil? ? nil : normalize_skills!(skills)
      @skills_index = (@skills || []).to_h { |skill| [skill.uri, skill] }
      @skill_files = Skill.file_map(@skills || [])
      @skill_file_roots = Skill.file_roots(@skills || [])
      @skills_list_handler = nil
      @skills_get_handler = nil
      @skills_methods_registered = false
      ensure_required_members!(resources, :uri, :name)
      ensure_required_members!(resource_templates, :uriTemplate, :name)
      ensure_no_skill_file_collision!(resources.map(&:uri))
      @resource_index = index_resources_by_uri(resources)
      @resources_list_handler = nil
      @tools_list_handler = nil
      @server_context = server_context
      self.page_size = page_size
      self.ttl_ms = ttl_ms
      self.cache_scope = cache_scope
      @request_state_security = request_state_security

      # Dual-era authoring (SEP-2322): on the legacy wire, an `input_required` result is fulfilled
      # through real server-to-client requests and the handler re-runs, so handlers written
      # in the 2026 style serve both eras. `false` restores the strict rejection of `input_required`
      # on legacy requests. Matches the TypeScript SDK's default-on legacy shim.
      @input_required_legacy_shim = input_required_legacy_shim
      @configuration = MCP.configuration.merge(configuration)
      @client = nil
      @client_protocol_version = nil
      # Accept either a plain Hash or an `MCP::Server::Capabilities` builder, normalized before `validate!`
      # so the Skills extension rules see the final Hash.
      @capabilities = normalize_capabilities(capabilities)

      # Tasks extension (SEP-2663): enabled by providing a `task_augmentation` predicate,
      # the per-request "should this `tools/call` become a task?" decision. `task_store` (where a record of each task is kept
      # for the other processes that serve the same clients, see `TaskManager#initialize`) and `task_executor` only tune
      # the enabled feature, as do `task_ttl_ms` (how long a task is kept, counted from its creation; `nil` keeps it for good),
      # `task_poll_interval_ms` and `max_tasks` (how many tasks are kept at once; `nil` for no bound).
      @task_augmentation = task_augmentation
      @task_manager = if task_augmentation
        TaskManager.new(
          shared_store: task_store,
          forward: ->(event) { forward_task_request(event) },
          executor: task_executor,
          exception_reporter: ->(exception, context) { report_exception(exception, context) },
          ttl_ms: task_ttl_ms,
          poll_interval_ms: task_poll_interval_ms,
          max_tasks: max_tasks,
        )
      elsif task_store || task_executor
        raise ArgumentError, "task_store/task_executor require task_augmentation to enable the tasks extension"
      end
      @task_manager&.on_status_change { |task| notify_task_status(task) }

      validate_tool_names!(tools.map(&:name_value))
      validate!

      @capabilities = with_tasks_extension(@capabilities)
      @client_capabilities = nil
      @logging_message_notification = nil

      @handlers = {
        Methods::RESOURCES_LIST => method(:list_resources),
        Methods::RESOURCES_READ => method(:read_resource),
        Methods::RESOURCES_TEMPLATES_LIST => method(:list_resource_templates),
        Methods::RESOURCES_SUBSCRIBE => ->(_) { {} },
        Methods::RESOURCES_UNSUBSCRIBE => ->(_) { {} },
        Methods::TOOLS_LIST => method(:list_tools),
        Methods::TOOLS_CALL => method(:call_tool),
        Methods::PROMPTS_LIST => method(:list_prompts),
        Methods::PROMPTS_GET => method(:get_prompt),
        Methods::INITIALIZE => method(:init),
        Methods::SERVER_DISCOVER => method(:discover),
        Methods::PING => ->(_) { {} },
        Methods::NOTIFICATIONS_INITIALIZED => ->(_) {},
        Methods::NOTIFICATIONS_PROGRESS => ->(_) {},
        Methods::NOTIFICATIONS_ROOTS_LIST_CHANGED => ->(_) {},
        Methods::COMPLETION_COMPLETE => ->(_) {},
        Methods::LOGGING_SET_LEVEL => method(:configure_logging_level),
      }

      if @task_manager
        @handlers[Methods::TASKS_GET] = method(:get_task)
        @handlers[Methods::TASKS_UPDATE] = method(:update_task)
        @handlers[Methods::TASKS_CANCEL] = method(:cancel_task)
      end

      # The protocol's own request methods, as opposed to the notifications above and to custom methods
      # registered later: these need a request id to be run.
      @protocol_request_methods = @handlers.keys.reject { |name| Methods.notification?(name) }.freeze
      register_skills_handlers! if @skills_configured

      # Events (SEP-3415): `nil`, whether omitted or supplied, means the extension is not served; an empty Array serves
      # an empty list of event types.
      @event_types = nil
      @events_methods_registered = false

      unless events.nil?
        raise ArgumentError, "events must be an Array of MCP::EventType classes (got #{events.class})." unless events.is_a?(Array)

        register_events_handlers!
        events.each { |event_type| register_event_type!(event_type) }
      end
      @transport = transport
    end

    # Processes a parsed JSON-RPC request and returns the response as a Hash.
    #
    # @param request [Hash] A parsed JSON-RPC request.
    # @param session [ServerSession, nil] Per-connection session. Passed by
    #   `ServerSession#handle` for session-scoped notification delivery.
    #   When `nil`, progress and logging notifications from tool handlers are silently skipped.
    # @param auth_info [Server::OAuth::AccessToken, nil] The verified access token
    #   for the current request, passed by the transport layer and exposed to
    #   handlers as `server_context.auth_info`.
    # @param tool_call_check [#call, nil] For a transport that has to compare a `tools/call` with the schema of
    #   its tool (the custom header check of the streamable HTTP transport): called with the tool the call resolved to
    #   and the request params, after the tool is found and before its arguments are examined. A message it returns
    #   refuses the call with `-32020` Header mismatch, and the tool does not run. An `events/poll` is checked the same way,
    #   with its event type in place of the tool. Not part of the public API.
    # @return [Hash, nil] The JSON-RPC response, or `nil` for notifications.
    def handle(request, session: nil, auth_info: nil, tool_call_check: nil)
      JsonRpcHandler.handle(request, id_validation_pattern: nil) do |method, request_id|
        handle_request(request, method, session: session, related_request_id: request_id, auth_info: auth_info, tool_call_check: tool_call_check)
      end
    end

    # Processes a JSON-RPC request string and returns the response as a JSON string.
    #
    # @param request [String] A JSON-RPC request as a JSON string.
    # @param session [ServerSession, nil] Per-connection session. Passed by
    #   `ServerSession#handle_json` for session-scoped notification delivery.
    #   When `nil`, progress and logging notifications from tool handlers are silently skipped.
    # @param auth_info [Server::OAuth::AccessToken, nil] The verified access token
    #   for the current request, as in `handle`.
    # @return [String, nil] The JSON-RPC response as JSON, or `nil` for notifications.
    def handle_json(request, session: nil, auth_info: nil)
      on_generate_error = ->(error) { report_exception(error, { error: "Failed to generate response" }) }
      JsonRpcHandler.handle_json(request, id_validation_pattern: nil, on_generate_error: on_generate_error) do |method, request_id|
        handle_request(request, method, session: session, related_request_id: request_id, auth_info: auth_info)
      end
    end

    def define_tool(name: nil, title: nil, description: nil, icons: [], input_schema: nil, output_schema: nil, annotations: nil, meta: nil, &block)
      tool = Tool.define(name: name, title: title, description: description, icons: icons, input_schema: input_schema, output_schema: output_schema, annotations: annotations, meta: meta, &block)
      tool_name = tool.name_value

      raise ToolNotUnique, [tool_name] if @tools.key?(tool_name)

      validate!(tools: @tools.merge(tool_name => tool))
      @tools[tool_name] = tool
      nil
    end

    def define_prompt(name: nil, title: nil, description: nil, icons: [], arguments: [], meta: nil, &block)
      prompt = Prompt.define(name: name, title: title, description: description, icons: icons, arguments: arguments, meta: meta, &block)
      prompt_name = prompt.name_value

      validate!(prompts: @prompts.merge(prompt_name => prompt))
      @prompts[prompt_name] = prompt
      nil
    end

    def define_resource(uri: nil, name: nil, title: nil, description: nil, icons: [], mime_type: nil, annotations: nil, size: nil, meta: nil, &block)
      resource = Resource.define(
        uri: uri, name: name, title: title, description: description, icons: icons,
        mime_type: mime_type, annotations: annotations, size: size, meta: meta,
        &block
      )
      ensure_required_members!([resource], :uri, :name)
      ensure_no_skill_file_collision!([resource.uri])
      @resources << resource
      @resource_index[resource.uri] = resource

      validate!
    end

    def define_resource_template(uri_template: nil, name: nil, title: nil, description: nil, icons: [], mime_type: nil, annotations: nil, meta: nil, &block)
      resource_template = ResourceTemplate.define(
        uri_template: uri_template, name: name, title: title, description: description, icons: icons,
        mime_type: mime_type, annotations: annotations, meta: meta,
        &block
      )

      ensure_required_members!([resource_template], :uriTemplate, :name)
      @resource_templates << resource_template

      validate!
    end

    # Defines an event type of the Events extension (SEP-3415) and serves it, which also makes the server offer
    # the extension. The block is the event type's `check`; see `MCP::EventType.define`.
    def define_event(name:, title: nil, description: nil, input_schema: nil, payload_schema: nil, next_poll_ms: nil, max_events: nil, meta: nil, authorize: nil, &block)
      event_type = EventType.define(
        name: name, title: title, description: description, input_schema: input_schema, payload_schema: payload_schema,
        next_poll_ms: next_poll_ms, max_events: max_events, meta: meta, authorize: authorize,
        &block
      )
      register_event_type!(event_type)

      event_type
    end

    def resource_templates=(resource_templates)
      ensure_required_members!(resource_templates, :uriTemplate, :name)
      @resource_templates = resource_templates.dup
    end

    def resources=(resources)
      ensure_required_members!(resources, :uri, :name)
      ensure_no_skill_file_collision!(resources.map(&:uri))
      @resources = resources.dup
      @resource_index = index_resources_by_uri(resources)
    end

    # Replaces the tools, indexed by name as the constructor indexes them. Takes an Array, or the Hash `#tools`
    # returns. Every check runs before anything is assigned, so a failure leaves the previous tools in place.
    def tools=(tools)
      tools = tools.values if tools.is_a?(Hash)
      validate_tool_names!(tools.map(&:name_value))
      indexed = tools.to_h { |t| [t.name_value, t] }
      validate!(tools: indexed)
      @tools = indexed
    end

    # Replaces the prompts, indexed by name as the constructor indexes them. Takes an Array, or the Hash
    # `#prompts` returns. Every check runs before anything is assigned, so a failure leaves the previous prompts
    # in place.
    def prompts=(prompts)
      prompts = prompts.values if prompts.is_a?(Hash)
      indexed = prompts.to_h { |p| [p.name_value, p] }
      validate!(prompts: indexed)
      @prompts = indexed
    end

    def define_custom_method(method_name:, &block)
      if @handlers.key?(method_name)
        raise MethodAlreadyDefinedError, method_name
      end

      @handlers[method_name] = block
    end

    def page_size=(page_size)
      unless page_size.nil? || (page_size.is_a?(Integer) && page_size > 0)
        raise ArgumentError, "page_size must be nil or a positive integer"
      end

      @page_size = page_size
    end

    # SEP-2549 cache hint: freshness lifetime in milliseconds for list and read results
    # (max-age semantics; 0 means do not cache). Emission is opt-in: when both `ttl_ms`
    # and `cache_scope` are nil, results are serialized exactly as before.
    def ttl_ms=(ttl_ms)
      unless ttl_ms.nil? || (ttl_ms.is_a?(Integer) && ttl_ms >= 0)
        raise ArgumentError, "ttl_ms must be nil or a non-negative integer"
      end

      @ttl_ms = ttl_ms
    end

    # SEP-2549 cache hint: whether shared intermediaries may cache the result ("public")
    # or only the requesting client ("private").
    def cache_scope=(cache_scope)
      unless cache_scope.nil? || CACHE_SCOPES.include?(cache_scope)
        raise ArgumentError, "cache_scope must be nil, \"public\", or \"private\""
      end

      @cache_scope = cache_scope
    end

    # Pushes a `notifications/tasks` status update (SEP-2663) carrying the complete `DetailedTask`.
    # Delivery is subscription-gated: only transports serving `subscriptions/listen` can honor the contract that
    # clients subscribe to task notifications, so other transports (e.g. stdio) stay silent and clients poll `tasks/get` instead.
    def notify_task_status(task)
      return unless @transport
      return unless @transport.respond_to?(:serves_subscriptions_listen?) && @transport.serves_subscriptions_listen?

      # String keys, as in `notify_log_message`: Ruby 2.7 reads a last argument whose keys are all Symbols
      # as the keywords of the transport's `send_notification`, which then refuses them.
      @transport.send_notification(Methods::NOTIFICATIONS_TASKS, task.to_detailed_hash.transform_keys(&:to_s))
    rescue => e
      report_exception(e, { notification: Methods::NOTIFICATIONS_TASKS, task_id: task.task_id })
    end

    # The task ids of a `subscriptions/listen` filter that the caller may follow: those of tasks that exist and
    # were created by the principal of the listen request. An id of someone else's task is left out exactly like
    # an unknown one. Public only so that `StreamableHTTPTransport` can call it.
    #
    # @api private
    # @param task_ids [Array<String>] The `taskIds` of a `subscriptions/listen` request.
    # @param auth_info [MCP::Server::OAuth::AccessToken, nil] The token that authenticated that request.
    # @return [Array<String>]
    def owned_task_ids(task_ids, auth_info: nil)
      return [] unless @task_manager

      # The changes of a task that another process runs reach the streams of this one only over a bus.
      remote = @transport.respond_to?(:forwards_task_requests?) && @transport.forwards_task_requests?
      @task_manager.owned_task_ids(task_ids.uniq, owner: task_owner(auth_info), remote: remote)
    end

    # Carries out a `tasks/cancel` or `tasks/update` that another process received for a task and handed over
    # the subscription bus (`MCP::Subscriptions::TaskRequest`). Public only so that `StreamableHTTPTransport` can call it.
    #
    # @api private
    def handle_task_request(event)
      @task_manager&.apply(event)
    end

    def notify_tools_list_changed
      return unless @transport

      @transport.send_notification(Methods::NOTIFICATIONS_TOOLS_LIST_CHANGED)
    rescue => e
      report_exception(e, { notification: "tools_list_changed" })
    end

    def notify_prompts_list_changed
      return unless @transport

      @transport.send_notification(Methods::NOTIFICATIONS_PROMPTS_LIST_CHANGED)
    rescue => e
      report_exception(e, { notification: "prompts_list_changed" })
    end

    def notify_resources_list_changed
      return unless @transport

      @transport.send_notification(Methods::NOTIFICATIONS_RESOURCES_LIST_CHANGED)
    rescue => e
      report_exception(e, { notification: "resources_list_changed" })
    end

    # @deprecated MCP Logging (`logging/setLevel` and `notifications/message`)
    #   is deprecated as of MCP protocol version 2026-07-28 (SEP-2577).
    #   Use stderr or OpenTelemetry instead.
    def notify_log_message(data:, level:, logger: nil)
      return unless @transport

      if @transport.respond_to?(:logging_sessions) && (sessions = @transport.logging_sessions)
        sessions.each do |session|
          session.notify_log_message(data: data, level: level, logger: logger)
        end
        return
      end
      return unless logging_message_notification&.should_notify?(level)

      params = { "data" => data, "level" => level }
      params["logger"] = logger if logger

      @transport.send_notification(Methods::NOTIFICATIONS_MESSAGE, params)
    rescue => e
      report_exception(e, { notification: "log_message" })
    end

    # Sets a handler for `notifications/roots/list_changed` notifications.
    # Called when a client notifies the server that its filesystem roots have changed.
    #
    # @yield [params] The notification params (typically `nil`).
    # @deprecated MCP Roots (`roots/list` and
    #   `notifications/roots/list_changed`) is deprecated as of MCP protocol
    #   version 2026-07-28 (SEP-2577). Use tool parameters, resource URIs,
    #   server configuration, or environment variables instead.
    def roots_list_changed_handler(&block)
      @handlers[Methods::NOTIFICATIONS_ROOTS_LIST_CHANGED] = block
    end

    # Sets a custom handler for the tools visible to a request, letting them depend on request context such as
    # the authenticated principal or granted scope. The block returns the tool collection for the request;
    # the framework paginates it for `tools/list` and stamps the same cache hints it applies to the registered tools,
    # so the block returns only the array, not the paginated result. Since the list can depend on the caller, it is never
    # marked `cacheScope: "public"`: where the `cache_scope` of the server would make it so, the result says `"private"`.
    # A block that declares a `server_context:` keyword receives an `MCP::ServerContext`. When no handler is set,
    # the registered tools are used unchanged.
    #
    # The returned collection is both what `tools/list` advertises and what `tools/call` resolves against:
    # a tool the block leaves out is refused as not found, and a tool it returns is callable
    # whether or not it is registered on the server.
    #
    # The block is invoked once per `tools/list` page and once per `tools/call`, so it should be cheap and
    # must return a stable ordering across the pages of one logical query; the cursor is a positional offset
    # into the returned collection.
    #
    # @yield [params, server_context:] The `tools/list` or `tools/call` request params,
    #   and an `MCP::ServerContext` when declared.
    # @yieldreturn [Array<MCP::Tool>] The tools visible to the request.
    def tools_list_handler(&block)
      @tools_list_handler = block
    end

    # The tool a `tools/call` naming `name` resolves to when that can be told before the request is dispatched:
    # `nil` for a name that is not registered, and always with a `tools_list_handler`, whose answer belongs to
    # the dispatch that asks for it.
    #
    # @api private
    def tool_known_ahead_of_dispatch(name)
      tools[name] unless @tools_list_handler
    end

    # Whether a request for `method` reaches a handler, by the two checks the dispatch makes first: a handler is registered,
    # and the capability the method belongs to is declared.
    #
    # @api private
    def implements_method?(method)
      return false unless @handlers[method]

      Methods.ensure_capability!(method, effective_capabilities)
      true
    rescue Methods::MissingRequiredCapabilityError
      false
    end

    # Sets a custom handler for `resources/list` requests, letting the visible list depend on request context such as
    # the authenticated principal or granted scope. The block returns the resource collection to serve;
    # the framework paginates it and stamps SEP-2549 cache hints exactly as it does for the constructor-provided resources,
    # so the block returns only the array, not the paginated result. Since the list can depend on the caller, it is never
    # marked `cacheScope: "public"`: where the `cache_scope` of the server would make it so, the result says `"private"`.
    # A block that declares a `server_context:` keyword receives an `MCP::ServerContext`. When no handler is set,
    # the constructor-provided `resources` array is served unchanged.
    #
    # Leaving a resource out of the list does not keep a client that knows its URI from reading it: check the caller in
    # the `contents` of the resource, or in a `resources_read_handler`.
    #
    # The block is invoked once per page, so it must return a stable ordering across the pages of one logical query;
    # the cursor is a positional offset into the returned collection.
    #
    # @yield [params, server_context:] The request params, and an `MCP::ServerContext` when declared.
    # @yieldreturn [Array<MCP::Resource>] The resources to paginate.
    def resources_list_handler(&block)
      @resources_list_handler = block
    end

    # Sets a custom handler for `resources/read` requests.
    # The block receives the parsed request params and should return resource
    # contents. The return value is set as the `contents` field of the response.
    # Since the contents can depend on the caller, the result is never marked `cacheScope: "public"` by the `cache_scope`
    # of the server alone: it says `"private"` unless the block returns a full result Hash that states `cacheScope`.
    #
    # @yield [params] The request params containing `:uri`.
    # @yieldreturn [Array<Hash, MCP::Resource::Contents>, Hash, MCP::Resource::Contents] Resource contents:
    #   content items as Hashes or content objects, or one of them.
    def resources_read_handler(&block)
      @handlers[Methods::RESOURCES_READ] = block
    end

    # Serves the Skills extension (SEP-2640) from per-request handlers instead of the `skills:` registry, for
    # catalogs that depend on the caller. Both handlers are required because a server declaring the extension
    # MUST answer `skills/get` for every skill it serves, listed or not.
    #
    # `list` receives the request params (and `server_context:` when it declares the keyword) and returns
    # the whole collection of `MCP::Skill` in a stable order; the server paginates it. `get` returns the `MCP::Skill`
    # for `params[:uri]`, or nil for `-32602`. A result that is not what these contracts describe is answered
    # with `-32603`.
    #
    # A server serves skills from the `skills:` registry or from handlers, never both: a registered skill,
    # its `SKILL.md` entry in `resources/list`, and its files are served to every caller, which a catalog that
    # hides a skill from some callers must not inherit, so handlers are refused while the registry holds skills.
    # With handlers the application serves the files itself and applies the same rule there, for example from
    # `resources_read_handler` with `MCP::Skill.read_file(skills_for(server_context), params[:uri])`.
    # A skill nested in the directory of another is served through the enclosing skill as well, whose manifest
    # lists its files, so hiding it from a caller means withholding the enclosing skill too.
    # What the handlers answer is never stamped `cacheScope: "public"`: where the `cache_scope` of the server
    # would make it so, the result says `"private"`.
    # Every check runs before anything is assigned, so a failure leaves the previous configuration in place.
    def skills_handlers(list:, get:)
      unless list.respond_to?(:call) && get.respond_to?(:call)
        raise ArgumentError, "skills_handlers requires callable list: and get: handlers."
      end
      if @skills && !@skills.empty?
        raise ArgumentError, "skills_handlers cannot be combined with skills in the skills: registry, which are served " \
          "to every caller, files included. Return the skills from the handlers and serve their files yourself."
      end

      validate_skills_capabilities!(@capabilities, configured: true)
      unless @skills_methods_registered
        [Methods::SKILLS_LIST, Methods::SKILLS_GET].each do |method_name|
          raise MethodAlreadyDefinedError, method_name if @handlers.key?(method_name)
        end
      end

      @skills_list_handler = list
      @skills_get_handler = get
      @skills ||= [].freeze
      @skills_configured = true
      register_skills_handlers!
    end

    # Sets a custom handler for `completion/complete` requests.
    # The block receives the parsed request params and should return completion values.
    #
    # @yield [params] The request params containing `:ref`, `:argument`, and optionally `:context`.
    # @yieldreturn [Hash] A hash with `:completion` key containing `:values`, optional `:total`, and `:hasMore`.
    def completion_handler(&block)
      @handlers[Methods::COMPLETION_COMPLETE] = block
    end

    # Sets a custom handler for `resources/subscribe` requests.
    # The block receives the parsed request params. The response is an empty result, except that
    # a `_meta` hash the block returns is passed through - the spec defines no other member for this result,
    # so any other field the block returns is dropped. Nest a subscription identifier or other advisory data
    # under `_meta`.
    #
    # @yield [params] The request params containing `:uri`.
    # @yieldreturn [Hash, nil] Optionally `{ _meta: { ... } }`; any other shape yields an empty result.
    def resources_subscribe_handler(&block)
      @handlers[Methods::RESOURCES_SUBSCRIBE] = block
    end

    # Sets a custom handler for `resources/unsubscribe` requests.
    # The block receives the parsed request params. The response is an empty result, except that
    # a `_meta` hash the block returns is passed through - the spec defines no other member for this result,
    # so any other field the block returns is dropped. Nest a subscription identifier or other advisory data
    # under `_meta`.
    #
    # @yield [params] The request params containing `:uri`.
    # @yieldreturn [Hash, nil] Optionally `{ _meta: { ... } }`; any other shape yields an empty result.
    def resources_unsubscribe_handler(&block)
      @handlers[Methods::RESOURCES_UNSUBSCRIBE] = block
    end

    # Returns the distinct members of `uris` that the `resources_subscribe_handler` accepts, calling it once per URI
    # with `{ uri: }`, plus `_meta` when given. `subscriptions/listen` takes the place of `resources/subscribe`
    # in the 2026-07-28 lifecycle, so the handler keeps deciding which resources a client may follow there too.
    # A URI the handler raises for is reported and left out, as the spec lets the acknowledgement honor a subset of
    # what was requested; any return value accepts the URI and is otherwise discarded. The `server_context` has no session,
    # related request id, or cancellation. Public only so that `StreamableHTTPTransport` can call it.
    #
    # @api private
    # @param uris [Array<String>] The `resourceSubscriptions` of a `subscriptions/listen` request.
    # @param meta [Hash, nil] The `_meta` of that request.
    # @param envelope [MCP::RequestEnvelope, nil] The envelope of that request.
    # @param auth_info [MCP::Server::OAuth::AccessToken, nil] The token that authenticated that request.
    # @return [Array<String>]
    def subscribable_resource_uris(uris, meta: nil, envelope: nil, auth_info: nil)
      handler = @handlers[Methods::RESOURCES_SUBSCRIBE]

      uris.uniq.select do |uri|
        params = { uri: uri }
        params[:_meta] = meta if meta
        dispatch_optional_context_handler(handler, params, envelope: envelope, auth_info: auth_info)
        true
      rescue RequestHandlerError => e
        report_exception(e.original_error || e, { request: params })
        false
      rescue *TaskManager::WORK_ERRORS => e
        report_exception(e, { request: params })
        false
      end
    end

    def build_sampling_params(
      capabilities,
      messages:,
      max_tokens:,
      system_prompt: nil,
      model_preferences: nil,
      include_context: nil,
      temperature: nil,
      stop_sequences: nil,
      metadata: nil,
      tools: nil,
      tool_choice: nil
    )
      sampling = ClientCapabilities.value(capabilities, :sampling)
      unless sampling
        raise "Client does not support sampling."
      end

      sampling_tools = ClientCapabilities.value(sampling, :tools)
      if tools && !sampling_tools
        raise "Client does not support sampling with tools."
      end

      if tool_choice && !sampling_tools
        raise "Client does not support sampling with tool_choice."
      end

      {
        messages: messages,
        maxTokens: max_tokens,
        systemPrompt: system_prompt,
        modelPreferences: model_preferences,
        includeContext: include_context,
        temperature: temperature,
        stopSequences: stop_sequences,
        metadata: metadata,
        tools: tools,
        toolChoice: tool_choice,
      }.compact
    end

    private

    def validate!(tools: @tools, prompts: @prompts)
      raise ArgumentError, "A tool must have a name to be registered. Pass `name:` or use `tool_name` to assign one." if tools.key?(nil)

      validate_skills_capabilities!(@capabilities)

      # NOTE: The draft protocol version is the next version after 2025-11-25.
      if @configuration.protocol_version <= "2025-06-18"
        if server_info.key?(:description)
          message = "Error occurred in server_info. `description` is not supported in protocol version 2025-06-18 or earlier"
          raise ArgumentError, message
        end

        tools_with_ref = tools.each_with_object([]) do |(tool_name, tool), names|
          names << tool_name if schema_contains_ref?(tool.input_schema_value.to_h)
        end
        unless tools_with_ref.empty?
          message = "Error occurred in #{tools_with_ref.join(", ")}. `$ref` in input schemas is supported by protocol version 2025-11-25 or higher"
          raise ArgumentError, message
        end
      end

      if @configuration.protocol_version <= "2025-03-26"
        if server_info.key?(:title) || server_info.key?(:websiteUrl)
          message = "Error occurred in server_info. `title` or `website_url` are not supported in protocol version 2025-03-26 or earlier"
          raise ArgumentError, message
        end

        primitive_titles = [tools.values, prompts.values, @resources, @resource_templates].flatten.map(&:title)

        if primitive_titles.any?
          message = "Error occurred in #{primitive_titles.join(", ")}. `title` is not supported in protocol version 2025-03-26 or earlier"
          raise ArgumentError, message
        end
      end

      if @configuration.protocol_version == "2024-11-05"
        if @instructions
          message = "`instructions` supported by protocol version 2025-03-26 or higher"
          raise ArgumentError, message
        end

        error_tool_names = tools.each_with_object([]) do |(tool_name, tool), error_tool_names|
          if tool.annotations
            error_tool_names << tool_name
          end
        end
        unless error_tool_names.empty?
          message = "Error occurred in #{error_tool_names.join(", ")}. `annotations` are supported by protocol version 2025-03-26 or higher"
          raise ArgumentError, message
        end
      end

      raise ArgumentError, "A prompt must have a name to be registered. Pass `name:` or use `prompt_name` to assign one." if prompts.key?(nil)
    end

    def validate_tool_names!(tool_names)
      duplicated_tool_names = tool_names.tally.filter_map { |name, count| name if count >= 2 }

      raise ToolNotUnique, duplicated_tool_names unless duplicated_tool_names.empty?
    end

    def schema_contains_ref?(schema)
      case schema
      when Hash
        schema.any? { |key, value| key.to_s == "$ref" || schema_contains_ref?(value) }
      when Array
        schema.any? { |element| schema_contains_ref?(element) }
      else
        false
      end
    end

    def handle_request(request, method, session: nil, related_request_id: nil, auth_info: nil, tool_call_check: nil)
      # A well-formed notification carries no JSON-RPC id and receives no response.
      # If a client erroneously sends a notification-only method with an id, the message
      # is framed as a request; since notification methods have no request handler,
      # returning `nil` here makes `JsonRpcHandler` report "Method not found", matching
      # the TypeScript and Python SDKs rather than emitting a spurious `result: null`.
      return if Methods.notification?(method) && !related_request_id.nil?

      # The mirror case: a request method of the protocol sent without an id is framed as a notification,
      # whose result the sender can never receive, so it is not run either; the TypeScript and Python servers
      # drop such a message the same way, as a notification they have no handler for. A custom method keeps
      # running without an id, since `define_custom_method` serves notifications too.
      return if related_request_id.nil? && @protocol_request_methods.include?(method)

      # `notifications/cancelled` is dispatched directly: it is a notification (no JSON-RPC id)
      # and intentionally bypasses the `@handlers` lookup, capability check, in-flight registry,
      # and rescue blocks below.
      if method == Methods::NOTIFICATIONS_CANCELLED
        return ->(params) { handle_cancelled_notification(params, session: session) }
      end

      handler = @handlers[method]
      unless handler
        instrument_call("unsupported_method", server_context: { request: request }) do |instrumentation_data|
          client = session&.client || @client
          instrumentation_data.merge!(client: client) if client
        end
        return
      end

      # SEP-2575 removes these RPCs from the modern lifecycle, so they answer with Method not found
      # there regardless of the server's declared capabilities: in this era the method does not exist
      # at all, which is why the check precedes `ensure_capability!`.
      if Methods::MODERN_REMOVED_METHODS.include?(method) && modern_request?(request, session)
        error = RequestHandlerError.new(
          "Method not found: #{method} is not part of the modern lifecycle (SEP-2575)",
          request,
          error_type: :method_not_found,
          error_code: JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND,
        )
        refuse_request!(error, request, method, session: session)
      end

      begin
        # The same snapshot `initialize` and `server/discover` advertise, so dispatch cannot disagree with it.
        Methods.ensure_capability!(method, effective_capabilities)
      rescue Methods::MissingRequiredCapabilityError => e
        # A method of a capability the server does not declare is one the server does not implement, so it is answered as Method not found,
        # which the TypeScript and Python servers return for a handler they never registered, and which the Streamable HTTP transport maps to
        # 404 on the modern lifecycle. Re-raised through RequestHandlerError, the one channel whose message is deliberately surfaced to clients:
        # `JsonRpcHandler`'s blind `rescue StandardError` no longer echoes exception messages into the error `data` member (CWE-209).
        error = RequestHandlerError.new(
          "Method not found",
          request,
          error_type: :method_not_found,
          error_code: JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND,
          error_data: e.message,
          original_error: e,
        )
        refuse_request!(error, request, method, session: session)
      end

      # `initialize` MUST NOT be cancelled (MCP spec 2025-11-25, cancellation item 2),
      # so do not track it in the in-flight registry.
      cancellation = nil
      if related_request_id && method != Methods::INITIALIZE && session
        cancellation = session.register_in_flight(related_request_id)

        # The spec puts the uniqueness obligation on the sender - "The request ID MUST NOT have been previously used by
        # the requestor within the same session" - and says nothing about what a receiver does with a duplicate.
        # Answering one is the only option that stays correct: the id routes request-scoped messages back to
        # the request that caused them, and the transport's rule is that those messages "SHOULD relate to
        # the originating client request", which a second live request under the same id makes impossible to honor
        # for either of them. Refused the same way a duplicate `initialize` is, and for the same reason:
        # so that a repeated id cannot silently displace state negotiated by the first one.
        if cancellation.nil?
          error = RequestHandlerError.new(
            "Invalid Request: request id #{related_request_id.inspect} is already in flight",
            request,
            error_type: :invalid_request,
          )
          refuse_request!(error, request, method, session: session)
        end
      end

      ->(params) do
        reported_exception = nil
        instrument_call(
          method,
          server_context: { request: request },
          exception_already_reported: ->(e) { reported_exception.equal?(e) },
        ) do |instrumentation_data|
          # Cancelled before its handler starts, as a request is when its session ended while it was being admitted.
          if cancellation&.cancelled?
            instrumentation_data.merge!(cancelled: true, cancellation_reason: cancellation.reason)
            next JsonRpcHandler::NO_RESPONSE
          end

          refuse_non_object_meta!(params)
          envelope = lift_request_envelope(params, method: method, session: session)

          # The envelope's `logLevel` member replaces `logging/setLevel` in the modern lifecycle:
          # it authorizes `notifications/message` for this request only (SEP-2575). Without it,
          # `ServerSession#notify_log_message` stays silent on modern-era sessions. An unrecognized level
          # reads as absent, so delivery stays off (the safe direction), matching the Python SDK.
          if envelope&.log_level && session.respond_to?(:configure_logging)
            request_logging = LoggingMessageNotification.new(level: envelope.log_level)
            session.configure_logging(request_logging) if request_logging.valid_level?
          end

          params = unseal_request_state(params, method: method, auth_info: auth_info) if @request_state_security

          result = case method
          when Methods::INITIALIZE
            init(params, session: session)
          when Methods::RESOURCES_READ
            validate_resource_read_params!(params)
            contents = read_resource_contents(params, instrumentation_data: instrumentation_data, session: session, related_request_id: related_request_id, cancellation: cancellation, envelope: envelope, auth_info: auth_info)

            # An SEP-2322 `input_required` result must not be wrapped as `contents` or stamped with SEP-2549 cache hints.
            contents.is_a?(InputRequiredResult) ? contents : build_read_resource_result(contents)
          when Methods::RESOURCES_SUBSCRIBE, Methods::RESOURCES_UNSUBSCRIBE
            validate_resource_subscription_params!(params)
            handler_result = dispatch_optional_context_handler(@handlers[method], params, session: session, related_request_id: related_request_id, cancellation: cancellation, envelope: envelope, auth_info: auth_info)

            subscription_result(handler_result)
          when Methods::TOOLS_CALL
            validate_object_params!(params)
            call_tool(params, instrumentation_data: instrumentation_data, session: session, related_request_id: related_request_id, cancellation: cancellation, envelope: envelope, auth_info: auth_info, tool_call_check: tool_call_check)
          when Methods::TASKS_GET
            get_task(params, instrumentation_data: instrumentation_data, envelope: envelope, auth_info: auth_info)
          when Methods::TASKS_UPDATE
            update_task(params, instrumentation_data: instrumentation_data, envelope: envelope, auth_info: auth_info)
          when Methods::TASKS_CANCEL
            cancel_task(params, instrumentation_data: instrumentation_data, envelope: envelope, auth_info: auth_info)
          when Methods::PROMPTS_GET
            validate_object_params!(params)
            get_prompt(params, instrumentation_data: instrumentation_data, session: session, related_request_id: related_request_id, cancellation: cancellation, envelope: envelope, auth_info: auth_info)
          when Methods::COMPLETION_COMPLETE
            complete(params, session: session, related_request_id: related_request_id, cancellation: cancellation, envelope: envelope, auth_info: auth_info)
          when Methods::LOGGING_SET_LEVEL
            validate_object_params!(params)
            configure_logging_level(params, session: session)
          when Methods::EVENTS_LIST
            if @events_methods_registered
              list_events(params, envelope: envelope)
            else
              dispatch_optional_context_handler(@handlers[method], params, session: session, related_request_id: related_request_id, cancellation: cancellation, envelope: envelope, auth_info: auth_info)
            end
          when Methods::EVENTS_POLL
            if @events_methods_registered
              validate_object_params!(params)
              poll_events(params, session: session, related_request_id: related_request_id, cancellation: cancellation, envelope: envelope, auth_info: auth_info, tool_call_check: tool_call_check)
            else
              dispatch_optional_context_handler(@handlers[method], params, session: session, related_request_id: related_request_id, cancellation: cancellation, envelope: envelope, auth_info: auth_info)
            end
          else
            dispatch_optional_context_handler(@handlers[method], params, session: session, related_request_id: related_request_id, cancellation: cancellation, envelope: envelope, auth_info: auth_info)
          end
          client = session&.client || @client
          instrumentation_data.merge!(client: client) if client

          if cancellation&.cancelled?
            instrumentation_data.merge!(cancelled: true, cancellation_reason: cancellation.reason)
            next JsonRpcHandler::NO_RESPONSE
          end

          # Runs after the cancellation check so a cancelled request stays suppressed
          # instead of turning into a gate error response.
          if result.is_a?(InputRequiredResult)
            result = if envelope.nil? && @input_required_legacy_shim && session
              run_legacy_input_required_shim(
                result,
                instrumentation_data: instrumentation_data,
                method: method,
                params: params,
                session: session,
                related_request_id: related_request_id,
                cancellation: cancellation,
                auth_info: auth_info,
              )
            else
              serialize_input_required_result(result, instrumentation_data: instrumentation_data, envelope: envelope, request: params, method: method, auth_info: auth_info)
            end
          end

          # SEP-2322 makes `resultType` REQUIRED on every result a 2026-07-28 server returns;
          # a missing value is only tolerated FROM earlier protocol versions. Results that already carry
          # a discriminator keep it; everything else on the modern wire is the standard shape,
          # `"complete"`. Legacy results stay unstamped: pre-2026 clients do not know the field.
          if envelope && result.is_a?(Hash) && !result.key?(:resultType)
            result = result.merge(resultType: ResultType::COMPLETE)
          end

          # SEP-2549 makes the `ttlMs`/`cacheScope` hints REQUIRED on cacheable results at 2026-07-28,
          # so unconfigured servers get `ttlMs: 0` (do not cache) and `cacheScope: "private"`:
          # the spec names no default scope, and `"private"` is the side that cannot leak
          # a user-dependent result through a shared cache, matching the TypeScript SDK's default
          # and `server/discover`. Values already in the result win.
          # Only complete results are cacheable: an SEP-2322 `input_required` round trip must not be stamped
          # (the stamp above guarantees `resultType` is present on every modern Hash result by this point).
          if envelope && result.is_a?(Hash) && CACHEABLE_RESULT_METHODS.include?(method) &&
              result[:resultType] == ResultType::COMPLETE && !(result.key?(:ttlMs) && result.key?(:cacheScope))
            result = { ttlMs: @ttl_ms || 0, cacheScope: @cache_scope || "private" }.merge(result)
          end

          result
        rescue CancelledError => e
          instrumentation_data.merge!(cancelled: true, cancellation_reason: e.reason)
          next JsonRpcHandler::NO_RESPONSE
        rescue OAuth::InsufficientScopeError => e
          # A handler's `require_scopes!` failure is a client authorization error, not a server fault:
          # surface it as an invalid-request JSON-RPC error whose message names the missing scopes.
          # HTTP-level 403 challenges remain the transport `required_scopes` gate's job.
          report_exception(e, { request: request })
          instrumentation_data.merge!(error: :insufficient_scope)
          next cancelled_response(cancellation, instrumentation_data) if cancellation&.cancelled?

          converted = RequestHandlerError.new(e.message, request, error_type: :invalid_request, original_error: e)
          reported_exception = converted
          raise converted
        rescue RequestHandlerError => e
          # A task method that names no task of the caller is an ordinary answer, and one any client can provoke at will,
          # so it is not an exception to report.
          report_exception(e.original_error || e, { request: request }) unless unreported_task_error?(e.original_error)
          instrumentation_data.merge!(error: e.error_type)
          next cancelled_response(cancellation, instrumentation_data) if cancellation&.cancelled?

          reported_exception = e
          raise e
        rescue *TaskManager::WORK_ERRORS => e
          report_exception(e, { request: request })
          instrumentation_data.merge!(error: :internal_error)
          next cancelled_response(cancellation, instrumentation_data) if cancellation&.cancelled?

          wrapped = RequestHandlerError.new("Internal error handling #{method} request", request, original_error: e)
          reported_exception = wrapped
          raise wrapped
        end
      ensure
        # Outside the instrumented block, which `configuration.around_request` may never run.
        #
        # `cancellation` is non-nil exactly when this request claimed the id above, so this also keeps `initialize`
        # (which never registers) from evicting an in-flight registration under a reused id when the duplicate-`initialize`
        # refusal raises out of the handler.
        session&.unregister_in_flight(related_request_id, cancellation: cancellation) if related_request_id && cancellation
      end
    end

    # Raises `error` for a request that is refused before its dispatch, once the instrumentation has seen it fail
    # as it sees any other request. A hook decides the result of a request that is dispatched, but not of this one:
    # whether it skips its block, rescues the error or raises one of its own, returning here would let the caller
    # go on to run the method it refuses. The refusal is an ordinary answer, and one any client can provoke at will,
    # so it is not an exception to report; what a hook raises itself is.
    def refuse_request!(error, request, method, session:)
      begin
        instrument_call(
          method,
          server_context: { request: request },
          exception_already_reported: ->(e) { error.equal?(e) },
        ) do |instrumentation_data|
          client = session&.client || @client
          instrumentation_data.merge!(client: client) if client
          instrumentation_data.merge!(error: error.error_type)
          raise error
        end
      rescue StandardError
        # Raised again below, in place of whatever a hook made of it.
      end

      raise error
    end

    # Whether this request belongs to the modern lifecycle, used to refuse the RPCs SEP-2575 removed from it.
    # A locked `ServerSession#era` is authoritative; until it locks, the request's own `_meta` envelope is
    # the signal. Both are needed because `StdioTransport` locks the era only after a response succeeds,
    # which would otherwise let the first request of a connection reach a method the modern lifecycle does not have.
    # The Python SDK gates the same way, on the envelope of each request rather than on connection state that
    # is only settled afterwards.
    #
    # A legacy-locked session is deliberately excluded: `lift_request_envelope` answers a modern envelope there
    # with the lifecycle violation, which names the cause better than Method not found.
    def modern_request?(request, session)
      era = session.respond_to?(:era) ? session.era : nil
      return true if era == :modern
      return false unless era.nil?

      RequestEnvelope.modern?(request.is_a?(Hash) ? request[:params] : nil)
    end

    # `_meta` is an object on every request (`MetaObject`); a String, Array, or number there carries no envelope,
    # no progress token, and no trace context, and the TypeScript and Python servers refuse it as invalid params on
    # both lifecycles. Refused before the envelope is read and before any handler can meet it in `server_context`.
    # `null` reads as absent, as it does for the Python server.
    def refuse_non_object_meta!(params)
      return unless params.is_a?(Hash)

      # Read as `RequestEnvelope` reads it, so the two cannot disagree on a Hash holding both key spellings.
      meta = params[:_meta]
      meta = params["_meta"] if meta.nil?
      return if meta.nil? || meta.is_a?(Hash)

      raise RequestHandlerError.new(
        "Invalid params: _meta must be an object",
        params,
        error_type: :invalid_params,
        error_code: JsonRpcHandler::ErrorCode::INVALID_PARAMS,
      )
    end

    # Lifts the SEP-2575 per-request `_meta` envelope for modern requests. Only a request whose `_meta` carries
    # the full required triple is classified as modern; a partial triple keeps flowing through the legacy path untouched.
    # Notifications carry no envelope (their `_meta` is a `NotificationMetaObject`), and `server/discover` is
    # pre-version discovery, so both are exempt. Era-locked sessions additionally enforce the dual-era rules:
    # on a modern session, `initialize` is rejected with `-32022` (the modern lifecycle has no handshake)
    # and the triple becomes required for every other request; on a legacy session, a modern envelope is rejected as
    # an invalid request because a connection can never change eras.
    def lift_request_envelope(params, method:, session:)
      return if Methods.notification?(method)

      era = session.respond_to?(:era) ? session.era : nil

      # Outside the modern era, `server/discover` stays envelope-exempt so legacy connections can probe capabilities
      # before any negotiation. Under the modern era every request carries the envelope, discovery included:
      # the conformance suite's 2026-07-28 requirements reject an envelope-less `server/discover` with `-32602` (SEP-2575).
      return if method == Methods::SERVER_DISCOVER && era != :modern

      if RequestEnvelope.modern?(params)
        if era == :legacy
          raise RequestHandlerError.new(
            "Invalid Request: the session already negotiated the legacy lifecycle via `initialize`",
            params,
            error_type: :invalid_request,
          )
        end

        RequestEnvelope.parse!(params, request: params)
      elsif era == :modern
        # A claim-less request on a modern session is a malformed envelope, not a malformed request:
        # the spec maps missing required envelope fields to Invalid params (`-32602`),
        # and the reference SDKs answer it naming the missing keys.
        raise RequestHandlerError.new(
          "Invalid params: missing or invalid `#{RequestEnvelope::REQUIRED_META_KEYS.join("`, `")}` in `_meta`",
          params,
          error_type: :invalid_params,
          error_code: JsonRpcHandler::ErrorCode::INVALID_PARAMS,
        )
      end
    end

    # Central gate and serializer for SEP-2322 `input_required` results, run once in the dispatch lambda for
    # whichever handler produced one. The result type exists only in the 2026-07-28 stateless lifecycle,
    # so a legacy request (no envelope) must not receive it: pre-2026 clients treat an unknown `resultType` as
    # a final result. The capability gate enforces the SEP-2575 rule that servers MUST NOT rely on
    # (or embed requests for) capabilities the client did not declare, and reports every missing capability at
    # once so the client sees the full set.
    def serialize_input_required_result(result, instrumentation_data:, envelope:, request:, method:, auth_info: nil)
      if envelope.nil?
        raise RequestHandlerError.new(
          "input_required results require the 2026-07-28 stateless lifecycle (SEP-2322)",
          request,
          error_type: :internal_error,
        )
      end

      missing = result.missing_client_capabilities(envelope.client_capabilities)
      raise MissingRequiredClientCapabilityError.new(missing, request) unless missing.empty?

      instrumentation_data.merge!(input_required: true)
      serialized = result.to_h

      if @request_state_security && serialized[:requestState]
        serialized = serialized.merge(requestState: @request_state_security.seal(
          serialized[:requestState],
          method: method,
          target: mrtr_target(request, method: method),
          arguments_digest: mrtr_arguments_digest(request),
          principal: @request_state_security.principal_for(auth_info: auth_info, server_context: server_context),
        ))
      end

      serialized
    end

    # Methods whose results may be `input_required` and whose retried requests carry
    # `inputResponses`/`requestState` (SEP-2322).
    MRTR_METHODS = [Methods::TOOLS_CALL, Methods::PROMPTS_GET, Methods::RESOURCES_READ].freeze

    # Fulfilment rounds the legacy shim runs before giving up, matching the TypeScript SDK's legacy shim default (`maxRounds: 8`).
    LEGACY_INPUT_REQUIRED_MAX_ROUNDS = 8

    # Dual-era authoring shim (SEP-2322): a handler on the legacy wire returned an `input_required` result,
    # which pre-2026 clients cannot understand, so the server fulfills it in place of the client's driver.
    # Every entry of `inputRequests` is sent as the equivalent real server-to-client request (associated with
    # the originating request per SEP-2260), the answers are collected under the same keys, and the handler
    # re-runs with `inputResponses`/`requestState` merged into the original params - the same deterministic replay
    # contract the modern client driver follows. The `requestState` round-trips in-process as the raw value
    # the handler wrote; `RequestStateSecurity` sealing is wire hardening and does not apply.
    def run_legacy_input_required_shim(result, instrumentation_data:, method:, params:, session:, related_request_id:, cancellation:, auth_info:)
      rounds = 0

      loop do
        missing = result.missing_client_capabilities(session.client_capabilities)
        unless missing.empty?
          # The explicit `error_code` keeps the descriptive message in the JSON-RPC error response
          # (the `ResourceNotFoundError` pattern). `-32021` is a 2026-07-28 code, so the legacy wire
          # gets a plain internal error.
          raise RequestHandlerError.new(
            "input_required requires client capabilities the client did not declare: #{missing.to_json}",
            params,
            error_type: :internal_error,
            error_code: JsonRpcHandler::ErrorCode::INTERNAL_ERROR,
          )
        end

        # `handle_request` checks for cancellation only before the shim starts, so the shim checks again before each leg,
        # before re-running the handler, and before returning its result: a client's `notifications/cancelled` can arrive
        # after it answered a leg or while the handler re-runs. `CancelledError` reaches the rescue a cancelled nested
        # request does, which suppresses the response.
        responses = (result.input_requests || {}).each_with_object({}) do |(key, entry), collected|
          cancellation&.raise_if_cancelled!
          collected[key] = session.fulfill_input_request(
            entry[:method],
            legacy_leg_params(entry),
            related_request_id: related_request_id,
          )
        end

        retry_params = params.reject { |key, _| [:inputResponses, :requestState].include?(key.to_sym) }
        retry_params[:inputResponses] = responses unless responses.empty?
        retry_params[:requestState] = result.request_state if result.request_state

        cancellation&.raise_if_cancelled!
        result = redispatch_mrtr_method(
          method,
          retry_params,
          instrumentation_data: instrumentation_data,
          session: session,
          related_request_id: related_request_id,
          cancellation: cancellation,
          auth_info: auth_info,
        )
        cancellation&.raise_if_cancelled!
        return result unless result.is_a?(InputRequiredResult)

        rounds += 1
        next if rounds < LEGACY_INPUT_REQUIRED_MAX_ROUNDS

        raise RequestHandlerError.new(
          "Handler still returned `input_required` after #{LEGACY_INPUT_REQUIRED_MAX_ROUNDS} legacy shim rounds (SEP-2322)",
          params,
          error_type: :internal_error,
          error_code: JsonRpcHandler::ErrorCode::INTERNAL_ERROR,
        )
      end
    end

    # The params an embedded entry sends on its legacy leg. Entries are forwarded verbatim with
    # one exception: the 2025-11-25 wire requires `elicitationId` on URL-mode elicitation requests,
    # a field the 2026-07-28 in-band shape dropped (correlation rides `requestState` there),
    # so a missing one is synthesized for the leg, matching the TypeScript SDK's shim.
    def legacy_leg_params(entry)
      params = entry[:params]
      return params unless entry[:method] == Methods::ELICITATION_CREATE
      return params if params.nil? || (params[:mode] || params["mode"]) != "url"
      return params if params.key?(:elicitationId) || params.key?("elicitationId")

      params.merge(elicitationId: SecureRandom.uuid)
    end

    # Re-runs the handler of one of the three MRTR-capable methods for
    # the legacy shim. Legacy wire, so no envelope is threaded. The access token is threaded: every round belongs to
    # the one authenticated request, so the handler sees the same `auth_info` on each.
    def redispatch_mrtr_method(method, params, instrumentation_data:, session:, related_request_id:, cancellation:, auth_info:)
      case method
      when Methods::TOOLS_CALL
        call_tool(params, instrumentation_data: instrumentation_data, session: session, related_request_id: related_request_id, cancellation: cancellation, auth_info: auth_info)
      when Methods::PROMPTS_GET
        get_prompt(params, instrumentation_data: instrumentation_data, session: session, related_request_id: related_request_id, cancellation: cancellation, auth_info: auth_info)
      when Methods::RESOURCES_READ
        contents = read_resource_contents(params, instrumentation_data: instrumentation_data, session: session, related_request_id: related_request_id, cancellation: cancellation, auth_info: auth_info)
        contents.is_a?(InputRequiredResult) ? contents : build_read_resource_result(contents)
      else
        raise RequestHandlerError.new(
          "input_required results are only supported for #{MRTR_METHODS.join(", ")}",
          params,
          error_type: :internal_error,
        )
      end
    end

    # Replaces a sealed client-echoed `requestState` with its verified plaintext before dispatch,
    # so handlers always read the state they wrote. A tampered, expired, or cross-request token is
    # rejected as invalid params, matching the Python SDK's "Invalid or expired requestState" behavior, and so is
    # a token presented by another principal than the one it was sealed for, or one whose principal cannot be named.
    def unseal_request_state(params, method:, auth_info: nil)
      return params unless MRTR_METHODS.include?(method)
      return params unless params.is_a?(Hash)

      sealed = params[:requestState] || params["requestState"]
      return params unless sealed

      plaintext = @request_state_security.unseal(
        sealed,
        method: method,
        target: mrtr_target(params, method: method),
        arguments_digest: mrtr_arguments_digest(params),
        principal: @request_state_security.principal_for(auth_info: auth_info, server_context: server_context),
      )
      key = params.key?("requestState") ? "requestState" : :requestState
      params.merge(key => plaintext)
    rescue RequestStateSecurity::InvalidStateError, RequestStateSecurity::PrincipalBindingError => e
      raise RequestHandlerError.new(
        "Invalid or expired requestState",
        params,
        error_type: :invalid_params,
        error_code: JsonRpcHandler::ErrorCode::INVALID_PARAMS,
        original_error: e,
      )
    end

    # What a sealed state is bound to besides the method and the arguments: the resource URI of a `resources/read`,
    # the tool or prompt name otherwise. The member is fixed per method, so a `name` added to the `params` of
    # a `resources/read` cannot stand in for the URI and carry a state over to another resource.
    def mrtr_target(params, method:)
      return "" unless params.is_a?(Hash)

      member = method == Methods::RESOURCES_READ ? "uri" : "name"
      params[member.to_sym] || params[member] || ""
    end

    # Digest of the originating arguments, binding a sealed state to retries of
    # the same call with the same inputs. Keys are stringified and sorted recursively
    # so symbol/string parses of identical JSON digest identically.
    def mrtr_arguments_digest(params)
      arguments = params.is_a?(Hash) ? params[:arguments] || params["arguments"] : nil
      OpenSSL::Digest::SHA256.hexdigest(canonical_json(arguments || {}))
    end

    def canonical_json(value)
      case value
      when Hash
        pairs = value.map { |key, nested| [key.to_s, nested] }.sort_by(&:first)
        "{#{pairs.map { |key, nested| "#{key.to_json}:#{canonical_json(nested)}" }.join(",")}}"
      when Array
        "[#{value.map { |element| canonical_json(element) }.join(",")}]"
      else
        value.to_json
      end
    end

    # Extracts the SEP-2322 retry fields a client sends when re-issuing a request:
    # `inputResponses` (answers keyed like the earlier `inputRequests`) and the echoed opaque `requestState`.
    # They are params-top-level siblings of `name`/`arguments`/ `uri`, not `_meta` entries.
    def mrtr_retry_fields(params)
      return { input_responses: nil, request_state: nil } unless params.is_a?(Hash)

      {
        input_responses: params[:inputResponses] || params["inputResponses"],
        request_state: params[:requestState] || params["requestState"],
      }
    end

    def handle_cancelled_notification(params, session: nil)
      return unless session
      return unless params.is_a?(Hash)

      request_id = params[:requestId] || params["requestId"]
      return if request_id.nil?

      reason = params[:reason] || params["reason"]
      session.cancel_incoming(request_id: request_id, reason: reason)
    end

    def default_capabilities
      {
        tools: { listChanged: true },
        prompts: { listChanged: true },
        resources: { listChanged: true },
        logging: {},
      }
    end

    def server_info
      {
        description: description,
        icons: icons&.then { |icons| icons.empty? ? nil : icons.map(&:to_h) },
        name: name,
        title: title,
        version: version,
        websiteUrl: website_url,
      }.compact
    end

    def init(params, session: nil)
      validate_initialize_params!(params)

      # MCP spec: the initialization phase MUST be the first interaction between client and server.
      # Reject duplicate `initialize` on an already-initialized session so the negotiated
      # client identity and capabilities cannot be silently overwritten.
      if session&.initialized?
        raise RequestHandlerError.new("Invalid Request: Server already initialized", params, error_type: :invalid_request)
      end

      if session
        session.store_client_info(client: params[:clientInfo], capabilities: params[:capabilities])
      else
        @client = params[:clientInfo]
        @client_capabilities = params[:capabilities]
      end
      protocol_version = params[:protocolVersion]

      # Per the SEP-2575 era model, `initialize` negotiates legacy protocol versions only: a modern version is
      # defined by carrying its own version on every request in `_meta`, with no handshake,
      # so asking `initialize` for one (or for a version this server does not know) is answered with
      # a counter-offer instead of an echo, matching the TypeScript and Python SDKs. Modern versions
      # stay reachable through `server/discover` and the per-request envelope. The counter-offer is
      # a configured `protocol_version` pin when one is set (`Configuration` only accepts handshake versions there),
      # and the latest handshake version otherwise.
      negotiated_version = if Configuration.handshake_protocol_version?(protocol_version)
        protocol_version
      elsif configuration.protocol_version?
        configuration.protocol_version
      else
        Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION
      end

      info = server_info.reject do |property|
        negotiated_version <= "2025-06-18" && UNSUPPORTED_PROPERTIES_UNTIL_2025_06_18.include?(property) ||
          negotiated_version <= "2025-03-26" && UNSUPPORTED_PROPERTIES_UNTIL_2025_03_26.include?(property)
      end

      response_instructions = instructions

      if negotiated_version == "2024-11-05"
        response_instructions = nil
      end

      if session
        session.mark_initialized!(protocol_version: negotiated_version)
      else
        @client_protocol_version = negotiated_version
      end

      {
        protocolVersion: negotiated_version,
        capabilities: handshake_capabilities,
        serverInfo: info,
        instructions: response_instructions,
      }.compact
    end

    def validate_resource_read_params!(params)
      unless params.is_a?(Hash) && params[:uri].is_a?(String)
        raise RequestHandlerError.new("Missing or invalid uri", params, error_type: :invalid_params)
      end
    end

    def validate_resource_subscription_params!(params)
      unless params.is_a?(Hash) && params[:uri].is_a?(String)
        raise RequestHandlerError.new("Missing or invalid uri", params, error_type: :invalid_params)
      end
    end

    # The `resources/subscribe` and `resources/unsubscribe` result is an empty object except for the optional `_meta`
    # every result may carry: the TypeScript SDK validates it against `EmptyResultSchema.strict()`,
    # which rejects any other member, so only `_meta` is passed through from the handler. A handler that returns
    # anything else keeps the empty `{}` result it had before, so returning a subscription identifier or
    # other advisory data means nesting it under `_meta`.
    def subscription_result(handler_result)
      return {} unless handler_result.is_a?(Hash)

      meta = handler_result[:_meta] || handler_result["_meta"]
      meta.is_a?(Hash) ? { _meta: meta } : {}
    end

    # `tools/call`, `prompts/get` and `logging/setLevel` read named members of `params`. JSON-RPC also allows
    # an array there, and a request may leave `params` out, so neither is refused before it gets here;
    # without this check the first read raised and the client was answered Internal error for its own mistake.
    def validate_object_params!(params)
      return if params.is_a?(Hash)

      raise RequestHandlerError.new("Invalid params", params, error_type: :invalid_params)
    end

    def validate_initialize_params!(params)
      unless params.is_a?(Hash)
        raise RequestHandlerError.new("Invalid params", params, error_type: :invalid_params)
      end

      unless params[:protocolVersion].is_a?(String)
        raise RequestHandlerError.new("Missing or invalid protocolVersion", params, error_type: :invalid_params)
      end

      unless params[:capabilities].is_a?(Hash)
        raise RequestHandlerError.new("Missing or invalid capabilities", params, error_type: :invalid_params)
      end

      client_info = params[:clientInfo]
      if !client_info.is_a?(Hash) || client_info[:name].nil? || client_info[:version].nil?
        raise RequestHandlerError.new("Missing or invalid clientInfo", params, error_type: :invalid_params)
      end
    end

    # Handles `server/discover` (MCP 2026-07-28, SEP-2575): sessionless capability discovery.
    # Unlike `init`, this is state-free and idempotent: it stores no client info, does not mark
    # the session initialized, and responds regardless of capability declarations or initialization state,
    # so clients can probe a server before (or instead of) `initialize`.
    #
    # `supportedVersions` advertises modern versions only, matching the TypeScript and Python SDKs:
    # legacy versions are negotiated via `initialize`, not selected from discovery. The `ttlMs`/`cacheScope`
    # cache hints are REQUIRED on `DiscoverResult` (unlike the opt-in SEP-2549 hints on list/read results),
    # so the spec defaults (`0` = immediately stale, `"private"` = per-authorization-context caching only)
    # fill in when the server was not configured with `ttl_ms`/`cache_scope`. The server identity rides
    # in the result `_meta` as the optional `io.modelcontextprotocol/serverInfo` stamp per the finalized
    # spec (PR #3002), unfiltered because discovery happens before version negotiation.
    # https://github.com/modelcontextprotocol/modelcontextprotocol/pull/2575
    def discover(_request)
      {
        supportedVersions: Configuration::SUPPORTED_MODERN_PROTOCOL_VERSIONS,
        capabilities: discover_capabilities,
        instructions: instructions,
        _meta: { RequestEnvelope::SERVER_INFO_META_KEY => server_info },
      }.compact.merge(
        ttlMs: ttl_ms || 0,
        cacheScope: cache_scope || "private",
        # `server/discover` is exempt from the `_meta` envelope, so the central modern-result stamping does not see it;
        # `DiscoverResult` is still a 2026-07-28 result and carries the REQUIRED `resultType` directly.
        resultType: ResultType::COMPLETE,
      )
    end

    # Capabilities as advertised by `server/discover`. In the modern lifecycle, `listChanged` and `subscribe` flags
    # promise delivery over `subscriptions/listen` streams, so they are stripped when the transport does not serve that RPC
    # (e.g. stdio), matching the Python SDK's era-aware capability derivation.
    def discover_capabilities
      advertised = effective_capabilities
      return advertised if @transport.respond_to?(:serves_subscriptions_listen?) && @transport.serves_subscriptions_listen?

      without_notification_flags(advertised)
    end

    # Capabilities as advertised by `initialize`. A transport that delivers no notifications to its sessions
    # (stateless Streamable HTTP) cannot keep the promise the `listChanged` and `subscribe` flags make, so they are
    # left out, as `server/discover` leaves them out when `subscriptions/listen` is not served.
    def handshake_capabilities
      # The Events extension needs the 2026-07-28 lifecycle, so the server's own is not offered to a client that
      # initializes.
      advertised = @event_types.nil? ? effective_capabilities : without_events_extension(effective_capabilities)
      return advertised unless @transport.respond_to?(:delivers_notifications?) && !@transport.delivers_notifications?

      without_notification_flags(advertised)
    end

    def without_notification_flags(capabilities)
      capabilities.each_with_object({}) do |(name, value), stripped|
        stripped[name] = if value.is_a?(Hash)
          value.reject { |flag, _| ["listChanged", "subscribe"].include?(flag.to_s) }
        else
          value
        end
      end
    end

    def configure_logging_level(request, session: nil)
      if capability_member(capabilities, :logging).nil?
        raise RequestHandlerError.new("Server does not support logging", request, error_type: :internal_error)
      end

      level = request[:level]
      unless level.is_a?(String)
        raise RequestHandlerError.new("Missing or invalid level", request, error_type: :invalid_params)
      end

      logging_message_notification = LoggingMessageNotification.new(level: level)
      unless logging_message_notification.valid_level?
        raise RequestHandlerError.new("Invalid log level #{level}", request, error_type: :invalid_params)
      end

      if session
        session.configure_logging(logging_message_notification)
      else
        @logging_message_notification = logging_message_notification
      end

      {}
    end

    def list_tools(request, server_context: nil)
      tools = if @tools_list_handler
        invoke_tools_list_handler(request, server_context)
      else
        @tools.values
      end

      page = paginate(tools, cursor: cursor_from(request), page_size: @page_size, request: request, &:to_h)

      apply_handler_cache_metadata({ tools: page[:items], nextCursor: page[:next_cursor] }.compact, @tools_list_handler)
    end

    # Calls the `tools_list_handler` block, forwarding `server_context:` only when the block opts in
    # by declaring the keyword (the same rule `dispatch_optional_context_handler` applies).
    def invoke_tools_list_handler(request, server_context)
      if handler_declares_server_context?(@tools_list_handler)
        @tools_list_handler.call(request, server_context: server_context)
      else
        @tools_list_handler.call(request)
      end
    end

    def resolve_tool(request, session:, related_request_id:, cancellation:, envelope:, auth_info:)
      return tools[request[:name]] unless @tools_list_handler

      server_context = if handler_declares_server_context?(@tools_list_handler)
        build_server_context(
          request: request,
          session: session,
          related_request_id: related_request_id,
          cancellation: cancellation,
          envelope: envelope,
          auth_info: auth_info,
        )
      end

      invoke_tools_list_handler(request, server_context).find { |tool| tool.name_value == request[:name] }
    end

    def call_tool(request, instrumentation_data:, session: nil, related_request_id: nil, cancellation: nil, envelope: nil, auth_info: nil, tool_call_check: nil)
      tool_name = request[:name]
      unless tool_name.is_a?(String)
        instrumentation_data.merge!(error: :invalid_params)

        raise RequestHandlerError.new("Missing or invalid name", request, error_type: :invalid_params)
      end

      tool = resolve_tool(request, session: session, related_request_id: related_request_id, cancellation: cancellation, envelope: envelope, auth_info: auth_info)
      unless tool
        instrumentation_data.merge!(tool_name: tool_name, error: :tool_not_found)

        raise RequestHandlerError.new("Tool not found: #{tool_name}", request, error_type: :invalid_params)
      end

      # The transport's check runs here, on the tool this very call resolved to, rather than on a lookup of its own:
      # with a `tools_list_handler`, a second resolution could see another context and answer for a schema the caller
      # was not served, or for a tool the caller cannot see. It comes after the lookup, so a tool that is not found
      # answers the same whatever the request carries, and before the arguments are examined or the tool runs.
      if tool_call_check && (mismatch = tool_call_check.call(tool, request))
        instrumentation_data.merge!(tool_name: tool_name)

        raise RequestHandlerError.new(
          "Header mismatch: #{mismatch}",
          request,
          error_type: :invalid_request,
          error_code: ErrorCodes::HEADER_MISMATCH,
        )
      end

      arguments = request[:arguments]
      unless arguments.nil? || arguments.is_a?(Hash)
        instrumentation_data.merge!(tool_name: tool_name, error: :invalid_params)

        raise RequestHandlerError.new("Invalid arguments: expected an object", request, error_type: :invalid_params)
      end

      arguments ||= {}

      instrumentation_data.merge!(tool_name: tool_name, tool_arguments: arguments)

      max_elements = configuration.max_tool_call_argument_elements
      if max_elements && JsonElements.exceed?(arguments, max_elements)
        instrumentation_data.merge!(error: :too_many_argument_elements)

        return error_tool_response("Invalid arguments: the arguments contain more than the maximum of #{max_elements} elements")
      end

      if tool.input_schema&.missing_required_arguments?(arguments)
        instrumentation_data.merge!(error: :missing_required_arguments)

        missing = tool.input_schema.missing_required_arguments(arguments).join(", ")
        return error_tool_response("Missing required arguments: #{missing}")
      end

      if configuration.validate_tool_call_arguments && tool.input_schema
        begin
          tool.input_schema.validate_arguments(arguments)
        rescue Tool::InputSchema::ValidationError => e
          instrumentation_data.merge!(error: :invalid_schema)

          return error_tool_response(e.message)
        end
      end

      # The augmentation decision runs after validation so requests that would fail synchronously keep failing synchronously;
      # SEP-2663 leaves creating a task at the server's discretion per request.
      task_result = maybe_call_tool_as_task(tool, request, instrumentation_data: instrumentation_data, envelope: envelope, auth_info: auth_info)
      return task_result if task_result

      progress_token = request.dig(:_meta, :progressToken) if request[:_meta].is_a?(Hash)

      response = call_tool_with_args(
        tool,
        arguments,
        server_context_with_meta(request, auth_info: auth_info),
        progress_token: progress_token,
        session: session,
        related_request_id: related_request_id,
        cancellation: cancellation,
        envelope: envelope,
        auth_info: auth_info,
        retry_fields: mrtr_retry_fields(request),
      )
      # An SEP-2322 `input_required` result is not a tool result: output schema
      # validation would run against a `nil` `structuredContent` and the structured
      # content fallback does not apply. The dispatch lambda serializes it.
      return response if response.is_a?(InputRequiredResult)

      result = response.to_h
      # Before SEP-2106, the structuredContent field could only contain an object.
      if envelope.nil? && result.key?(:structuredContent) && result[:structuredContent].nil?
        result = result.reject { |key, _| key == :structuredContent }
      end
      validate_tool_call_result!(tool, result)
      serialize_structured_content_fallback(
        result,
        content_provided: response.respond_to?(:content_provided?) && response.content_provided?,
      )
    rescue RequestHandlerError, CancelledError, OAuth::InsufficientScopeError
      # CancelledError is intentionally not wrapped so `handle_request` can turn it into
      # `JsonRpcHandler::NO_RESPONSE` per the MCP cancellation spec, and
      # `OAuth::InsufficientScopeError` so `require_scopes!` failures keep their
      # scope-naming message instead of the generic internal-error shape.
      raise
    rescue *TaskManager::WORK_ERRORS => e
      # `e.message` is deliberately not included: it can carry internals (class, method
      # and host names) that must not reach untrusted clients (CWE-209). The original
      # exception still reaches `configuration.exception_reporter` via `original_error`.
      raise RequestHandlerError.new(
        "Internal error calling tool #{tool_name}",
        request,
        error_type: :internal_error,
        original_error: e,
      )
    end

    # Decides whether the current `tools/call` becomes a task (SEP-2663). Creation requires all of: the feature enabled,
    # the `task_augmentation` predicate electing this request, and the client declaring the tasks extension
    # in its per-request capabilities. A `:required` election against a non-declaring client is rejected with `-32021`
    # because the server cannot serve the request without returning `CreateTaskResult`; any other election falls back to
    # the synchronous path, since a server MUST NOT return `CreateTaskResult` to a client that did not declare the extension.
    def maybe_call_tool_as_task(tool, request, instrumentation_data:, envelope:, auth_info: nil)
      return unless @task_manager

      election = @task_augmentation.call(request)
      return unless election

      unless envelope && Tasks.declared_by_client?(envelope.client_capabilities)
        if election == :required
          raise MissingRequiredClientCapabilityError.new(Tasks.required_capabilities, request)
        end

        return
      end

      # Creating a task is at the server's discretion, so a request that cannot get one is served synchronously
      # when it does not need one, and refused when it does. That is the case for a token that names neither
      # a subject nor a client, whose task could not be told apart from the task of any other such token,
      # while the store is full, and while the record of a new task cannot be written to the task store.
      if unidentified?(auth_info)
        refusal = "A task needs a token that names a subject or a client"
      else
        begin
          task = @task_manager.create_task(method: Methods::TOOLS_CALL, owner: task_owner(auth_info)) do |created_task|
            execute_tool_call_task(tool, request, task: created_task, envelope: envelope, auth_info: auth_info)
          end
        rescue TaskManager::CapacityExceeded, TaskManager::NotShared
          refusal = "The server cannot accept another task at the moment"
        end
      end

      if refusal
        return unless election == :required

        raise RequestHandlerError.new(
          refusal,
          request,
          error_type: :internal_error,
          error_code: JsonRpcHandler::ErrorCode::INTERNAL_ERROR,
        )
      end

      instrumentation_data.merge!(task_id: task.task_id)
      task.to_create_result_hash
    end

    def forward_task_request(event)
      @transport.respond_to?(:forward_task_request) && @transport.forward_task_request(event)
    end

    # The principal a task belongs to: the issuer, subject and client of the token that authenticated the request,
    # the same three members a Streamable HTTP session is bound to. `nil` for a request that carried no token.
    # A token that names neither a subject nor a client owns nothing: the value returned for it equals no owner,
    # not even that of another such token, so no task is found for it.
    def task_owner(auth_info)
      return unless auth_info
      return Object.new.freeze if unidentified?(auth_info)

      [auth_info.issuer, auth_info.subject, auth_info.client_id].freeze
    end

    def unidentified?(auth_info)
      return false if auth_info.nil?

      [auth_info.subject, auth_info.client_id].all? { |member| member.nil? || member.to_s.empty? }
    end

    # A task-serving server MUST declare the tasks extension (SEP-2663), so enabling the feature declares it through
    # the SEP-2133 `extensions` capability member, in the capabilities given at construction and in any assigned later.
    def with_tasks_extension(capabilities)
      return capabilities unless @task_manager

      # One `extensions` key, so a String-keyed declaration is kept and does not serialize next to the Symbol one.
      extensions = declared_extensions(capabilities).merge(Tasks::EXTENSION_ID => {})
      capabilities.reject { |key, _| key == "extensions" }.merge(extensions: extensions)
    end

    # The background half of a task-augmented `tools/call`, run on the task executor. `session` is `nil` on purpose:
    # `notifications/progress` and `notifications/message` are not supported on tasks (SEP-2663),
    # and the per-request delivery stream is gone once `CreateTaskResult` returns.
    # The task reaches handlers through `server_context.task` for status messages and cooperative cancellation.
    #
    # A handler returning an SEP-2322 `InputRequiredResult` parks the task in `input_required` instead of
    # surfacing `resultType: "input_required"`: per SEP-2663, in-task input flows through `tasks/get` (`inputRequests`)
    # and `tasks/update` (`inputResponses`), not through retries of the original method. When every outstanding request is answered,
    # this work re-runs deterministically with `server_context.input_responses` populated from the accumulated answers,
    # the same replay contract as synchronous MRTR.
    def execute_tool_call_task(tool, request, task:, envelope:, auth_info: nil)
      # The work may start well after the request that created the task was authenticated: it waits its turn on the executor,
      # and it runs again each time `tasks/update` completes a set of answers.
      if auth_info.respond_to?(:expired?) && auth_info.expired?
        raise RequestHandlerError.new(
          "The authorization the task was created with has expired",
          request,
          error_type: :invalid_request,
        )
      end

      arguments = request[:arguments] || {}
      retry_fields = task_retry_fields(request, task)

      response = call_tool_with_args(
        tool,
        arguments,
        server_context_with_meta(request, auth_info: auth_info),
        envelope: envelope,
        auth_info: auth_info,
        retry_fields: retry_fields,
        task: task,
      )

      if response.is_a?(InputRequiredResult)
        input_requests = response.to_h[:inputRequests]
        if input_requests.nil? || input_requests.empty?
          # The `requestState`-only load-shedding form asks the client to retry the original method,
          # which SEP-2663 replaced with `tasks/update` inside tasks; a task with nothing outstanding could never resume.
          raise RequestHandlerError.new(
            "requestState-only input_required results are not supported inside tasks",
            request,
            error_type: :internal_error,
          )
        end

        # SEP-2575 still applies inside tasks: the server must not embed requests for capabilities the client did not declare
        # on the originating request. The failure surfaces as a failed task carrying the `-32021` error.
        missing = response.missing_client_capabilities(envelope.client_capabilities)
        raise MissingRequiredClientCapabilityError.new(missing, request) unless missing.empty?

        task.await_input!(input_requests, response.request_state)
        return TaskManager::AWAITING_INPUT
      end

      result = response.to_h
      validate_tool_call_result!(tool, result)
      serialize_structured_content_fallback(
        result,
        content_provided: response.respond_to?(:content_provided?) && response.content_provided?,
      )
    rescue RequestHandlerError, CancelledError
      raise
    rescue OAuth::InsufficientScopeError => e
      raise RequestHandlerError.new(e.message, request, error_type: :invalid_request, original_error: e)
    rescue *TaskManager::WORK_ERRORS => e
      # The same conversion a synchronous `tools/call` applies: the task fails with a message that names the tool
      # and nothing else, and the exception itself goes to the exception reporter.
      raise RequestHandlerError.new(
        "Internal error calling tool #{tool.name_value}",
        request,
        error_type: :internal_error,
        original_error: e,
      )
    end

    # What a run of a task's work reads back as the retry of a multi round-trip request. The first run reads
    # what the original request carried. A run after `tasks/update` reads the answers of the original request
    # together with those delivered since, and the `requestState` of the handler's latest `input_required` result,
    # which never left the server; a latest result without one leaves none, as a retry would.
    def task_retry_fields(request, task)
      retry_fields = mrtr_retry_fields(request)
      answers = task.input_responses_snapshot
      return retry_fields unless answers

      initial = retry_fields[:input_responses]
      retry_fields[:input_responses] = initial.is_a?(Hash) ? initial.transform_keys(&:to_s).merge(answers) : answers
      retry_fields[:request_state] = task.request_state
      retry_fields
    end

    # `tasks/get` (SEP-2663): returns the `DetailedTask` for the current status, inlining `result` (completed) or `error` (failed).
    def get_task(request, instrumentation_data: {}, envelope: nil, auth_info: nil)
      ensure_tasks_request!(request, envelope: envelope)

      task = @task_manager.get_task(task_id: required_task_id!(request), owner: task_owner(auth_info))
      instrumentation_data.merge!(task_id: task.task_id)

      { resultType: ResultType::COMPLETE }.merge(task.to_detailed_hash)
    rescue TaskManager::Error => e
      raise task_params_error(e, request)
    end

    # `tasks/update` (SEP-2663): delivers `inputResponses` for the outstanding `inputRequests` of an `input_required` task.
    # The acknowledgement is empty and eventually consistent; responses for keys that are not currently outstanding are ignored,
    # and a partial set keeps the task parked.
    def update_task(request, instrumentation_data: {}, envelope: nil, auth_info: nil)
      ensure_tasks_request!(request, envelope: envelope)

      input_responses = request.is_a?(Hash) ? request[:inputResponses] || request["inputResponses"] : nil
      unless input_responses.is_a?(Hash)
        raise RequestHandlerError.new(
          "inputResponses must be an object",
          request,
          error_type: :invalid_params,
          error_code: JsonRpcHandler::ErrorCode::INVALID_PARAMS,
        )
      end

      task = @task_manager.update_task(
        task_id: required_task_id!(request),
        input_responses: input_responses,
        owner: task_owner(auth_info),
      )
      instrumentation_data.merge!(task_id: task.task_id)

      { resultType: ResultType::COMPLETE }
    rescue TaskManager::RunsElsewhere => e
      # The task exists and the answers may be fine, so this is not the `-32602` of a wrong request:
      # the request reached a process that cannot deliver it.
      raise RequestHandlerError.new(e.message, request, error_type: :internal_error, original_error: e)
    rescue TaskManager::Error => e
      raise task_params_error(e, request)
    end

    # What a client can cause at will with a task method, and says nothing about the server.
    def unreported_task_error?(error)
      error.is_a?(TaskManager::TaskNotFound) || error.is_a?(TaskManager::RunsElsewhere)
    end

    # `tasks/cancel` (SEP-2663): cooperative and eventually consistent, so the acknowledgement is empty and cancelling
    # an already-terminal task is not an error.
    def cancel_task(request, instrumentation_data: {}, envelope: nil, auth_info: nil)
      ensure_tasks_request!(request, envelope: envelope)

      task = @task_manager.cancel_task(task_id: required_task_id!(request), owner: task_owner(auth_info))
      instrumentation_data.merge!(task_id: task.task_id, cancelled: true)

      { resultType: ResultType::COMPLETE }
    rescue TaskManager::Error => e
      raise task_params_error(e, request)
    end

    # The tasks methods exist only on the modern (2026-07-28) wire: a legacy request gets `-32601` as if the method were unknown,
    # matching the Python SDK's version-scoped registration, and a modern request must declare the tasks extension in
    # its per-request capabilities (`-32021` otherwise).
    def ensure_tasks_request!(request, envelope:)
      if envelope.nil?
        raise RequestHandlerError.new(
          "Method not found: the tasks extension requires the 2026-07-28 lifecycle",
          request,
          error_type: :method_not_found,
          error_code: JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND,
        )
      end

      return if Tasks.declared_by_client?(envelope.client_capabilities)

      raise MissingRequiredClientCapabilityError.new(Tasks.required_capabilities, request)
    end

    def required_task_id!(request)
      task_id = request.is_a?(Hash) ? request[:taskId] || request["taskId"] : nil
      unless task_id.is_a?(String)
        raise RequestHandlerError.new(
          "taskId must be a string",
          request,
          error_type: :invalid_params,
          error_code: JsonRpcHandler::ErrorCode::INVALID_PARAMS,
        )
      end

      task_id
    end

    # Maps store-level task errors to `-32602` while keeping the descriptive message (the same pattern as `ResourceNotFoundError`).
    def task_params_error(error, request)
      RequestHandlerError.new(
        error.message,
        request,
        error_type: :invalid_params,
        error_code: JsonRpcHandler::ErrorCode::INVALID_PARAMS,
        original_error: error,
      )
    end

    def list_prompts(request)
      page = paginate(@prompts.values, cursor: cursor_from(request), page_size: @page_size, request: request, &:to_h)

      apply_cache_metadata({ prompts: page[:items], nextCursor: page[:next_cursor] }.compact)
    end

    def get_prompt(request, instrumentation_data:, session: nil, related_request_id: nil, cancellation: nil, envelope: nil, auth_info: nil)
      prompt_name = request[:name]
      unless prompt_name.is_a?(String)
        instrumentation_data.merge!(error: :invalid_params)

        raise RequestHandlerError.new("Missing or invalid name", request, error_type: :invalid_params)
      end

      prompt = @prompts[prompt_name]
      unless prompt
        instrumentation_data.merge!(error: :prompt_not_found)
        # The explicit `error_code` maps an unknown prompt to Invalid Params (-32602) rather than
        # the default Internal Error (-32603), matching the `tools/call`, `resources/read`, and
        # `completion/complete` siblings for the same not-found condition, while `error_type:
        # :prompt_not_found` keeps the descriptive message and instrumentation label.
        raise RequestHandlerError.new(
          "Prompt not found #{prompt_name}",
          request,
          error_type: :prompt_not_found,
          error_code: JsonRpcHandler::ErrorCode::INVALID_PARAMS,
        )
      end

      instrumentation_data.merge!(prompt_name: prompt_name)

      prompt_args = request[:arguments]
      unless prompt_args.nil? || prompt_args.is_a?(Hash)
        instrumentation_data.merge!(error: :invalid_params)

        raise RequestHandlerError.new("Invalid arguments: expected an object", request, error_type: :invalid_params)
      end

      prompt_args = (prompt_args || {}).transform_keys do |key|
        key.is_a?(String) && key.valid_encoding? ? key.to_sym : key
      end

      prompt.validate_arguments!(prompt_args)

      server_context = build_server_context(
        request: request,
        session: session,
        related_request_id: related_request_id,
        cancellation: cancellation,
        envelope: envelope,
        auth_info: auth_info,
      )

      call_prompt_template_with_args(prompt, prompt_args, server_context)
    end

    def list_resources(request, server_context: nil)
      resources = if @resources_list_handler
        invoke_resources_list_handler(request, server_context)
      else
        @resources + skill_manifest_resources
      end

      page = paginate(resources, cursor: cursor_from(request), page_size: @page_size, request: request, &:to_h)

      apply_handler_cache_metadata({ resources: page[:items], nextCursor: page[:next_cursor] }.compact, @resources_list_handler)
    end

    # The `SKILL.md` of every registered skill as a resource entry, with `name` and `description` taken from
    # the frontmatter and `text/markdown`, as the Skills extension asks of a `SKILL.md` resource; a resource
    # the application registered at that URI takes its place.
    def skill_manifest_resources
      return [] if @skills.nil? || @skills.empty?

      @skills.reject { |skill| @resource_index.key?(skill.uri) }.map do |skill|
        Resource.new(uri: skill.uri, name: skill.name, description: skill.frontmatter["description"], mime_type: "text/markdown")
      end
    end

    # Calls the `resources_list_handler` block, forwarding `server_context:` only when the block opts in
    # by declaring the keyword (the same rule `dispatch_optional_context_handler` applies).
    def invoke_resources_list_handler(request, server_context)
      if handler_declares_server_context?(@resources_list_handler)
        @resources_list_handler.call(request, server_context: server_context)
      else
        @resources_list_handler.call(request)
      end
    end

    # `skills/list` (SEP-2640): the registry, or the `list` handler's collection, paginated like `resources/list`.
    def list_skills(request, server_context: nil)
      skills = if @skills_list_handler
        result = invoke_skills_handler(@skills_list_handler, request, server_context)
        problem = skills_problem(result)
        raise invalid_skills_result(request, problem) if problem

        result
      else
        @skills
      end

      page = paginate(skills, cursor: cursor_from(request), page_size: @page_size, request: request, &:to_h)

      apply_handler_cache_metadata({ skills: page[:items], nextCursor: page[:next_cursor] }.compact, @skills_list_handler)
    end

    # `skills/get` (SEP-2640): answers for every skill the server serves, listed or not. The URI shape is checked
    # before any handler runs; a `get` handler's result must be the skill for exactly that URI.
    def get_skill(request, server_context: nil)
      # Absent, null, or Array params reach here through the generic JSON-RPC validation.
      uri = request.is_a?(Hash) ? request[:uri] : nil
      unless Skill::Uri.manifest_uri?(uri)
        raise RequestHandlerError.new(
          "Invalid params: uri is not a skill SKILL.md URI",
          request,
          error_type: :invalid_params,
          error_code: JsonRpcHandler::ErrorCode::INVALID_PARAMS,
          error_data: refused_uri_data(uri),
        )
      end

      skill = if @skills_get_handler
        result = invoke_skills_handler(@skills_get_handler, request, server_context)
        unless result.nil?
          raise invalid_skills_result(request, "skills/get returned #{result.class}") unless result.is_a?(Skill)
          raise invalid_skills_result(request, "skills/get returned #{result.uri.dump} for #{uri.dump}") unless result.uri == uri

          problem = skills_problem([result])
          raise invalid_skills_result(request, problem) if problem
        end
        result
      else
        @skills_index[uri]
      end

      if skill.nil?
        raise RequestHandlerError.new(
          "Skill not found: #{uri.dump}",
          request,
          error_type: :invalid_params,
          error_code: JsonRpcHandler::ErrorCode::INVALID_PARAMS,
          error_data: refused_uri_data(uri),
        )
      end

      apply_handler_cache_metadata({ skill: skill.to_h }, @skills_get_handler)
    end

    def invoke_skills_handler(handler, request, server_context)
      if handler_declares_server_context?(handler)
        handler.call(request, server_context: server_context)
      else
        handler.call(request)
      end
    end

    # The wire sees one fixed message; what was wrong goes to the exception reporter only.
    def invalid_skills_result(request, problem)
      RequestHandlerError.new(
        "Skills handler returned an invalid result",
        request,
        error_type: :internal_error,
        error_code: JsonRpcHandler::ErrorCode::INTERNAL_ERROR,
        original_error: StandardError.new(problem),
      )
    end

    # Describes the first problem in a set of skills served together, or returns nil: every element
    # an `MCP::Skill` and URIs unique. A skill may list any file under its own root, a nested skill's files
    # included, because the specification wants the enclosing manifest complete.
    def skills_problem(skills)
      unless skills.is_a?(Array) && skills.all? { |skill| skill.is_a?(Skill) }
        return "skills must be an Array of MCP::Skill (got #{skills.class})"
      end

      registered = {}
      skills.each do |skill|
        return "skill #{skill.uri} is listed twice" if registered.key?(skill.uri)

        registered[skill.uri] = true
      end

      nil
    end

    def normalize_skills!(skills)
      problem = skills_problem(skills)
      raise ArgumentError, "skills: #{problem}." if problem

      skills.dup.freeze
    end

    def register_skills_handlers!
      return if @skills_methods_registered

      [Methods::SKILLS_LIST, Methods::SKILLS_GET].each do |method_name|
        raise MethodAlreadyDefinedError, method_name if @handlers.key?(method_name)
      end
      @handlers[Methods::SKILLS_LIST] = method(:list_skills)
      @handlers[Methods::SKILLS_GET] = method(:get_skill)
      # Request methods of the extension, so like the protocol's own they are not run without an id; added here
      # rather than at construction because `skills_handlers` registers them later.
      @protocol_request_methods = (@protocol_request_methods + [Methods::SKILLS_LIST, Methods::SKILLS_GET]).freeze
      @skills_methods_registered = true
    end

    def register_events_handlers!
      return if @events_methods_registered

      [Methods::EVENTS_LIST, Methods::EVENTS_POLL].each do |method_name|
        raise MethodAlreadyDefinedError, method_name if @handlers.key?(method_name)
      end

      # Dispatched by name in `handle_request`, which hands them the request envelope; the entries make the methods
      # exist, and requests of theirs need an id as the protocol's own do.
      @handlers[Methods::EVENTS_LIST] = method(:list_events)
      @handlers[Methods::EVENTS_POLL] = method(:poll_events)
      @protocol_request_methods = (@protocol_request_methods + [Methods::EVENTS_LIST, Methods::EVENTS_POLL]).freeze
      @event_types = {}
      @events_methods_registered = true
    end

    # The event type is examined before the extension's methods are registered, so one that is refused does not
    # leave a server that served no events offering the extension.
    def register_event_type!(event_type)
      unless event_type.is_a?(Class) && event_type <= EventType
        raise ArgumentError, "An event type must be an MCP::EventType class (got #{event_type.inspect})."
      end

      name = event_type.name_value
      raise ArgumentError, "An event type must have a name." unless name.is_a?(String) && !name.empty?

      if event_type.method(:check).owner.equal?(EventType.singleton_class)
        raise ArgumentError, "Event type #{name} must implement check."
      end
      unless event_type.method(:check).parameters.any? { |type, keyword| type == :keyrest || ((type == :key || type == :keyreq) && keyword == :max_events) }
        raise ArgumentError, "The check of event type #{name} must take max_events: (or **options): a poll may ask for fewer events than are waiting."
      end
      raise ArgumentError, "Event type #{name} must have a description." unless event_type.description_value.is_a?(String)

      unless event_type.title_value.nil? || event_type.title_value.is_a?(String)
        raise ArgumentError, "The title of event type #{name} must be a String."
      end
      if event_type.method(:authorize).owner.equal?(EventType.singleton_class)
        raise ArgumentError, "Event type #{name} must implement authorize."
      end
      raise ArgumentError, "Event type #{name} is already defined." if @event_types&.key?(name)

      register_events_handlers!
      @event_types[name] = event_type
    end

    # The extension builds on the per-request envelope of the 2026-07-28 lifecycle, so on a connection that
    # initialized, where it is not advertised either, its methods do not exist.
    def ensure_events_lifecycle!(request, envelope)
      return if envelope

      raise RequestHandlerError.new(
        "Method not found: the Events extension needs the 2026-07-28 lifecycle",
        request,
        error_type: :method_not_found,
        error_code: JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND,
      )
    end

    def list_events(request, envelope: nil)
      ensure_events_lifecycle!(request, envelope)

      page = paginate(@event_types.values, cursor: cursor_from(request), page_size: @page_size, request: request, &:to_h)

      { events: page[:items], nextCursor: page[:next_cursor] }.compact
    end

    # `events/poll` (SEP-3415): one read of one subscription, which the request describes in full (name, arguments,
    # cursor), so the server keeps nothing between polls.
    def poll_events(request, session: nil, related_request_id: nil, cancellation: nil, envelope: nil, auth_info: nil, tool_call_check: nil)
      ensure_events_lifecycle!(request, envelope)

      name = request[:name]
      raise events_invalid_params(request, "name must be a string") unless name.is_a?(String)

      event_type = @event_types[name]
      unless event_type
        raise events_error(request, "Event type not found: #{name.dump}", Events::ErrorCodes::NOT_FOUND, data: { kind: "event" })
      end

      # The transport's header check, on the event type the poll resolved to, as for a tool: after the lookup,
      # so an unknown name answers the same whatever the request carries, and before the arguments are examined.
      if tool_call_check && (mismatch = tool_call_check.call(event_type, request))
        raise RequestHandlerError.new(
          "Header mismatch: #{mismatch}",
          request,
          error_type: :invalid_request,
          error_code: ErrorCodes::HEADER_MISMATCH,
        )
      end

      arguments = request[:arguments]
      raise events_invalid_params(request, "arguments must be an object") unless arguments.nil? || arguments.is_a?(Hash)

      arguments ||= {}
      max_elements = configuration.max_tool_call_argument_elements
      if max_elements && JsonElements.exceed?(arguments, max_elements)
        raise events_invalid_params(request, "arguments contain more than the maximum of #{max_elements} elements")
      end

      begin
        event_type.input_schema_value.validate_arguments(arguments)
      rescue Tool::InputSchema::ValidationError => e
        raise events_invalid_params(request, e.message)
      end

      cursor = request[:cursor]
      unless cursor.nil? || (cursor.is_a?(String) && cursor.valid_encoding?)
        raise events_invalid_params(request, "cursor must be a string or null")
      end

      max_age_ms = request[:maxAgeMs]
      unless max_age_ms.nil? || (max_age_ms.is_a?(Integer) && max_age_ms >= 0)
        raise events_invalid_params(request, "maxAgeMs must be a non-negative integer")
      end
      max_age_ms = nil if max_age_ms && max_age_ms > Events::MAX_AGE_MS_CEILING

      requested = request[:maxEvents]
      raise events_invalid_params(request, "maxEvents must be a positive integer") unless requested.nil? || (requested.is_a?(Integer) && requested > 0)

      limit = event_type.max_events_value || Events::DEFAULT_MAX_EVENTS
      limit = requested if requested && requested < limit

      server_context = lambda do
        build_server_context(
          request: request,
          session: session,
          related_request_id: related_request_id,
          cancellation: cancellation,
          envelope: envelope,
          auth_info: auth_info,
        )
      end

      batch = begin
        # Poll has no subscribe step, so every poll is where the caller's permission for this event and these arguments
        # is checked.
        unless call_with_declared_keywords(event_type.method(:authorize), [arguments], server_context: server_context.call)
          raise Events::Error.forbidden("Not permitted to subscribe to #{name}")
        end

        call_with_declared_keywords(
          event_type.method(:check),
          [arguments, cursor],
          max_age_ms: max_age_ms,
          max_events: limit,
          server_context: server_context.call,
        )
      rescue Events::Error => e
        raise events_error(request, e.message, e.code, data: e.data)
      end

      events_poll_result(request, event_type, batch, cursor: cursor, limit: limit, max_age_ms: max_age_ms)
    end

    # What `check` returned is held to what the extension promises a client: a poll from now carries no events,
    # unless the event type has no position to resume from (a nil cursor in its batch) and so answers every poll
    # that way, and no poll carries more than its limit. Either is a defect of the event type, answered as
    # an internal error rather than passed on.
    def events_poll_result(request, event_type, batch, cursor:, limit:, max_age_ms: nil)
      name = event_type.name_value
      problem = if !batch.is_a?(Events::Batch)
        "returned #{batch.class} instead of an MCP::Events::Batch"
      elsif cursor.nil? && !batch.events.empty? && !batch.cursor.nil?
        "returned events for a poll from now (a nil cursor), which carries none"
      elsif batch.events.size > limit
        "returned #{batch.events.size} events for a limit of #{limit}"
      end
      if problem
        raise RequestHandlerError.new("Internal error handling events/poll", request, original_error: RuntimeError.new("#{name} check #{problem}"))
      end

      # `maxAgeMs` holds whether or not the event type applied it: an event older than the client asked for is
      # left out, and the batch then says that delivery started later than its cursor.
      events = batch.events
      # Without a position there is nothing a bound could move and nothing that could have been skipped.
      replayable = !batch.cursor.nil?
      if max_age_ms && replayable
        oldest = Time.now - (max_age_ms / 1000.0)
        events = events.reject { |event| event.time < oldest }
      end

      # An event that cannot be written as JSON would fail the whole answer, at every poll from this cursor.
      events = events.select { |event| event_writable?(event, name, request) }

      {
        events: events.map { |event| event.to_h(name) },
        cursor: batch.cursor,
        truncated: replayable && (batch.truncated || events.size < batch.events.size),
        hasMore: batch.has_more,
        nextPollMs: batch.next_poll_ms || event_type.next_poll_ms_value || Events::DEFAULT_NEXT_POLL_MS,
      }
    end

    def event_writable?(event, name, request)
      # Written where it stands in the answer, since how deep data may nest is counted from the top. The array is
      # the one that a batch of requests puts around its answers.
      answer = [{ result: { events: [event.to_h(name)] } }]
      JSON.generate(answer)
      answer.to_json
      true
    rescue *TaskManager::WORK_ERRORS => e
      report_exception(e, { request: request })
      false
    end

    # Calls an event type's `check` or `authorize` with the keywords it declares, so an implementation names only
    # the ones it uses.
    def call_with_declared_keywords(callable, positional, **keywords)
      parameters = callable.parameters
      accepted = if parameters.any? { |type, _| type == :keyrest }
        keywords
      else
        declared = parameters.select { |type, _| type == :key || type == :keyreq }.map(&:last)
        keywords.slice(*declared)
      end

      callable.call(*positional, **accepted)
    end

    def events_invalid_params(request, message)
      RequestHandlerError.new(message, request, error_type: :invalid_params, error_code: JsonRpcHandler::ErrorCode::INVALID_PARAMS)
    end

    # The extension's errors carry an object as `data`, so one without specifics carries an empty object rather than
    # the message a JSON-RPC error of the SDK falls back to.
    def events_error(request, message, code, data: nil)
      RequestHandlerError.new(message, request, error_type: :invalid_request, error_code: code, error_data: data || {})
    end

    # A file of a directory-backed skill is served ahead of any resource with the same URI, so registering such
    # a resource would be silently shadowed; it is refused before anything is committed.
    def ensure_no_skill_file_collision!(uris)
      uris.each do |uri|
        next unless @skill_files.key?(uri)

        raise ArgumentError, "Resource URI #{uri} is a file of a directory-backed skill and cannot be registered as a resource."
      end
    end

    def normalize_capabilities(value)
      case value
      when Capabilities then value.to_h
      when nil then default_capabilities
      when Hash then value
      else raise ArgumentError, "capabilities must be a Hash or an MCP::Server::Capabilities (got #{value.class})."
      end
    end

    # The capabilities a client sees in `initialize` and `server/discover`, and that dispatch gates on. The Skills
    # entry is computed from the configured state rather than read from the stored Hash, which the public reader
    # exposes for in-place mutation: when skills are configured the extension is advertised with `directoryRead`
    # removed (nothing serves it) and `resources` is ensured, when they are not it is absent. Only the nested
    # structures being modified are copied; the stored Hash is left as it is.
    def effective_capabilities
      # Without `events:` the declaration is the application's own, for an implementation it registered itself.
      return capabilities_with_skills_extension if @event_types.nil?

      advertised = without_events_extension(capabilities_with_skills_extension)

      # One `extensions` key, so a second spelling cannot serialize after it and undo the declaration.
      extensions = declared_extensions(advertised).merge(Events.capability)
      advertised.reject { |key, _| key.to_s == "extensions" }.merge(extensions: extensions)
    end

    # When event types are served, the Events entry is computed rather than read from the stored Hash: present,
    # and without settings, since no optional part of the extension (`listChanged`) is served.
    def without_events_extension(capabilities)
      extensions = declared_extensions(capabilities)
      return capabilities unless extensions.keys.any? { |key| key.to_s == Events::EXTENSION_ID }

      remaining = extensions.reject { |key, _| key.to_s == Events::EXTENSION_ID }
      stripped = capabilities.reject { |key, _| key.to_s == "extensions" }
      stripped[:extensions] = remaining unless remaining.empty?
      stripped
    end

    def capabilities_with_skills_extension
      base = @capabilities
      extensions = declared_extensions(base)
      declared_keys = skills_extension_keys(extensions)
      unless @skills_configured
        return base if declared_keys.empty?

        stripped = extensions.reject { |key, _| declared_keys.include?(key) }
        snapshot = base.dup
        snapshot.delete(:extensions)
        snapshot.delete("extensions")
        snapshot[:extensions] = stripped unless stripped.empty?
        return snapshot
      end

      settings = declared_keys.map { |key| extensions[key] }.find { |value| value.is_a?(Hash) } || {}
      settings = settings.reject { |key, _| key.to_s == "directoryRead" }
      others = extensions.reject { |key, _| declared_keys.include?(key) }
      snapshot = base.dup
      snapshot.delete("extensions")
      snapshot[:extensions] = others.merge(Skill::EXTENSION_ID => settings)
      # One `resources` key, so a second spelling cannot serialize after it and undo the declaration.
      resources = capability_member(snapshot, :resources)
      snapshot.delete("resources")
      snapshot[:resources] = resources.is_a?(Hash) ? resources : {}
      snapshot
    end

    # The Skills extension rules for an explicitly supplied capabilities Hash (SEP-2640): the extension is declared
    # only when skills are configured, its settings are a Hash without `directoryRead`, and `resources` is declared
    # alongside it. Both key spellings are read, because JSON serialization erases the difference between
    # `:extensions` and `"extensions"` or between a Symbol and a String extension identifier.
    # Checked at construction, on `capabilities=`, and when handlers are installed.
    def validate_skills_capabilities!(caps, configured: @skills_configured)
      extensions = declared_extensions(caps)
      declared_keys = skills_extension_keys(extensions)

      if !declared_keys.empty? && !configured
        raise ArgumentError, "capabilities declare #{Skill::EXTENSION_ID} but no skills are configured; " \
          "pass skills: (an empty Array serves an empty catalog) or call skills_handlers."
      end

      declared_keys.each do |key|
        settings = extensions[key]
        unless settings.is_a?(Hash)
          raise ArgumentError, "The #{Skill::EXTENSION_ID} capability must be a Hash (got #{settings.class})."
        end
        if settings.any? { |name, value| name.to_s == "directoryRead" && value }
          raise ArgumentError, "directoryRead is not served by this release; do not declare it under #{Skill::EXTENSION_ID}."
        end
      end

      if configured && !capability_member(caps, :resources).is_a?(Hash)
        raise ArgumentError, "SEP-2640 requires the resources capability alongside #{Skill::EXTENSION_ID}; declare resources too."
      end
    end

    def capability_member(caps, name)
      value = caps[name]
      value.nil? ? caps[name.to_s] : value
    end

    # The `extensions` declarations under both key spellings merged into one Hash (empty when there are none),
    # so a Skills declaration is found whichever spelling holds it and the other extensions survive the rewrite.
    def declared_extensions(caps)
      [caps[:extensions], caps["extensions"]].grep(Hash).reduce({}, :merge)
    end

    # Every key of an `extensions` Hash that spells the Skills extension identifier, as a String or a Symbol.
    def skills_extension_keys(extensions)
      extensions.keys.select { |key| key.to_s == Skill::EXTENSION_ID }
    end

    # Default `resources/read` handler: routes to class-based resources and resource templates.
    # Fully replaced when `resources_read_handler` is set. When no class-based resource or template is registered,
    # unknown URIs keep the historical no-op `[]` response instead of raising.
    def read_resource(request, instrumentation_data:, server_context: nil)
      uri = request[:uri]
      instrumentation_data.merge!(resource_uri: uri)

      # Files of directory-backed skills are looked up by exact string equality in a map built at construction,
      # so request data never reaches the filesystem; a miss falls through to the routing below.
      record = @skill_files[uri]
      return Skill.read_record(record, request) if record

      resource = @resource_index[uri]
      if resource.is_a?(Class)
        return normalize_resource_contents(call_resource_contents(resource, server_context))
      end

      # A URI under a directory-backed skill that names none of its files: the manifest is complete, so the file
      # is not served, and the Skills extension asks for `-32602` where the base reader keeps its `[]`.
      if resource.nil? && uri.is_a?(String) && @skill_file_roots.any? { |root| Skill::Uri.under?(uri, root) }
        raise RequestHandlerError.new(
          "Skill file not found: #{uri.dump}",
          request,
          error_type: :invalid_params,
          error_code: JsonRpcHandler::ErrorCode::INVALID_PARAMS,
          error_data: refused_uri_data(uri),
        )
      end

      @resource_templates.each do |template|
        next unless template.is_a?(Class)

        params = template.match_uri(uri)
        next unless params

        instrumentation_data.merge!(resource_template: template.uri_template)
        return normalize_resource_contents(call_template_contents(template, params, server_context))
      end

      return [] unless class_based_resources_registered?

      raise ResourceNotFoundError.new(uri, request)
    end

    # A `contents` that takes `server_context:` can answer per caller, which is noted for the cache scope of the result.
    def call_resource_contents(resource, server_context)
      if accepts_server_context?(resource.method(:contents))
        RequestBuiltContents.new(resource.contents(server_context: server_context))
      else
        resource.contents
      end
    end

    def call_template_contents(template, params, server_context)
      if accepts_server_context?(template.method(:contents))
        RequestBuiltContents.new(template.contents(**params, server_context: server_context))
      else
        template.contents(**params)
      end
    end

    # An SEP-2322 `input_required` result asks for input instead of holding contents, so it is returned as it is,
    # like the one a `resources_read_handler` returns.
    def normalize_resource_contents(result)
      request_built = result.is_a?(RequestBuiltContents)
      result = result.contents if request_built
      return result if result.is_a?(InputRequiredResult)

      contents = (result.is_a?(Array) ? result : [result]).map(&:to_h)
      request_built ? RequestBuiltContents.new(contents) : contents
    end

    def class_based_resources_registered?
      @resources.any? { |resource| resource.is_a?(Class) } ||
        @resource_templates.any? { |template| template.is_a?(Class) }
    end

    def list_resource_templates(request)
      page = paginate(@resource_templates, cursor: cursor_from(request), page_size: @page_size, request: request, &:to_h)

      apply_cache_metadata({ resourceTemplates: page[:items], nextCursor: page[:next_cursor] }.compact)
    end

    # Builds the `resources/read` result. The documented handler contract is "return value becomes `contents`";
    # a Hash with a `contents` key is also accepted as a full result so a handler can override the server-level
    # `ttlMs`/`cacheScope` cache hints per result (SEP-2549).
    #
    # Contents built for the request may differ by caller, so they are never marked `cacheScope: "public"` by
    # the `cache_scope` of the server alone: the result says `"private"` unless the handler states a scope itself
    # in such a full result. SEP-2549 gives `"private"` to results that vary per user.
    def build_read_resource_result(handler_result)
      request_built = handler_result.is_a?(RequestBuiltContents)
      handler_result = handler_result.contents if request_built

      result = if handler_result.is_a?(Hash) && (handler_result.key?(:contents) || handler_result.key?("contents"))
        handler_result.transform_keys { |key| READ_RESULT_KEYS.fetch(key, key) }
      else
        { contents: handler_result }
      end
      result = result.merge(contents: read_handler_contents(result[:contents]))

      stamped = apply_cache_metadata(result)
      return stamped unless request_built && !result.key?(:cacheScope) && stamped[:cacheScope] == "public"

      stamped.merge(cacheScope: "private")
    end

    # What a handler returned as contents, written the way the `contents` of a class-based resource is:
    # one item is wrapped in an Array, and a content object is written as its Hash.
    def read_handler_contents(contents)
      return contents if contents.nil?

      items = contents.is_a?(Array) ? contents : [contents]
      items.map { |item| item.is_a?(Resource::Contents) ? item.to_h : item }
    end

    # Adds the SEP-2549 cache hints (`ttlMs`, `cacheScope`) to a result. Emission is opt-in: nothing is added
    # unless the server was configured with `ttl_ms`/`cache_scope` or the result already carries one of the fields,
    # in which case the missing one is filled with `ttlMs: 0` (do not cache) or `cacheScope: "private"`,
    # the side that cannot leak a user-dependent result through a shared cache (the TypeScript SDK's default).
    # Values already in the result win, enabling per-result overrides.
    # https://github.com/modelcontextprotocol/modelcontextprotocol/pull/2549
    def apply_cache_metadata(result)
      explicit = result.key?(:ttlMs) || result.key?(:cacheScope)
      return result if @ttl_ms.nil? && @cache_scope.nil? && !explicit

      { ttlMs: @ttl_ms || 0, cacheScope: @cache_scope || "private" }.merge(result)
    end

    # The cache hints of a result that `handler`, when set, answered for the request: the `tools_list_handler`,
    # the `resources_list_handler` and the skills handlers. Such a handler may answer per caller and, returning only
    # the collection, has no result of its own to carry a scope in, so what it answered is never marked for shared caches,
    # whatever scope the server was configured with. SEP-2549 gives `"private"` to filtered list results that vary per user.
    def apply_handler_cache_metadata(result, handler)
      stamped = apply_cache_metadata(result)
      return stamped unless handler && stamped[:cacheScope] == "public"

      stamped.merge(cacheScope: "private")
    end

    def complete(params, session: nil, related_request_id: nil, cancellation: nil, envelope: nil, auth_info: nil)
      validate_completion_params!(params)

      result = dispatch_optional_context_handler(
        @handlers[Methods::COMPLETION_COMPLETE],
        params,
        session: session,
        related_request_id: related_request_id,
        cancellation: cancellation,
        envelope: envelope,
        auth_info: auth_info,
      )

      normalize_completion_result(result)
    end

    # Invokes `resources/read` via the registered handler. If the handler block opts in to `server_context:`,
    # pass an `MCP::ServerContext` so the handler can observe cancellation via `server_context.cancelled?` or
    # `server_context.raise_if_cancelled!`.
    def read_resource_contents(request, instrumentation_data:, session: nil, related_request_id: nil, cancellation: nil, envelope: nil, auth_info: nil)
      handler = @handlers[Methods::RESOURCES_READ]
      if handler == method(:read_resource)
        server_context = build_server_context(
          request: request,
          session: session,
          related_request_id: related_request_id,
          cancellation: cancellation,
          envelope: envelope,
          auth_info: auth_info,
        )
        return read_resource(request, instrumentation_data: instrumentation_data, server_context: server_context)
      end

      result = dispatch_optional_context_handler(
        handler,
        request,
        session: session,
        related_request_id: related_request_id,
        cancellation: cancellation,
        envelope: envelope,
        auth_info: auth_info,
      )

      result.is_a?(InputRequiredResult) ? result : RequestBuiltContents.new(result)
    end

    # Opt-in `server_context:` dispatch for block-based handlers registered via `resources_read_handler`,
    # `completion_handler`, `resources_subscribe_handler`, `resources_unsubscribe_handler`, or `define_custom_method`.
    # Existing handlers that only accept `params` are called unchanged; handlers that declare a `server_context:`
    # keyword receive an `MCP::ServerContext` wrapping the raw server context with cancellation plumbing.
    def dispatch_optional_context_handler(handler, params, session: nil, related_request_id: nil, cancellation: nil, envelope: nil, auth_info: nil)
      return handler.call(params) unless handler_declares_server_context?(handler)

      server_context = build_server_context(
        request: params,
        session: session,
        related_request_id: related_request_id,
        cancellation: cancellation,
        envelope: envelope,
        auth_info: auth_info,
      )
      handler.call(params, server_context: server_context)
    end

    # Stricter than `accepts_server_context?`: requires `server_context` to appear as a named keyword parameter
    # (`:key` optional, `:keyreq` required). Positional parameters named `server_context` (`:req` / `:opt`) are NOT
    # treated as opt-in - otherwise `handler.call(params, server_context: ctx)` would pass the `{server_context: ctx}`
    # Hash as the handler's second positional argument, which is never what the user meant.
    #
    # `**kwargs`-only signatures (`:keyrest` without a named `server_context`) are also not opt-in here,
    # because the dispatch site passes a positional `params`, and a `**kwargs`-only block cannot accept
    # that positional argument (lambdas/methods raise `ArgumentError`; non-lambda procs silently drop `params`).
    # Tool handlers intentionally allow `**kwargs` opt-in via `accepts_server_context?` because they are invoked
    # via `tool.call(**args, server_context: …)` without a positional argument.
    def handler_declares_server_context?(handler)
      return false unless handler.respond_to?(:parameters)

      handler.parameters.any? do |type, name|
        name == :server_context && (type == :key || type == :keyreq)
      end
    end

    # Builds an `MCP::ServerContext` used to give a handler access to session-scoped helpers
    # (progress, cancellation, nested server-to-client requests).
    def build_server_context(request:, session:, related_request_id:, cancellation:, envelope: nil, auth_info: nil)
      meta_source = request.is_a?(Hash) ? request : {}
      progress_token = meta_source.dig(:_meta, :progressToken) if meta_source[:_meta].is_a?(Hash)
      progress = Progress.new(notification_target: session, progress_token: progress_token, related_request_id: related_request_id)
      retry_fields = mrtr_retry_fields(meta_source)
      ServerContext.new(
        server_context_with_meta(meta_source, auth_info: auth_info),
        progress: progress,
        notification_target: session,
        related_request_id: related_request_id,
        cancellation: cancellation,
        envelope: envelope,
        input_responses: retry_fields[:input_responses],
        request_state: retry_fields[:request_state],
        auth_info: auth_info,
      )
    end

    def report_exception(exception, server_context = {})
      configuration.exception_reporter.call(exception, server_context)
    end

    # A cancelled request gets no response, so an error it raises once cancelled is reported but not answered.
    def cancelled_response(cancellation, instrumentation_data)
      instrumentation_data.merge!(cancelled: true, cancellation_reason: cancellation.reason)
      JsonRpcHandler::NO_RESPONSE
    end

    def index_resources_by_uri(resources)
      resources.to_h { |resource| [resource.uri, resource] }
    end

    # A resource or a resource template serializes without the members it was not given, so one registered without
    # a member the spec requires would be listed without it, in a result a client has every reason to reject whole.
    # Refused where it is registered instead, and named by what it does have.
    def ensure_required_members!(definitions, *members)
      definitions.each do |definition|
        serialized = definition.to_h
        missing = members.select { |member| serialized[member].nil? }
        next if missing.empty?

        kind = members.include?(:uriTemplate) ? "resource template" : "resource"
        known = serialized.slice(*members).values.first
        verb = missing.size == 1 ? "is" : "are"

        raise ArgumentError, "A #{kind} must have #{members.join(" and ")}#{" (#{known})" if known}: #{missing.join(", ")} #{verb} missing."
      end
    end

    def error_tool_response(text)
      Tool::Response.new(
        [{
          type: "text",
          text: text,
        }],
        error: true,
      ).to_h
    end

    def validate_tool_call_result!(tool, result)
      return unless configuration.validate_tool_call_results
      return unless tool.output_schema
      return if result[:isError]

      structured_content = result.fetch(:structuredContent) do
        raise Tool::OutputSchema::ValidationError, "Invalid result: structuredContent is missing"
      end
      tool.output_schema.validate_result(structured_content)
    end

    # Per SEP-2106, `structuredContent` may be any JSON value, not only an object.
    # Clients on older protocol versions may only read `content`,
    # so when a tool returns non-object structured content without explicitly
    # providing `content`, mirror the value into serialized JSON text.
    def serialize_structured_content_fallback(result, content_provided: false)
      structured = result.fetch(:structuredContent) { return result }
      return result if structured.is_a?(Hash)
      return result if content_provided
      return result unless result[:content].nil? || result[:content].empty?

      serialized = JSON.generate(structured)
      return result if JSON.parse(serialized).is_a?(Hash)

      result.merge(content: [{ type: "text", text: serialized }])
    end

    # Whether a tool/prompt handler opts in to receiving an `MCP::ServerContext`.
    # Recognizes `:keyrest` (`**kwargs`) because tools are invoked without a positional argument
    # (`tool.call(**args, server_context:)`), soa `**kwargs`-only signature safely captures `server_context:`.
    # Named keyword `server_context` must be `:key` or `:keyreq` - positional parameters (`:req` / `:opt`) that
    # happen to be named `server_context` are excluded because the call site passes `server_context:` as a keyword,
    # and a positional slot would receive the `{server_context: ctx}` Hash instead.
    def accepts_server_context?(method_object)
      parameters = method_object.parameters

      parameters.any? do |type, name|
        type == :keyrest || (name == :server_context && (type == :key || type == :keyreq))
      end
    end

    def call_tool_with_args(tool, arguments, context, progress_token: nil, session: nil, related_request_id: nil, cancellation: nil, envelope: nil, auth_info: nil, retry_fields: nil, task: nil)
      # Transports parse incoming JSON with `symbolize_names: true`, so `arguments` already arrives symbolized
      # at every nesting level. This top-level transform only guards callers that hand in string-keyed top-level arguments;
      # it does not recurse, and nested object keys remain symbols. Tools therefore receive symbol keys all the way down.
      # See docs/server/tools.md ("Tool argument keys").
      args = declared_keyword_arguments(tool.method(:call), arguments&.transform_keys(&:to_sym) || {})

      if accepts_server_context?(tool.method(:call))
        progress = Progress.new(notification_target: session, progress_token: progress_token, related_request_id: related_request_id)
        server_context = ServerContext.new(
          context,
          progress: progress,
          notification_target: session,
          related_request_id: related_request_id,
          cancellation: cancellation,
          envelope: envelope,
          input_responses: retry_fields&.fetch(:input_responses, nil),
          request_state: retry_fields&.fetch(:request_state, nil),
          auth_info: auth_info,
          task: task,
        )
        call_tool_method(tool, args, server_context: server_context)
      else
        call_tool_method(tool, args)
      end
    end

    def call_tool_method(tool, args, **keywords)
      if takes_argument_hash?(tool.method(:call))
        tool.call(args, **keywords)
      else
        tool.call(**args, **keywords)
      end
    end

    def takes_argument_hash?(method_object)
      parameters = method_object.parameters
      return false unless parameters.one? { |type, _name| type == :req }

      parameters.none? do |type, name|
        type == :keyrest || ((type == :key || type == :keyreq) && name != :server_context)
      end
    end

    # The input schema allows additional properties by default, so an argument the schema does not name can pass
    # validation. A `call` that takes only named keywords would raise `ArgumentError` for it, answered as Internal error,
    # so such arguments are left out unless `call` takes `**`. A positional `call` still gets the argument hash.
    def declared_keyword_arguments(method_object, args)
      parameters = method_object.parameters
      return args if parameters.any? { |type, _name| type == :keyrest }
      return args if takes_argument_hash?(method_object)

      names = parameters.filter_map { |type, name| name if type == :key || type == :keyreq }
      return args if names.empty? && parameters.any? { |type, _name| [:req, :opt, :rest].include?(type) }

      args.slice(*names)
    end

    def call_prompt_template_with_args(prompt, args, server_context)
      raw_result = if accepts_server_context?(prompt.method(:template))
        prompt.template(args, server_context: server_context)
      else
        prompt.template(args)
      end

      raw_result.is_a?(InputRequiredResult) ? raw_result : raw_result.to_h
    end

    def server_context_with_meta(request, auth_info: nil)
      meta = request[:_meta]
      configured = server_context

      if configured.is_a?(Hash) || configured.nil?
        context = configured.nil? ? {} : configured.dup
        context[:_meta] = meta if meta
        context[:auth_info] = auth_info if auth_info
        context
      else
        # A custom (non-Hash) user context is passed through untouched; handlers on that path read
        # the token via `server_context.auth_info` instead.
        configured
      end
    end

    def validate_completion_params!(params)
      unless params.is_a?(Hash)
        raise RequestHandlerError.new("Invalid params", params, error_type: :invalid_params)
      end

      ref = params[:ref]
      if !ref.is_a?(Hash) || !ref[:type].is_a?(String)
        raise RequestHandlerError.new("Missing or invalid ref", params, error_type: :invalid_params)
      end

      argument = params[:argument]
      if !argument.is_a?(Hash) || argument[:name].nil? || !argument.key?(:value)
        raise RequestHandlerError.new("Missing argument name or value", params, error_type: :invalid_params)
      end

      case ref[:type]
      when "ref/prompt"
        unless ref[:name].is_a?(String)
          raise RequestHandlerError.new("Missing or invalid ref", params, error_type: :invalid_params)
        end

        unless @prompts[ref[:name]]
          raise RequestHandlerError.new("Prompt not found: #{ref[:name]}", params, error_type: :invalid_params)
        end
      when "ref/resource"
        uri = ref[:uri]
        unless uri.is_a?(String)
          raise RequestHandlerError.new("Missing or invalid ref", params, error_type: :invalid_params)
        end

        found = @resource_index.key?(uri) || @resource_templates.any? { |t| t.uri_template == uri }
        unless found
          raise ResourceNotFoundError.new(uri, params)
        end
      else
        raise RequestHandlerError.new("Invalid ref type: #{ref[:type]}", params, error_type: :invalid_params)
      end
    end

    def normalize_completion_result(result)
      completion = result[:completion] || result["completion"] if result.is_a?(Hash)
      completion = {} unless completion.is_a?(Hash)

      values = completion[:values] || completion["values"] || []
      total = completion[:total] || completion["total"]
      has_more = completion[:hasMore] || completion["hasMore"] || false

      count = values.length
      if count > MAX_COMPLETION_VALUES
        has_more = true
        total ||= count
        values = values.first(MAX_COMPLETION_VALUES)
      end

      { completion: { values: values, total: total, hasMore: has_more }.compact }
    end

    # The error data of a Skills refusal: the request URI when it is a String, read as UTF-8 with its invalid bytes
    # replaced, so that the response can be generated whatever bytes the request held; nothing for another value,
    # which could hold such bytes anywhere, so the data falls back to the message. The messages quote the URI with
    # `dump` for the same reason, and so that the exception reporter gets one printable line.
    def refused_uri_data(uri)
      return unless uri.is_a?(String)

      { uri: uri.dup.force_encoding(Encoding::UTF_8).scrub }
    end
  end
end
