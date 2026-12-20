# frozen_string_literal: true

require "monitor"
require "time"
require_relative "../result_type"
require_relative "../tasks"

module MCP
  class Server
    # A task as defined by the MCP Tasks extension (SEP-2663): a durable state machine carrying the execution state of
    # the request it augments, keyed by a server-generated task ID. The ID must be unguessable, and `TaskManager` generates random UUIDs
    # (122 random bits), but it is not what grants access: a task also records its `owner`, the principal of the request that created it,
    # and `TaskManager` serves it to that principal only.
    #
    # https://github.com/modelcontextprotocol/ext-tasks
    class Task
      STATUS_WORKING = "working"
      STATUS_INPUT_REQUIRED = "input_required"
      STATUS_COMPLETED = "completed"
      STATUS_FAILED = "failed"
      STATUS_CANCELLED = "cancelled"

      TERMINAL_STATUSES = [STATUS_COMPLETED, STATUS_FAILED, STATUS_CANCELLED].freeze
      ALL_STATUSES = ([STATUS_WORKING, STATUS_INPUT_REQUIRED] + TERMINAL_STATUSES).freeze

      class IllegalStateTransition < StandardError; end

      # Raised when a task reuses an `inputRequests` key. Each key MUST be unique over the lifetime of a single task (SEP-2663),
      # so that `inputResponses` keyed by the same identifier always refer to the request the client expects.
      class DuplicateInputRequestKey < StandardError; end

      attr_reader :task_id,
        :request_method,
        :owner,
        :ttl_ms,
        :poll_interval_ms,
        :created_at,
        :last_updated_at,
        :status,
        :status_message,
        :result,
        :error

      def initialize(task_id:, request_method:, owner: nil, ttl_ms: nil, poll_interval_ms: nil)
        @task_id = task_id
        @request_method = request_method
        @owner = owner
        @ttl_ms = ttl_ms
        @poll_interval_ms = poll_interval_ms
        now = Time.now.utc
        @created_at = now
        @last_updated_at = now
        @status = STATUS_WORKING
        @status_message = nil
        @result = nil
        @error = nil
        @cancelled = false
        @on_change = nil
        @outstanding_input_requests = {}
        @input_responses = {}
        @seen_input_request_keys = {}
        @request_state = nil
        @monitor = Monitor.new
        @cond = @monitor.new_cond
        @announcements = Monitor.new
      end

      # Registers what `TaskManager` runs after each change of what `tasks/get` reports for the task.
      # It runs on the thread that made the change, outside the lock of the task.
      #
      # @api private
      def on_change(&block)
        @on_change = block
      end

      # Runs `block`, which announces what the task says, while no other thread announces the task.
      # An announcement reads the task and then sends what it read, so of two that ran together the one
      # that read first could send last, and a client would be told an earlier status after a later one.
      # A block that changes the task through `TaskManager` has that change announced on the spot, by the same thread,
      # which does not wait for its own end.
      #
      # @api private
      def announce(&block)
        @announcements.synchronize(&block)
      end

      def transition_to(new_status, message: nil, result: nil, error: nil)
        @monitor.synchronize do
          validate_transition!(new_status)
          @status = new_status
          @status_message = message unless message.nil?
          @result = result unless result.nil?
          @error = error unless error.nil?
          @last_updated_at = Time.now.utc
          @cond.broadcast if terminal?
        end
      end

      # Moves the task to a terminal status unless it already has one, and says whether it did. The check and
      # the change are one step, so of a completion and a cancellation that race, exactly one is recorded.
      def finish(new_status, message: nil, result: nil, error: nil)
        finished = @monitor.synchronize do
          next false if terminal?

          transition_to(new_status, message: message, result: result, error: error)
          true
        end
        @on_change&.call(self) if finished

        finished
      end

      # Cancels the task unless it already has a terminal status, and says whether it did. The work is not interrupted:
      # it sees the request through `cancelled?`, and whatever it returns afterwards is discarded.
      def cancel!(message)
        cancelled = @monitor.synchronize do
          next false if terminal?

          @cancelled = true
          transition_to(STATUS_CANCELLED, message: message)
          true
        end
        @on_change&.call(self) if cancelled

        cancelled
      end

      # The message of a task that has reached a terminal status is part of its outcome and no longer changes.
      def update_status_message(message)
        updated = @monitor.synchronize do
          next false if terminal?

          @status_message = message
          @last_updated_at = Time.now.utc
          true
        end
        @on_change&.call(self) if updated
      end

      def terminal?
        @monitor.synchronize { TERMINAL_STATUSES.include?(@status) }
      end

      def cancelled?
        @monitor.synchronize { @cancelled || @status == STATUS_CANCELLED }
      end

      # Requests cooperative cancellation. Tool handlers read this via `task.cancelled?` (or `server_context.cancelled?`).
      # Does not immediately transition state; the TaskManager drives that.
      def request_cancel!
        @monitor.synchronize { @cancelled = true }
      end

      def expired?
        return false if @ttl_ms.nil?

        Time.now.utc > @created_at + (@ttl_ms / 1000.0)
      end

      # Parks the task on client input: records the outstanding `inputRequests` (already in wire form, `{ key => { method:, params: } }`)
      # and transitions to `input_required`. Keys must be unique over the task's lifetime.
      def await_input!(input_requests, request_state = nil)
        @monitor.synchronize do
          input_requests.each_key do |key|
            if @seen_input_request_keys.key?(key)
              raise DuplicateInputRequestKey, "inputRequests key already used over this task's lifetime: #{key.inspect}"
            end

            @seen_input_request_keys[key] = true
          end

          @outstanding_input_requests = input_requests.dup
          @request_state = request_state
          transition_to(STATUS_INPUT_REQUIRED)
        end

        @on_change&.call(self)
      end

      # Merges client `inputResponses` (SEP-2663 `tasks/update`): responses for keys that are not currently outstanding are ignored,
      # and a partial set keeps the task in `input_required`. Returns `true` when every outstanding request is answered and the task
      # resumed `working`.
      def supply_input!(input_responses)
        resumed = @monitor.synchronize do
          next unless @status == STATUS_INPUT_REQUIRED

          input_responses.each do |key, response|
            key = key.to_s
            next unless @outstanding_input_requests.key?(key)

            @input_responses[key] = response
            @outstanding_input_requests.delete(key)
          end
          @last_updated_at = Time.now.utc
          next false unless @outstanding_input_requests.empty?

          transition_to(STATUS_WORKING)
          true
        end
        return false if resumed.nil?

        @on_change&.call(self)

        resumed
      end

      # The responses accumulated so far, keyed like the earlier `inputRequests`.
      # Handlers read them on the re-run via `server_context.input_responses`.
      def input_responses_snapshot
        @monitor.synchronize { @input_responses.empty? ? nil : @input_responses.dup }
      end

      # The `requestState` the handler returned with its latest `input_required` result, handed back to it
      # on the re-run. Inside a task it never travels to the client, so it is kept as the handler gave it.
      def request_state
        @monitor.synchronize { @request_state }
      end

      def wait_for_terminal
        @monitor.synchronize do
          @cond.wait_until { terminal? }
        end
        self
      end

      # The SEP-2663 `Task` wire shape. `ttlMs` is required-but-nullable, so it is always emitted, `null` included;
      # `statusMessage` and `pollIntervalMs` are optional and omitted when absent.
      def to_wire_hash
        @monitor.synchronize do
          hash = {
            taskId: @task_id,
            status: @status,
            statusMessage: @status_message,
            createdAt: @created_at.iso8601,
            lastUpdatedAt: @last_updated_at.iso8601,
            pollIntervalMs: @poll_interval_ms,
          }
          hash.compact!
          hash.merge(ttlMs: @ttl_ms)
        end
      end

      # The SEP-2663 `DetailedTask` wire shape used by `tasks/get`: the `Task` fields plus the status-specific member
      # (`result` when completed, `error` when failed, all outstanding `inputRequests` when input_required).
      # A tool result with `isError: true` is a `completed` task, so it appears under `result`;
      # `failed` is reserved for JSON-RPC errors.
      def to_detailed_hash
        @monitor.synchronize do
          detailed = to_wire_hash

          case @status
          when STATUS_COMPLETED
            detailed[:result] = @result
          when STATUS_FAILED
            detailed[:error] = @error
          when STATUS_INPUT_REQUIRED
            detailed[:inputRequests] = @outstanding_input_requests.dup
          end

          detailed
        end
      end

      # The SEP-2663 `CreateTaskResult` wire shape: `Result & Task`, flat, with the reserved `resultType: "task"` discriminator.
      def to_create_result_hash
        { resultType: Tasks::RESULT_TYPE_TASK }.merge(to_wire_hash)
      end

      private

      def validate_transition!(new_status)
        unless ALL_STATUSES.include?(new_status)
          raise IllegalStateTransition, "Unknown task status: #{new_status.inspect}"
        end

        case @status
        when STATUS_WORKING
          return if [STATUS_INPUT_REQUIRED, STATUS_COMPLETED, STATUS_FAILED, STATUS_CANCELLED].include?(new_status)
        when STATUS_INPUT_REQUIRED
          return if [STATUS_WORKING, STATUS_COMPLETED, STATUS_FAILED, STATUS_CANCELLED].include?(new_status)
        end

        raise IllegalStateTransition, "Invalid transition from #{@status} to #{new_status}"
      end
    end
  end
end
