# frozen_string_literal: true

require "test_helper"

module MCP
  class Server
    class TaskManagerTest < ActiveSupport::TestCase
      setup do
        @manager = TaskManager.new(executor: TaskExecutor::Synchronous.new)
      end

      test "create_task stores the task, runs work, and transitions to completed" do
        result = { content: [{ type: "text", text: "ok" }] }
        task = @manager.create_task(method: Methods::TOOLS_CALL) { |_task| result }

        assert_kind_of Task, task
        assert_equal Task::STATUS_COMPLETED, task.status
        assert_equal result, task.result
        assert_equal TaskManager::DEFAULT_TTL_MS, task.ttl_ms
        assert_equal TaskManager::DEFAULT_POLL_INTERVAL_MS, task.poll_interval_ms
        assert_same task, @manager.get_task(task_id: task.task_id)
      end

      test "task ids are UUIDs" do
        task = @manager.create_task(method: Methods::TOOLS_CALL) { |_task| {} }
        assert_match(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/, task.task_id)
      end

      test "create_task records a JSON-RPC internal error on exception" do
        task = @manager.create_task(method: Methods::TOOLS_CALL) { |_task| raise "boom" }

        assert_equal Task::STATUS_FAILED, task.status
        # The message of an arbitrary exception is not for the client.
        assert_equal "Internal error", task.status_message
        assert_nil task.result
        assert_equal({ code: -32603, message: "Internal error" }, task.error)
      end

      test "create_task records the error of a typed error raised for the client as JSON-RPC answers it" do
        error = Server::RequestHandlerError.new(
          "Quota exceeded",
          nil,
          error_type: :invalid_params,
          error_data: { limit: 1 },
        )
        task = @manager.create_task(method: Methods::TOOLS_CALL) { |_task| raise error }

        assert_equal "Quota exceeded", task.status_message
        assert_equal({ code: -32602, message: "Invalid params", data: { limit: 1 } }, task.error)
      end

      test "create_task records the message of an error without data as its data" do
        error = Server::RequestHandlerError.new("Quota exceeded", nil, error_type: :invalid_params)
        task = @manager.create_task(method: Methods::TOOLS_CALL) { |_task| raise error }

        assert_equal({ code: -32602, message: "Invalid params", data: "Quota exceeded" }, task.error)
      end

      test "create_task reports the exception an error raised for the client wraps" do
        reported = []
        manager = TaskManager.new(
          executor: TaskExecutor::Synchronous.new,
          exception_reporter: ->(exception, _context) { reported << exception },
        )
        original = RuntimeError.new("db-internal-7.corp refused the connection")
        wrapped = Server::RequestHandlerError.new("Internal error calling tool boom", nil, original_error: original)
        task = manager.create_task(method: Methods::TOOLS_CALL) { |_task| raise wrapped }

        assert_equal [original], reported
        assert_equal({ code: -32603, message: "Internal error", data: "Internal error calling tool boom" }, task.error)
        assert_equal "Internal error calling tool boom", task.status_message
      end

      test "a task still gets its outcome when the exception reporter raises" do
        manager = TaskManager.new(
          executor: TaskExecutor::Synchronous.new,
          exception_reporter: ->(_exception, _context) { raise "reporter is down" },
        )
        task = manager.create_task(method: Methods::TOOLS_CALL) { |_task| raise "boom" }

        assert_equal Task::STATUS_FAILED, task.status
      end

      test "work that raises CancelledError cancels the task without a report" do
        reported = []
        manager = TaskManager.new(
          executor: TaskExecutor::Synchronous.new,
          exception_reporter: ->(exception, _context) { reported << exception },
        )
        task = manager.create_task(method: Methods::TOOLS_CALL) { |_task| raise MCP::CancelledError.new(reason: "stop") }

        assert_equal Task::STATUS_CANCELLED, task.status
        assert_empty reported
      end

      test "an expired task that is looked up is asked to stop like one a creation purges" do
        store = TaskRegistry::InMemory.new
        executor = Class.new(TaskExecutor) { def execute(&block); end }.new
        manager = TaskManager.new(store: store, executor: executor, ttl_ms: 5)
        stale = manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } }
        sleep 0.05

        assert_raises(TaskManager::TaskNotFound) { manager.get_task(task_id: stale.task_id) }

        assert_equal 0, store.size
        assert_predicate stale, :cancelled?
      end

      test "create_task counts work that is scheduled but has not ended toward max_tasks" do
        blocks = []
        executor = Class.new(TaskExecutor) do
          define_method(:execute) { |&block| blocks << block }
        end.new
        manager = TaskManager.new(executor: executor, ttl_ms: 5, max_tasks: 2)
        2.times { manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } } }
        sleep 0.05

        # Both tasks have expired and left the store, but their work is still waiting for the executor.
        assert_raises(TaskManager::CapacityExceeded) do
          manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } }
        end

        blocks.each(&:call)
        assert manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } }
      end

      test "work that raises outside StandardError fails the task" do
        [
          AbstractMethodError.new("Subclasses must implement call"),
          SystemStackError.new("stack level too deep"),
        ].each do |exception|
          task = @manager.create_task(method: Methods::TOOLS_CALL) { |_task| raise exception }

          assert_equal Task::STATUS_FAILED, task.status
          assert_equal({ code: -32603, message: "Internal error" }, task.error)
        end
      end

      test "a task fails when the executor cannot take its work" do
        executor = Class.new(TaskExecutor) do
          def execute(&block)
            raise ThreadError, "can't create Thread"
          end
        end.new
        manager = TaskManager.new(executor: executor, max_tasks: 1)

        task = manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } }

        assert_equal Task::STATUS_FAILED, task.status
        # Nothing stays scheduled, so once the failed task has gone its place is free again.
        assert_equal 0, manager.instance_variable_get(:@scheduled)
      end

      test "create_task treats error data that is false as JSON-RPC answers it, by the message" do
        error = Server::RequestHandlerError.new("Refused", nil, error_type: :invalid_params, error_data: false)
        task = @manager.create_task(method: Methods::TOOLS_CALL) { |_task| raise error }

        assert_equal({ code: -32602, message: "Invalid params", data: "Refused" }, task.error)
      end

      test "a store that fails to save gives the place of the work back" do
        store = Class.new(TaskRegistry::InMemory) do
          def save(task)
            raise IOError, "the store is down"
          end
        end.new
        manager = TaskManager.new(store: store, executor: TaskExecutor::Synchronous.new, max_tasks: 1)

        2.times do
          assert_raises(IOError) { manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } } }
        end

        assert_equal 0, manager.instance_variable_get(:@scheduled)
      end

      test "the place of work the executor ran and then refused is given back once" do
        executor = Class.new(TaskExecutor) do
          def execute(&block)
            block.call
            raise "the executor failed after running the work"
          end
        end.new
        manager = TaskManager.new(executor: executor)

        task = manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } }

        assert_equal Task::STATUS_COMPLETED, task.status
        assert_equal 0, manager.instance_variable_get(:@scheduled)
      end

      test "a reporter that raises outside StandardError does not unbalance the scheduled work" do
        manager = TaskManager.new(
          executor: TaskExecutor::Synchronous.new,
          exception_reporter: ->(_exception, _context) { raise AbstractMethodError, "no reporter" },
        )

        task = manager.create_task(method: Methods::TOOLS_CALL) { |_task| raise "boom" }

        assert_equal Task::STATUS_FAILED, task.status
        assert_equal 0, manager.instance_variable_get(:@scheduled)
      end

      test "concurrent creations do not take more places than max_tasks" do
        executor = Class.new(TaskExecutor) { def execute(&block); end }.new
        manager = TaskManager.new(executor: executor, max_tasks: 5)

        outcomes = Array.new(20) do
          Thread.new do
            manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } }
            :created
          rescue TaskManager::CapacityExceeded
            :refused
          end
        end.map(&:value)

        assert_equal 5, outcomes.count(:created)
        assert_equal 5, manager.instance_variable_get(:@scheduled)
      end

      test "every expired task is discarded even when the creation that finds them is refused" do
        store = TaskRegistry::InMemory.new
        executor = Class.new(TaskExecutor) { def execute(&block); end }.new
        manager = TaskManager.new(store: store, executor: executor, ttl_ms: 5, max_tasks: 2)
        stale = Array.new(2) { manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } } }
        sleep 0.05

        # Their work is still scheduled, so the creation is refused, but they are discarded all the same.
        assert_raises(TaskManager::CapacityExceeded) do
          manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } }
        end

        assert_equal 0, store.size
        assert(stale.all?(&:cancelled?))
      end

      test "update_task is applied for the owner only" do
        alice = ["https://as.example", "alice", "app"]
        runs = 0
        task = @manager.create_task(method: Methods::TOOLS_CALL, owner: alice) do |created|
          runs += 1
          next { content: [] } if created.input_responses_snapshot

          created.await_input!({ "who" => { method: "elicitation/create" } })
          TaskManager::AWAITING_INPUT
        end

        assert_raises(TaskManager::TaskNotFound) do
          @manager.update_task(task_id: task.task_id, input_responses: { "who" => { action: "accept" } })
        end
        assert_equal Task::STATUS_INPUT_REQUIRED, task.status

        @manager.update_task(task_id: task.task_id, input_responses: { "who" => { action: "accept" } }, owner: alice)

        assert_equal Task::STATUS_COMPLETED, task.status
        assert_equal 2, runs
      end

      test "a cancelled task that was waiting for input does not run again" do
        runs = 0
        task = @manager.create_task(method: Methods::TOOLS_CALL) do |created|
          runs += 1
          created.await_input!({ "who" => { method: "elicitation/create" } })
          TaskManager::AWAITING_INPUT
        end
        @manager.cancel_task(task_id: task.task_id)

        @manager.update_task(task_id: task.task_id, input_responses: { "who" => { action: "accept" } })

        assert_equal Task::STATUS_CANCELLED, task.status
        assert_equal 1, runs
        assert_empty @manager.instance_variable_get(:@works)
      end

      test "a parked task that expires gives up its work block when it is looked up" do
        manager = TaskManager.new(executor: TaskExecutor::Synchronous.new, ttl_ms: 5)
        task = manager.create_task(method: Methods::TOOLS_CALL) do |created|
          created.await_input!({ "who" => { method: "elicitation/create" } })
          TaskManager::AWAITING_INPUT
        end
        sleep 0.05

        assert_raises(TaskManager::TaskNotFound) { manager.get_task(task_id: task.task_id) }

        assert_empty manager.instance_variable_get(:@works)
        assert_predicate task, :cancelled?
      end

      test "the work block is dropped once the task has its outcome" do
        @manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } }
        @manager.create_task(method: Methods::TOOLS_CALL) { |_task| raise "boom" }

        assert_empty @manager.instance_variable_get(:@works)
      end

      test "owned_task_ids keeps the ids of tasks that exist and belong to the owner" do
        alice = ["https://as.example", "alice", "app"]
        mine = @manager.create_task(method: Methods::TOOLS_CALL, owner: alice) { |_task| { content: [] } }
        other = @manager.create_task(method: Methods::TOOLS_CALL, owner: ["https://as.example", "bob", "app"]) { |_task| { content: [] } }
        anonymous = @manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } }
        ids = [mine.task_id, other.task_id, anonymous.task_id, "no-such-task", 7]

        assert_equal [mine.task_id], @manager.owned_task_ids(ids, owner: alice)
        assert_equal [anonymous.task_id], @manager.owned_task_ids(ids)
      end

      test "the status changes of a task are announced one at a time, the latest status last" do
        entered = Queue.new
        gate = Queue.new
        sent = Queue.new

        # Reads the task and sends what it read in two steps, as the server does for `notifications/tasks`.
        @manager.on_status_change do |changed|
          status = changed.status
          if status == Task::STATUS_INPUT_REQUIRED
            entered << true
            gate.pop
          end
          sent << status
        end

        parked = nil
        parking = ::Thread.new do
          @manager.create_task(method: Methods::TOOLS_CALL) do |created|
            parked = created
            created.await_input!({ "who" => { method: "elicitation/create" } })
            TaskManager::AWAITING_INPUT
          end
        end

        Timeout.timeout(10) { entered.pop }
        cancelling = ::Thread.new { @manager.cancel_task(task_id: parked.task_id) }

        # The cancellation is recorded at once, and its announcement waits for the one that is being sent:
        # the thread goes to sleep on it. Without the wait it would announce and end, however late it ran.
        # This manager shares no task store, so nothing else on the way puts the thread to sleep.
        Timeout.timeout(10) { sleep(0.001) while cancelling.status == "run" }

        assert_equal "sleep", cancelling.status
        assert_predicate parked, :cancelled?
        assert_empty sent

        gate << true
        [parking, cancelling].each { |thread| assert thread.join(10) }
        assert_equal [Task::STATUS_INPUT_REQUIRED, Task::STATUS_CANCELLED], Array.new(sent.size) { sent.pop }
      ensure
        gate << true
        [parking, cancelling].compact.each { |thread| thread.join(10) }
      end

      test "a callback that announces the task again does not wait for itself" do
        statuses = []
        manager = @manager
        @manager.on_status_change do |changed|
          statuses << changed.status
          manager.cancel_task(task_id: changed.task_id) if changed.status == Task::STATUS_INPUT_REQUIRED
        end

        task = Timeout.timeout(10) do
          @manager.create_task(method: Methods::TOOLS_CALL) do |created|
            created.await_input!({ "who" => { method: "elicitation/create" } })
            TaskManager::AWAITING_INPUT
          end
        end

        assert_equal Task::STATUS_CANCELLED, task.status
        assert_equal [Task::STATUS_INPUT_REQUIRED, Task::STATUS_CANCELLED], statuses
      end

      test "a status change is still recorded when the callback and the reporter raise" do
        manager = TaskManager.new(
          executor: TaskExecutor::Synchronous.new,
          exception_reporter: ->(_exception, _context) { raise "reporter is down" },
        )
        manager.on_status_change { |_task| raise "subscriber is gone" }

        task = manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } }

        assert_equal Task::STATUS_COMPLETED, task.status
      end

      test "a running task that expires emits its cancellation" do
        changes = []
        executor = Class.new(TaskExecutor) { def execute(&block); end }.new
        manager = TaskManager.new(executor: executor, ttl_ms: 5)
        manager.on_status_change { |changed| changes << [changed.task_id, changed.status] }
        stale = manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } }
        sleep 0.05

        assert_raises(TaskManager::TaskNotFound) { manager.get_task(task_id: stale.task_id) }

        assert_equal [[stale.task_id, Task::STATUS_CANCELLED]], changes
      end

      test "expired tasks are all stopped and forgotten before the first is announced" do
        executor = Class.new(TaskExecutor) { def execute(&block); end }.new
        manager = TaskManager.new(executor: executor, ttl_ms: 5)
        stale = Array.new(3) { manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } } }
        seen = []
        manager.on_status_change do |_task|
          seen << [stale.map(&:cancelled?), manager.instance_variable_get(:@works).size]
          raise AbstractMethodError, "the subscriber is broken"
        end
        sleep 0.05

        assert_raises(TaskManager::TaskNotFound) { manager.get_task(task_id: stale.first.task_id) }

        # Each announcement, the first included, sees all three already stopped and no work block left,
        # and a callback that raises does not keep the others from being announced.
        assert_equal [[[true, true, true], 0]] * 3, seen
      end

      test "a task whose work could not be scheduled is announced as failed" do
        executor = Class.new(TaskExecutor) do
          def execute(&block)
            raise ThreadError, "can't create Thread"
          end
        end.new
        manager = TaskManager.new(executor: executor)
        changes = []
        manager.on_status_change { |changed| changes << changed.status }

        manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } }

        assert_equal [Task::STATUS_FAILED], changes
        assert_empty manager.instance_variable_get(:@works)
      end

      test "a cancellation that loses to a completion emits no second status change" do
        changes = []
        @manager.on_status_change { |changed| changes << changed.status }
        task = @manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } }

        @manager.cancel_task(task_id: task.task_id)

        assert_equal [Task::STATUS_COMPLETED], changes
      end

      test "a task is found by its owner only" do
        alice = ["https://as.example", "alice", "app"]
        bob = ["https://as.example", "bob", "app"]
        task = @manager.create_task(method: Methods::TOOLS_CALL, owner: alice) { |_task| { content: [] } }

        assert_same task, @manager.get_task(task_id: task.task_id, owner: alice)
        [bob, nil].each do |other|
          error = assert_raises(TaskManager::TaskNotFound) { @manager.get_task(task_id: task.task_id, owner: other) }
          assert_equal "Task not found: #{task.task_id}", error.message
          assert_raises(TaskManager::TaskNotFound) { @manager.cancel_task(task_id: task.task_id, owner: other) }
        end
      end

      test "a task created without an owner is not found by an authenticated principal" do
        task = @manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } }

        assert_same task, @manager.get_task(task_id: task.task_id)
        assert_raises(TaskManager::TaskNotFound) do
          @manager.get_task(task_id: task.task_id, owner: ["https://as.example", "alice", "app"])
        end
      end

      test "create_task refuses a task beyond max_tasks" do
        manager = TaskManager.new(executor: TaskExecutor::Synchronous.new, max_tasks: 2)
        2.times { manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } } }
        ran = false

        assert_raises(TaskManager::CapacityExceeded) do
          manager.create_task(method: Methods::TOOLS_CALL) { |_task| ran = true }
        end
        refute ran
      end

      test "create_task drops expired tasks nobody polled and asks a running one to stop" do
        store = TaskRegistry::InMemory.new
        executor = Class.new(TaskExecutor) { def execute(&block); end }.new
        # The executor never runs the work, so the first task's work stays scheduled next to the second's.
        manager = TaskManager.new(store: store, executor: executor, ttl_ms: 5, max_tasks: 2)
        stale = manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } }
        sleep 0.05

        fresh = manager.create_task(method: Methods::TOOLS_CALL) { |_task| { content: [] } }

        assert_equal 1, store.size
        assert_same fresh, store.find(fresh.task_id)
        assert_predicate stale, :cancelled?
      end

      test "create_task keeps the error code of code-bearing exceptions" do
        error = Server::RequestHandlerError.new(
          "bad params",
          nil,
          error_type: :invalid_params,
          error_code: JsonRpcHandler::ErrorCode::INVALID_PARAMS,
        )
        task = @manager.create_task(method: Methods::TOOLS_CALL) { |_task| raise error }

        assert_equal Task::STATUS_FAILED, task.status
        assert_equal(-32602, task.error[:code])
      end

      test "create_task reports the work exception" do
        reported = []
        manager = TaskManager.new(
          executor: TaskExecutor::Synchronous.new,
          exception_reporter: ->(exception, context) { reported << [exception, context] },
        )
        task = manager.create_task(method: Methods::TOOLS_CALL) { |_task| raise "boom" }

        assert_equal 1, reported.size
        assert_equal Task::STATUS_FAILED, task.status
        assert_equal "boom", reported.first.first.message
        assert_equal task.task_id, reported.first.last[:task_id]
      end

      test "a tool result with isError true still completes the task" do
        result = { content: [{ type: "text", text: "bad" }], isError: true }
        task = @manager.create_task(method: Methods::TOOLS_CALL) { |_task| result }

        assert_equal Task::STATUS_COMPLETED, task.status
        assert_equal result, task.result
      end

      test "get_task raises TaskNotFound for unknown ids" do
        assert_raises(TaskManager::TaskNotFound) do
          @manager.get_task(task_id: "missing")
        end
      end

      test "get_task rejects non-string task ids" do
        assert_raises(TaskManager::InvalidTaskRequest) do
          @manager.get_task(task_id: 123)
        end
      end

      test "get_task raises TaskNotFound once the ttl elapsed" do
        manager = TaskManager.new(executor: TaskExecutor::Synchronous.new, ttl_ms: 5)
        task = manager.create_task(method: Methods::TOOLS_CALL) { |_task| {} }

        sleep 0.05

        assert_raises(TaskManager::TaskNotFound) do
          manager.get_task(task_id: task.task_id)
        end
      end

      test "cancel_task on an already-terminal task is a no-op" do
        task = @manager.create_task(method: Methods::TOOLS_CALL) { |_t| { content: [] } }

        cancelled = @manager.cancel_task(task_id: task.task_id)
        assert_same task, cancelled
        assert_equal Task::STATUS_COMPLETED, task.status
      end

      test "cancel_task raises TaskNotFound for unknown ids" do
        assert_raises(TaskManager::TaskNotFound) do
          @manager.cancel_task(task_id: "missing")
        end
      end

      test "update_task re-runs the work with the accumulated responses" do
        runs = []
        task = @manager.create_task(method: Methods::TOOLS_CALL) do |t|
          responses = t.input_responses_snapshot
          runs << responses
          unless responses
            t.await_input!("who" => { method: "elicitation/create" })
            next TaskManager::AWAITING_INPUT
          end

          { content: [{ type: "text", text: responses.dig("who", :name) }] }
        end

        assert_equal Task::STATUS_INPUT_REQUIRED, task.status

        @manager.update_task(task_id: task.task_id, input_responses: { "who" => { name: "Koichi" } })

        assert_equal Task::STATUS_COMPLETED, task.status
        assert_equal "Koichi", task.result.dig(:content, 0, :text)
        assert_equal [nil, { "who" => { name: "Koichi" } }], runs
      end

      test "update_task keeps the task parked on a partial response set" do
        task = @manager.create_task(method: Methods::TOOLS_CALL) do |t|
          if t.input_responses_snapshot
            { content: [] }
          else
            t.await_input!(
              "first" => { method: "elicitation/create" },
              "second" => { method: "elicitation/create" },
            )
            TaskManager::AWAITING_INPUT
          end
        end

        @manager.update_task(task_id: task.task_id, input_responses: { "first" => { action: "accept" } })
        assert_equal Task::STATUS_INPUT_REQUIRED, task.status

        @manager.update_task(task_id: task.task_id, input_responses: { "second" => { action: "accept" } })
        assert_equal Task::STATUS_COMPLETED, task.status
      end

      test "update_task is a no-op acknowledgement outside input_required" do
        task = @manager.create_task(method: Methods::TOOLS_CALL) { |_t| { content: [] } }

        updated = @manager.update_task(task_id: task.task_id, input_responses: { "any" => {} })
        assert_same task, updated
        assert_equal Task::STATUS_COMPLETED, task.status
      end

      test "update_task raises TaskNotFound for unknown ids" do
        assert_raises(TaskManager::TaskNotFound) do
          @manager.update_task(task_id: "missing", input_responses: {})
        end
      end

      test "on_status_change fires for park, resume, and completion" do
        statuses = []
        @manager.on_status_change { |task| statuses << task.status }

        task = @manager.create_task(method: Methods::TOOLS_CALL) do |t|
          if t.input_responses_snapshot
            { content: [] }
          else
            t.await_input!("who" => { method: "elicitation/create" })
            TaskManager::AWAITING_INPUT
          end
        end

        @manager.update_task(task_id: task.task_id, input_responses: { "who" => { action: "accept" } })

        assert_equal [Task::STATUS_INPUT_REQUIRED, Task::STATUS_WORKING, Task::STATUS_COMPLETED], statuses
      end

      test "on_status_change fires on cancellation and failure" do
        statuses = []
        @manager.on_status_change { |task| statuses << task.status }

        @manager.create_task(method: Methods::TOOLS_CALL) { |_t| raise "boom" }

        parked = @manager.create_task(method: Methods::TOOLS_CALL) do |t|
          t.await_input!("k" => { method: "elicitation/create" })
          TaskManager::AWAITING_INPUT
        end
        @manager.cancel_task(task_id: parked.task_id)

        assert_equal [Task::STATUS_FAILED, Task::STATUS_INPUT_REQUIRED, Task::STATUS_CANCELLED], statuses
      end

      test "an on_status_change callback that raises is reported and does not break the task" do
        reported = []
        manager = TaskManager.new(
          executor: TaskExecutor::Synchronous.new,
          exception_reporter: ->(exception, context) { reported << [exception, context] },
        )
        manager.on_status_change { |_task| raise "listener boom" }

        task = manager.create_task(method: Methods::TOOLS_CALL) { |_t| { content: [] } }

        assert_equal Task::STATUS_COMPLETED, task.status
        assert_equal 1, reported.size
        assert_equal "listener boom", reported.first.first.message
      end

      test "cancel_task flips cooperative flag and transitions cancelled with async executor" do
        manager = TaskManager.new(executor: TaskExecutor::Thread.new)

        gate = Queue.new
        started = Queue.new

        task = manager.create_task(method: Methods::TOOLS_CALL) do |_t|
          started << :ok
          gate.pop
          { content: [] }
        end

        started.pop

        cancelled = manager.cancel_task(task_id: task.task_id)
        assert_equal Task::STATUS_CANCELLED, cancelled.status
        assert task.cancelled?

        gate << :go
        # allow the executor thread to finish
        sleep 0.05

        # Terminal state must stick even if worker completes afterwards.
        assert_equal Task::STATUS_CANCELLED, task.status
      end
    end
  end
end
