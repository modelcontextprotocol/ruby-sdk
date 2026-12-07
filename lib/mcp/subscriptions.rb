# frozen_string_literal: true

require_relative "methods"

module MCP
  # The typed events `MCP::Server::SubscriptionBus` carries between processes. The change events of
  # `subscriptions/listen` (SEP-2575) each map onto exactly one change notification method, and the wire shape itself
  # never travels through them. The task events (SEP-2663) carry what the process that runs a task and the processes
  # that answer for it have to tell each other.
  module Subscriptions
    # Base for the payload-free list-changed events; equality is class identity.
    class ListChangedEvent
      def initialize
        freeze
      end

      def ==(other)
        other.instance_of?(self.class)
      end
      alias_method :eql?, :==

      def hash
        self.class.hash
      end
    end

    # Announces `notifications/tools/list_changed`.
    class ToolsListChanged < ListChangedEvent; end

    # Announces `notifications/prompts/list_changed`.
    class PromptsListChanged < ListChangedEvent; end

    # Announces `notifications/resources/list_changed`.
    class ResourcesListChanged < ListChangedEvent; end

    # Announces `notifications/resources/updated` for one resource URI.
    class ResourceUpdated
      attr_reader :uri

      def initialize(uri:)
        raise ArgumentError, "uri must be a String" unless uri.is_a?(String)

        @uri = -uri
        freeze
      end

      def ==(other)
        other.instance_of?(self.class) && other.uri == uri
      end
      alias_method :eql?, :==

      def hash
        [self.class, uri].hash
      end
    end

    # Announces `notifications/tasks` for one task. `task` is what `tasks/get` answers for it, its result included:
    # a Hash with Symbol or String keys, which a bus carries as JSON.
    class TaskStatusChanged
      attr_reader :task

      def initialize(task:)
        task_id = task.is_a?(Hash) ? task[:taskId] || task["taskId"] : nil
        raise ArgumentError, "task must be a Hash with a String taskId" unless task_id.is_a?(String)

        @task = task
        freeze
      end

      def task_id
        @task[:taskId] || @task["taskId"]
      end

      def ==(other)
        other.instance_of?(self.class) && other.task == task
      end
      alias_method :eql?, :==

      def hash
        [self.class, task].hash
      end
    end

    # A request that reached one process for a task that another process runs. `owner` is the principal the request
    # was checked against where it arrived, `nil` or the issuer, subject and client of a token;
    # the process that runs the task checks it again before it acts.
    class TaskRequest
      attr_reader :task_id, :owner

      def initialize(task_id:, owner:)
        raise ArgumentError, "task_id must be a String" unless task_id.is_a?(String)
        unless owner.nil? || (owner.is_a?(Array) && owner.all? { |part| part.nil? || part.is_a?(String) })
          raise ArgumentError, "owner must be nil or an Array of Strings and nils"
        end

        @task_id = -task_id
        @owner = owner && owner.dup.freeze
        freeze
      end

      def ==(other)
        other.instance_of?(self.class) && other.state == state
      end
      alias_method :eql?, :==

      def hash
        [self.class, state].hash
      end

      protected

      def state
        [task_id, owner]
      end
    end

    # Asks the process that runs a task to cancel it: a `tasks/cancel` that another process received.
    class TaskCancelRequested < TaskRequest; end

    # Hands the process that runs a task the answers of a `tasks/update` that another process received.
    # `input_responses` is the `inputResponses` of that request, a Hash a bus carries as JSON.
    class TaskInputSupplied < TaskRequest
      attr_reader :input_responses

      def initialize(task_id:, owner:, input_responses:)
        raise ArgumentError, "input_responses must be a Hash" unless input_responses.is_a?(Hash)

        @input_responses = input_responses
        super(task_id: task_id, owner: owner)
      end

      protected

      def state
        super + [input_responses]
      end
    end

    class << self
      # Decodes a change notification into its typed event, or `nil` for any other method
      # (progress, log, and the other request- or session-scoped notifications).
      # Accepts symbol or string params keys, since parsed frames arrive in either form.
      def event_from_wire(method, params)
        case method
        when Methods::NOTIFICATIONS_TOOLS_LIST_CHANGED
          ToolsListChanged.new
        when Methods::NOTIFICATIONS_PROMPTS_LIST_CHANGED
          PromptsListChanged.new
        when Methods::NOTIFICATIONS_RESOURCES_LIST_CHANGED
          ResourcesListChanged.new
        when Methods::NOTIFICATIONS_RESOURCES_UPDATED
          uri = params.is_a?(Hash) ? params[:uri] || params["uri"] : nil
          ResourceUpdated.new(uri: uri) if uri.is_a?(String)
        when Methods::NOTIFICATIONS_TASKS
          task_id = params.is_a?(Hash) ? params[:taskId] || params["taskId"] : nil
          TaskStatusChanged.new(task: params) if task_id.is_a?(String)
        end
      end
    end
  end
end
