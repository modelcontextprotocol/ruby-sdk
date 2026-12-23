# frozen_string_literal: true

require "securerandom"
require_relative "../../json_rpc_handler"
require_relative "../methods"
require_relative "../subscriptions"
require_relative "task"
require_relative "task_record"
require_relative "task_registry"
require_relative "task_registry/in_memory"
require_relative "task_executor"
require_relative "task_executor/thread"
require_relative "task_executor/synchronous"

module MCP
  class Server
    # Coordinates task creation, storage, background execution, cancellation, and polling for the MCP Tasks extension (SEP-2663).
    #
    # Task creation is server-directed: the server decides per request whether to materialize a task, so all lifecycle parameters
    # (`ttlMs`, `pollIntervalMs`) are chosen by the server rather than negotiated with the client. There is no enumeration
    # (SEP-2663 removed `tasks/list`).
    #
    # A task belongs to the `owner` it was created for, the principal of the request that created it, and every later operation names
    # the principal asking: a task is found only by its owner, so to anyone else it does not exist.
    # An `owner` of `nil` is the unauthenticated principal, for servers that verify no token; there the task id is the only thing
    # a caller has to present.
    class TaskManager
      # Default task retention, counted from creation (5 minutes). `nil` would mean unlimited retention,
      # which an in-memory store should not default to.
      DEFAULT_TTL_MS = 5 * 60 * 1000
      # Default polling interval advertised to clients (5 seconds).
      DEFAULT_POLL_INTERVAL_MS = 5_000
      # Default bound on the tasks the store holds at once, finished ones included until their TTL passes,
      # and on the work that is scheduled and has not ended.
      DEFAULT_MAX_TASKS = 1000

      # What a tool can raise besides a `StandardError` without the process being at fault: `AbstractMethodError` is
      # a `ScriptError`, and a runaway recursion raises `SystemStackError`.
      # They fail the task like any other exception of the tool.
      WORK_ERRORS = [StandardError, ScriptError, SystemStackError].freeze

      class Error < StandardError; end
      class TaskNotFound < Error; end
      class InvalidTaskRequest < Error; end
      # Raised by `create_task` when the store already holds `max_tasks` tasks.
      class CapacityExceeded < Error; end
      # Raised by `create_task` when the record of the new task could not be written to the task store.
      class NotShared < Error; end
      # Raised by `update_task` for a task that another process runs: the tool waits for its input there.
      class RunsElsewhere < Error; end

      # The code and message `JsonRpcHandler` answers for a `RequestHandlerError` that carries no code of its own,
      # by its error type; any other type is an internal error.
      ERRORS_BY_TYPE = {
        invalid_request: [JsonRpcHandler::ErrorCode::INVALID_REQUEST, "Invalid Request"],
        invalid_params: [JsonRpcHandler::ErrorCode::INVALID_PARAMS, "Invalid params"],
        parse_error: [JsonRpcHandler::ErrorCode::PARSE_ERROR, "Parse error"],
      }.freeze
      INTERNAL_ERROR = [JsonRpcHandler::ErrorCode::INTERNAL_ERROR, "Internal error"].freeze
      private_constant :ERRORS_BY_TYPE, :INTERNAL_ERROR

      # Sentinel a work block returns after parking its task on client input (`Task#await_input!`), telling `run_work` to skip finalization;
      # the work re-runs when `tasks/update` supplies the outstanding responses.
      AWAITING_INPUT = Object.new.freeze

      # @param shared_store [#write, #read, #delete, nil] where a record of each task is kept for the other processes
      #   that serve the same clients: `write(task_id, record, expires_in:)` keeps the String `record` for `expires_in` seconds,
      #   `read(task_id)` returns it or `nil`, and `delete(task_id)` forgets it. The store decides nothing: who may read a task
      #   and whether it has expired are checked here, on what `read` returns.
      # @param forward [#call, nil] hands a `MCP::Subscriptions::TaskRequest`, a request for a task that another process runs,
      #   to that process, and says whether it could. Without one such a request stays where it arrived.
      def initialize(store: nil, shared_store: nil, forward: nil, executor: nil, exception_reporter: nil, ttl_ms: DEFAULT_TTL_MS,
        poll_interval_ms: DEFAULT_POLL_INTERVAL_MS, max_tasks: DEFAULT_MAX_TASKS)
        if shared_store
          unless [:write, :read, :delete].all? { |name| shared_store.respond_to?(name) }
            raise ArgumentError, "A task store has to respond to `write`, `read` and `delete`"
          end
          # The record of a task whose process is gone is never updated again, so without a time limit it would say `working` for good.
          raise ArgumentError, "A task store needs a `ttl_ms`" if ttl_ms.nil?
        end

        @shared_store = shared_store
        @forward = forward || ->(_event) { false }
        # What writes the record of each task this process shares, by task id, until the task is discarded.
        @record_writers = {}
        @record_writers_mutex = Mutex.new
        @store = store || TaskRegistry::InMemory.new
        @executor = executor || TaskExecutor::Thread.new
        @exception_reporter = exception_reporter || ->(_exception, _context) {}
        @ttl_ms = ttl_ms
        @poll_interval_ms = poll_interval_ms
        @max_tasks = max_tasks
        @create_mutex = Mutex.new
        # Work handed to the executor that has not ended. It outlives the task's place in the store when the task
        # expires first, and it holds the request it serves, so it is bounded together with the store.
        @scheduled = 0
        @scheduled_mutex = Mutex.new
        # Work blocks kept for `input_required` re-runs, keyed by task id. A block holds the request it serves,
        # the authorization of that request included, so it is dropped as soon as the task can no longer run:
        # when it reaches a terminal status and when it expires.
        @works = {}
        @works_mutex = Mutex.new
        @on_status_change = nil
      end

      # Registers a callback fired after a status change (`input_required` park, `working` resume, and the terminal statuses),
      # receiving the `Task`. The server wires this to `notifications/tasks` delivery (SEP-2663).
      # The callbacks of one task run one thread at a time, and each finds the task as it is by then, so the last one
      # reports the latest status and two changes close together may both report the later one.
      # That holds for a callback that reads the task and reports it, as the server's does. One that changes
      # the task through this manager, by `cancel_task` for instance, is called again for that change before it returns.
      def on_status_change(&block)
        @on_status_change = block
      end

      # Creates a task, persists it, and schedules `work` on the executor.
      # The task is saved before this method returns, satisfying the SEP-2663 strong-consistency rule that
      # a server must not return `CreateTaskResult` until a `tasks/get` for the returned `taskId` would resolve.
      #
      # @param method [String] the task-augmented request method (e.g. "tools/call").
      # @param owner [Object, nil] the principal the task belongs to.
      # @yieldparam task [Task] the newly created task.
      # @yieldreturn [Hash] the final result to record as the terminal outcome.
      # @return [Task]
      # @raise [CapacityExceeded] when the store already holds `max_tasks` tasks, or as much work is still scheduled.
      # @raise [NotShared] when the record of the task could not be written to the task store.
      def create_task(method:, owner: nil, &work)
        task = Task.new(
          task_id: SecureRandom.uuid,
          request_method: method,
          owner: owner,
          ttl_ms: @ttl_ms,
          poll_interval_ms: @poll_interval_ms,
        )
        expired = []
        begin
          @create_mutex.synchronize do
            expired = @store.delete_expired

            # The place of the work is taken under the lock that checks the bound, so two creations cannot both take the last one.
            unless reserve(limit: @max_tasks && [@max_tasks - @store.size, 0].max)
              raise CapacityExceeded, "The server holds its maximum of #{@max_tasks} tasks"
            end

            save_or_unreserve(task)
            @works_mutex.synchronize { @works[task.task_id] = work }
          end
        ensure
          # Outside the lock: discarding a task may take time, and no creation has to wait for it.
          discard(expired)
        end

        share_or_drop(task)
        schedule(task, reserved: true, &work)
        task
      end

      def get_task(task_id:, owner: nil)
        fetch_task!(task_id, owner)
      end

      # Applies `tasks/update` responses (SEP-2663). Responses for keys that are not currently outstanding are ignored,
      # including all of them when the task is not in `input_required`; a partial set keeps the task parked.
      # Once every outstanding request is answered, the work re-runs on the executor with the accumulated responses.
      def update_task(task_id:, input_responses:, owner: nil)
        task = fetch_task!(task_id, owner)
        if task.is_a?(RemoteTask)
          # Answers for a task that has ended are ignored, like any answer nothing waits for.
          return task if task.terminal?

          # Handed to the process that runs the task when a bus reaches it. The acknowledgement then says that
          # the answers are on their way, which is all SEP-2663 asks of it.
          request = Subscriptions::TaskInputSupplied.new(task_id: task_id, owner: owner, input_responses: input_responses)
          return task if forward(request)

          raise RunsElsewhere, "The task runs in another process of the server, which has to receive its input"
        end

        supply_input(task, input_responses)
        task
      end

      # Signals cooperative cancellation (SEP-2663): the acknowledgement is eventually consistent,
      # so cancelling an already-terminal task is a no-op rather than an error. The work is not interrupted;
      # it reads the request through `Task#cancelled?` and its outcome is discarded.
      def cancel_task(task_id:, owner: nil)
        task = fetch_task!(task_id, owner)
        # Only the process that runs a task can stop it, so the request is handed to it when a bus reaches it.
        # It is acknowledged either way: SEP-2663 leaves it to the server whether a cancellation takes effect.
        if task.is_a?(RemoteTask)
          forward(Subscriptions::TaskCancelRequested.new(task_id: task_id, owner: owner)) unless task.terminal?
          return task
        end

        cancel(task)
        task
      end

      # Carries out a request that another process received for a task and handed over. Every process is handed
      # the request, so a task this process does not run is none of its business, and neither is one it runs
      # for another owner than the request names: the owner was checked where the request arrived, against the record
      # of the task, and is checked here against the task itself.
      def apply(request)
        task = @store.find(request.task_id)
        return unless task && task.owner == request.owner

        case request
        when Subscriptions::TaskCancelRequested
          cancel(task)
        when Subscriptions::TaskInputSupplied
          # A bus carries the answers as JSON, so they are read back the way a request delivers them.
          supply_input(task, JSON.parse(JSON.generate(request.input_responses), symbolize_names: true))
        end
      rescue *WORK_ERRORS => e
        report(e, task) if task
      end

      # The ids among `task_ids` of tasks that exist and belong to `owner`, which is what a principal may
      # subscribe to status notifications for. A task that another process runs counts only with `remote`,
      # that is when its changes reach this process: otherwise a stream here would stay silent.
      def owned_task_ids(task_ids, owner: nil, remote: false)
        store_failed = false
        task_ids.select do |task_id|
          next false unless task_id.is_a?(String)

          task = @store.find(task_id)
          next task.owner == owner if task
          next false if !remote || store_failed

          begin
            !remote_task(task_id, owner).nil?
          rescue *WORK_ERRORS => e
            # A store that is down fails every read alike, so the request asks it no more and reports it once.
            # The listen request is still answered, without the tasks of other processes.
            store_failed = true
            report_for(task_id, e)
            false
          end
        end
      end

      private

      def cancel(task)
        emit_status_change(task) if task.cancel!("The task was cancelled by request.")
        forget_work(task)
      end

      def supply_input(task, input_responses)
        return unless task.supply_input!(input_responses)

        # Not announced when a cancellation got in between: that one announces the task's last status itself.
        emit_status_change(task) unless task.terminal?
        work = @works_mutex.synchronize { @works[task.task_id] }

        # No block is left when a cancellation or the expiry got in between.
        schedule(task, &work) if work
      end

      # Whether the request reached the process that may run the task. A bus that fails is reported,
      # and the request is then treated as one that could not be handed over.
      def forward(request)
        @forward.call(request)
      rescue *WORK_ERRORS => e
        report_for(request.task_id, e)
        false
      end

      # For a task this process does not run, which it knows by its id and its record only.
      def report_for(task_id, exception)
        @exception_reporter.call(exception, { task_id: task_id })
      rescue *WORK_ERRORS
        nil
      end

      # A task of another owner is reported exactly like an unknown one, so the answer does not tell a caller
      #  whether an id it does not own exists.
      def fetch_task!(task_id, owner)
        raise InvalidTaskRequest, "taskId must be a string" unless task_id.is_a?(String)

        discard(@store.delete_expired)
        task = @store.find(task_id)
        return task if task && task.owner == owner

        # The store is asked for every id this process does not serve, one it holds for another owner included,
        # so that a store that fails answers the same for an id that exists as for one that does not.
        remote = remote_task(task_id, owner)
        raise TaskNotFound, "Task not found: #{task_id}" unless remote

        remote
      end

      # The task of another process, from the record that process keeps in the task store.
      def remote_task(task_id, owner)
        return unless @shared_store

        detailed = TaskRecord.load(@shared_store.read(task_id), task_id: task_id, owner: owner)
        detailed && RemoteTask.new(detailed)
      end

      # Writes the record of the task before the task is announced, so that every process can answer for it from then on
      # (SEP-2663: a task is durably created before its `CreateTaskResult` is returned), and again after each change.
      # A task whose first record cannot be written is dropped; a later record that cannot be written is reported,
      # and the other processes keep answering with the last one that was.
      def share_or_drop(task)
        return unless @shared_store

        write = record_writer(task)
        # Known to `discard` from before the first write, so a task that expires during it leaves no writer behind.
        @record_writers_mutex.synchronize { @record_writers[task.task_id] = write }
        # A task that expired, and may have been discarded, before its writer was known gets no record. Looked up after
        # the writer is known: a discard that comes later finds the writer, and one that came earlier is seen here.
        unless @store.find(task.task_id)
          @record_writers_mutex.synchronize { @record_writers.delete(task.task_id) }
          return
        end

        begin
          write.call
        rescue *WORK_ERRORS => e
          # The store may have kept the record and failed afterwards, so it is asked to forget it.
          begin
            write.call(true)
          rescue *WORK_ERRORS
            nil
          end
          drop(task)
          report(e, task)
          raise NotShared, "The record of the task could not be written"
        end

        task.on_change do
          write.call
        rescue *WORK_ERRORS => e
          report(e, task)
        end
      end

      # One write at a time, each of the task as it is at that moment, so the store never ends up with an older state
      # than the task has. An expired task has no record: it is deleted instead, whatever the store does about `expires_in`.
      # Called with `true`, the writer deletes the record and never writes it again, so a write that was waiting for
      # its turn cannot bring back the record of a task that has been discarded.
      def record_writer(task)
        mutex = Mutex.new
        discarded = false
        lambda do |discard = false|
          mutex.synchronize do
            discarded ||= discard
            left = TaskRecord.expires_at(task) - Time.now.utc
            if discarded || !left.positive?
              @shared_store.delete(task.task_id)
            else
              @shared_store.write(task.task_id, TaskRecord.dump(task), expires_in: left)
            end
          end
        end
      end

      def drop(task)
        @store.delete(task.task_id)
        @record_writers_mutex.synchronize { @record_writers.delete(task.task_id) }
        forget_work(task)
        @scheduled_mutex.synchronize { @scheduled -= 1 }
      end

      def delete_record(task)
        write = @record_writers_mutex.synchronize { @record_writers.delete(task.task_id) }
        write&.call(true)
      rescue *WORK_ERRORS => e
        report(e, task)
      end

      # Expired tasks leave the store whether or not anyone still polls them, before a task is looked up and
      # before one is created, and are discarded here. One that is still running is asked to stop,
      # since nobody can read its outcome any more.
      #
      # Every task is stopped and forgotten before the first is announced: announcing writes to the streams
      # that follow the task, which can be slow, and must not delay the rest.
      def discard(tasks)
        stopped = tasks.select do |task|
          cancelled = task.cancel!("The task expired.")
          delete_record(task)
          forget_work(task)
          cancelled
        end
        stopped.each { |task| emit_status_change(task) }
      end

      # Takes a place for work that is about to be scheduled. With a `limit`, the place is refused when the limit
      # is zero or as much work is already scheduled as `max_tasks` allows.
      def reserve(limit: nil)
        @scheduled_mutex.synchronize do
          next false if limit && (limit.zero? || @scheduled >= @max_tasks)

          @scheduled += 1
          true
        end
      end

      # A store that cannot save the task leaves no work to schedule, so the place taken for it is given back.
      def save_or_unreserve(task)
        saved = false
        @store.save(task)
        saved = true
      ensure
        @scheduled_mutex.synchronize { @scheduled -= 1 } unless saved
      end

      # Hands the work to the executor and gives its place back once, when the work has ended or when
      # the executor could not take it. In the second case the task, which is already stored, fails instead of
      # staying `working` until it expires.
      def schedule(task, reserved: false, &work)
        reserve unless reserved
        released = false
        release = lambda do
          @scheduled_mutex.synchronize do
            next if released

            released = true
            @scheduled -= 1
          end
        end

        begin
          @executor.execute do
            run_work(task, &work)
          ensure
            release.call
          end
        rescue *WORK_ERRORS => e
          release.call

          fail_unscheduled(task, e)
        end
      end

      def fail_unscheduled(task, exception)
        failed = task.finish(Task::STATUS_FAILED, **failure_of(exception))
        forget_work(task)
        return unless failed

        report(exception, task)
        emit_status_change(task)
      end

      def forget_work(task)
        @works_mutex.synchronize { @works.delete(task.task_id) }
      end

      def run_work(task, &work)
        return if task.terminal? || work.nil?

        result = work.call(task)
        if result.equal?(AWAITING_INPUT)
          emit_status_change(task)
          return
        end

        # A tool result with `isError: true` is still a `completed` task per SEP-2663; `failed` is reserved
        # for JSON-RPC errors raised during execution.
        emit_status_change(task) if task.finish(Task::STATUS_COMPLETED, result: result)
      rescue MCP::CancelledError
        emit_status_change(task) if task.cancel!("The task was cancelled by request.")
      rescue *WORK_ERRORS => e
        # The outcome is recorded before the exception is reported. An exception that loses to a cancellation is not reported:
        # the outcome it would have been was discarded.
        if task.finish(Task::STATUS_FAILED, **failure_of(e))
          report(e, task)
          emit_status_change(task)
        end
      ensure
        forget_work(task) if task.terminal?
      end

      # What a failed task tells the client: the JSON-RPC error the request would have been answered with, had it failed synchronously
      # (SEP-2663: the `error` of a failed task is that error). For a `RequestHandlerError` that is what `JsonRpcHandler` builds from it,
      # its own code and message when it carries a code and the standard pair of its type otherwise, with its data, or its message,
      # as `data`. Anything else is a bare internal error, since the message of an arbitrary exception can name hosts, credentials or code.
      # The status message is the text meant for the client.
      def failure_of(exception)
        unless exception.is_a?(RequestHandlerError)
          code, message = INTERNAL_ERROR

          return { message: message, error: { code: code, message: message } }
        end

        if exception.error_code
          code = exception.error_code
          message = exception.message
        else
          code, message = ERRORS_BY_TYPE.fetch(exception.error_type, INTERNAL_ERROR)
        end

        # Truthiness, as `JsonRpcHandler` decides it: an `error_data` of `false` gives way to the message there too.
        data = exception.error_data || exception.message

        { message: exception.message, error: { code: code, message: message, data: data } }
      end

      def report(exception, task)
        reported = exception.is_a?(RequestHandlerError) && exception.original_error || exception

        @exception_reporter.call(reported, { task_id: task.task_id, request_method: task.request_method })
      rescue *WORK_ERRORS
        # A reporter that raises must not take the executor's thread with it; the task already has its outcome.
        nil
      end

      def emit_status_change(task)
        return unless @on_status_change

        task.announce do
          @on_status_change.call(task)
        end
      rescue *WORK_ERRORS => e
        report(e, task)
      end
    end
  end
end
