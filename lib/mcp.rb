# frozen_string_literal: true

require_relative "json_rpc_handler"
require_relative "mcp/core_ext/abstract_method_error"
require_relative "mcp/configuration"
require_relative "mcp/protocol_deprecations"
require_relative "mcp/string_utils"
require_relative "mcp/transport"
require_relative "mcp/version"

module MCP
  autoload :Annotations, "mcp/annotations"
  autoload :Apps, "mcp/apps"
  autoload :Cancellation, "mcp/cancellation"
  autoload :CancelledError, "mcp/cancelled_error"
  autoload :Client, "mcp/client"
  autoload :Content, "mcp/content"
  autoload :Elicitation, "mcp/elicitation"
  autoload :ErrorCodes, "mcp/error_codes"
  autoload :EventType, "mcp/event_type"
  autoload :Events, "mcp/events"
  autoload :Icon, "mcp/icon"
  autoload :JsonElements, "mcp/json_elements"
  autoload :McpParamHeaders, "mcp/mcp_param_headers"
  autoload :Prompt, "mcp/prompt"
  autoload :RequestEnvelope, "mcp/request_envelope"
  autoload :Resource, "mcp/resource"
  autoload :ResourceTemplate, "mcp/resource_template"
  autoload :ResultType, "mcp/result_type"
  autoload :Server, "mcp/server"
  autoload :ServerCard, "mcp/server_card"
  autoload :ServerContext, "mcp/server_context"
  autoload :ServerSession, "mcp/server_session"
  autoload :Skill, "mcp/skill"
  autoload :Subscriptions, "mcp/subscriptions"
  autoload :Tasks, "mcp/tasks"
  autoload :Tool, "mcp/tool"
  autoload :TraceContext, "mcp/trace_context"

  class << self
    def configure
      yield(configuration)
    end

    def configuration
      @configuration ||= Configuration.new
    end
  end
end
