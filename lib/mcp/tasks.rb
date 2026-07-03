# frozen_string_literal: true

module MCP
  # Wire vocabulary and capability helpers for the MCP Tasks extension (SEP-2663).
  #
  # Tasks let a server respond to a `tools/call` request with an asynchronous task handle
  # (`CreateTaskResult`, discriminated by `resultType: "task"`) instead of a final result;
  # the client then polls `tasks/get` and cancels via `tasks/cancel`.
  # Task creation is server-directed: the client signals support by declaring the extension
  # in its per-request capabilities, and the server decides per request whether to materialize a task.
  #
  # The extension is negotiated through the SEP-2133 `extensions` capability mechanism:
  # clients declare it in the per-request `_meta` `io.modelcontextprotocol/clientCapabilities` entry,
  # servers in the `server/discover` response. It replaces the experimental tasks feature
  # of the 2025-11-25 specification, which is not wire-compatible.
  #
  # The normative specification lives in the ext-tasks repository:
  # https://github.com/modelcontextprotocol/ext-tasks
  # https://modelcontextprotocol.io/seps/2663-tasks-extension
  module Tasks
    EXTENSION_ID = "io.modelcontextprotocol/tasks"

    # The `resultType` value reserved by this extension for `CreateTaskResult`.
    RESULT_TYPE_TASK = "task"

    class << self
      # The `extensions` capability fragment declaring tasks support, for merging into client capabilities
      # on `connect` or server capabilities:
      #
      #   client.connect(mode: :modern, capabilities: MCP::Tasks.capability)
      def capability
        { extensions: { EXTENSION_ID => {} } }
      end

      # The `data.requiredCapabilities` payload of the `-32021` error a server returns when a request requires
      # the tasks extension the client did not declare.
      def required_capabilities
        { extensions: { EXTENSION_ID => {} } }
      end

      # Whether the given client capabilities (from the per-request `_meta` envelope) declare the tasks extension.
      # Tolerates symbol or string keys on both levels.
      def declared_by_client?(client_capabilities)
        return false unless client_capabilities.is_a?(Hash)

        extensions = client_capabilities[:extensions] || client_capabilities["extensions"]
        return false unless extensions.is_a?(Hash)

        !(extensions[EXTENSION_ID] || extensions[EXTENSION_ID.to_sym]).nil?
      end

      # Whether a client-visible result Hash is a `CreateTaskResult`. Tolerates symbol or string keys so it works
      # on both server-built and JSON-parsed results.
      def task_result?(result)
        return false unless result.is_a?(Hash)

        (result[:resultType] || result["resultType"]) == RESULT_TYPE_TASK
      end
    end
  end
end
