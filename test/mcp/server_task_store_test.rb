# frozen_string_literal: true

require "test_helper"

module MCP
  # The `task_store:` of a server: the records it writes for its tasks, and what another server reads from them.
  # Two servers that share one store stand in for two processes.
  class ServerTaskStoreTest < ActiveSupport::TestCase
    TASKS_CAPABILITY = { extensions: { Tasks::EXTENSION_ID => {} }, elicitation: { form: {} } }.freeze

    class Store
      attr_reader :records, :expirations
      attr_accessor :failing, :failing_after_write

      def initialize
        @records = {}
        @expirations = {}
        @failing = false
      end

      def write(task_id, record, expires_in:)
        raise IOError, "the store is down" if failing

        @records[task_id] = record
        @expirations[task_id] = expires_in
        raise IOError, "the acknowledgement was lost" if failing_after_write
      end

      def read(task_id)
        @records[task_id]
      end

      def delete(task_id)
        @records.delete(task_id)
      end
    end

    # Holds every write after the first until the test lets it go.
    class SlowStore < Store
      attr_reader :entered, :release

      def initialize
        super
        @entered = Queue.new
        @release = Queue.new
        @writes = 0
      end

      def write(task_id, record, expires_in:)
        if (@writes += 1) > 1
          @entered << true
          @release.pop
        end
        super
      end
    end

    # Runs each work block on demand, keeping tasks in `working` until the test releases them.
    class GatedExecutor < Server::TaskExecutor
      def initialize
        super
        @blocks = Queue.new
      end

      def execute(&block)
        @blocks << block
      end

      def run!
        @blocks.pop.call until @blocks.empty?
      end
    end

    setup do
      @store = Store.new
      @reported = []
      @echo_tool = Tool.define(
        name: "echo",
        input_schema: { properties: { text: { type: "string" } }, required: ["text"] },
      ) do |text:, server_context: nil|
        server_context&.task&.update_status_message("echoing")
        Tool::Response.new([{ type: "text", text: text }])
      end
      @first = build_server
      @second = build_server
    end

    test "another server answers tasks/get for a task from its record" do
      task_id = @first.handle(tool_call(text: "hello")).dig(:result, :taskId)

      here = @first.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]
      there = @second.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]

      assert_equal "completed", there[:status]
      assert_equal "echoing", there[:statusMessage]
      assert_equal "hello", there.dig(:result, "content", 0, "text")
      assert_equal JSON.parse(JSON.generate(here)), JSON.parse(JSON.generate(there))
    end

    test "the record is written before the CreateTaskResult returns and again after each change" do
      executor = GatedExecutor.new
      first = build_server(executor: executor)

      task_id = first.handle(tool_call(text: "later")).dig(:result, :taskId)
      assert_equal "working", @second.handle(tasks_request(Methods::TASKS_GET, task_id: task_id)).dig(:result, :status)

      executor.run!
      assert_equal "completed", @second.handle(tasks_request(Methods::TASKS_GET, task_id: task_id)).dig(:result, :status)
    end

    test "a status message a tool publishes reaches the record while the tool runs" do
      store = @store
      seen = []
      tool = Tool.define(name: "reporter") do |server_context:|
        server_context.task.update_status_message("halfway")
        seen << JSON.parse(store.read(server_context.task.task_id)).dig("task", "statusMessage")
        Tool::Response.new([{ type: "text", text: "done" }])
      end

      build_server(tools: [tool]).handle(tool_call(name: "reporter", arguments: {}))

      assert_equal ["halfway"], seen
    end

    test "a record is served to the principal that created the task only" do
      alice = access_token(subject: "alice")
      task_id = @first.handle(tool_call(text: "private"), auth_info: alice).dig(:result, :taskId)
      unknown = @second.handle(tasks_request(Methods::TASKS_GET, task_id: "no-such-task"), auth_info: alice)[:error]

      others = [
        access_token(subject: "bob"),
        access_token(subject: "alice", client_id: "other-app"),
        access_token(subject: "alice", issuer: "https://other.example"),
        nil,
      ]
      others.each do |other|
        [Methods::TASKS_GET, Methods::TASKS_CANCEL].each do |method|
          error = @second.handle(tasks_request(method, task_id: task_id), auth_info: other)[:error]

          assert_equal(-32602, error[:code])
          # Indistinguishable from an id that does not exist.
          assert_equal unknown[:message].sub("no-such-task", task_id), error[:message]
        end
      end

      result = @second.handle(tasks_request(Methods::TASKS_GET, task_id: task_id), auth_info: alice)[:result]
      assert_equal "completed", result[:status]
    end

    test "the record of a task created without a token is not served to a token" do
      task_id = @first.handle(tool_call(text: "open")).dig(:result, :taskId)

      error = @second.handle(tasks_request(Methods::TASKS_GET, task_id: task_id), auth_info: access_token(subject: "alice"))[:error]

      assert_equal(-32602, error[:code])
    end

    test "a record that has outlived its retention is not served, whatever the store kept" do
      task_id = @first.handle(tool_call(text: "old")).dig(:result, :taskId)
      record = JSON.parse(@store.records[task_id])
      @store.records[task_id] = JSON.generate(record.merge("expiresAt" => Time.now.to_f - 1))

      error = @second.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:error]

      assert_equal(-32602, error[:code])
    end

    test "what a store returns is served only when it is the record of the task asked for" do
      task_id = @first.handle(tool_call(text: "real")).dig(:result, :taskId)
      record = JSON.parse(@store.records[task_id])
      # Apart from the first, which is the record of another task, each names the task asked for,
      # so it is refused for its own defect.
      renamed = record.merge("task" => record["task"].merge("taskId" => "another-id"))
      bad_records = [
        @store.records[task_id],
        "not json",
        "[]",
        "{}",
        renamed,
        JSON.generate(renamed.merge("task" => renamed["task"].merge("status" => "paused"))),
        JSON.generate(renamed.reject { |key, _value| key == "owner" }),
        JSON.generate(renamed.reject { |key, _value| key == "expiresAt" }),
        JSON.generate(renamed.merge("owner" => ["https://as.example", "alice", "app"])),
        JSON.generate(renamed).sub(/"expiresAt":[^,}]+/, "\"expiresAt\":1e400"),
        JSON.generate(renamed.merge("task" => renamed["task"].merge("result" => 5))),
        JSON.generate(renamed.merge("task" => renamed["task"].merge("status" => "working"))),
        JSON.generate(renamed.merge("task" => renamed["task"].merge("error" => { "code" => -32603 }))),
        JSON.generate(renamed.merge("task" => renamed["task"].merge("ttlMs" => "forever"))),
        JSON.generate(renamed.merge("task" => renamed["task"].reject { |key, _value| key == "createdAt" })),
      ]
      @store.records["another-id"] = JSON.generate(renamed)
      assert_equal "completed", @second.handle(tasks_request(Methods::TASKS_GET, task_id: "another-id")).dig(:result, :status)

      bad_records.each do |bad_record|
        @store.records["another-id"] = bad_record

        error = @second.handle(tasks_request(Methods::TASKS_GET, task_id: "another-id"))[:error]

        assert_equal(-32602, error[:code], "served #{bad_record.inspect}")
      end
    end

    test "tasks/cancel for a task of another server is acknowledged and changes nothing" do
      executor = GatedExecutor.new
      first = build_server(executor: executor)
      task_id = first.handle(tool_call(text: "running")).dig(:result, :taskId)

      result = @second.handle(tasks_request(Methods::TASKS_CANCEL, task_id: task_id))[:result]

      assert_equal({ resultType: "complete" }, result)
      assert_equal "working", first.handle(tasks_request(Methods::TASKS_GET, task_id: task_id)).dig(:result, :status)
      executor.run!
      assert_equal "completed", @second.handle(tasks_request(Methods::TASKS_GET, task_id: task_id)).dig(:result, :status)
    end

    test "another server reports the input a task waits for, and what is left of it after an answer" do
      first = build_server(tools: [asking_tool])
      task_id = first.handle(tool_call(name: "asking", arguments: {})).dig(:result, :taskId)

      parked = @second.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]
      assert_equal "input_required", parked[:status]
      assert_equal ["first", "second"], parked[:inputRequests].keys

      first.handle(tasks_update(task_id, { "first" => { action: "accept" } }))
      left = @second.handle(tasks_request(Methods::TASKS_GET, task_id: task_id)).dig(:result, :inputRequests)
      assert_equal ["second"], left.keys

      first.handle(tasks_update(task_id, { "second" => { action: "accept" } }))
      assert_equal "completed", @second.handle(tasks_request(Methods::TASKS_GET, task_id: task_id)).dig(:result, :status)
    end

    test "tasks/update for a task that another server runs is refused, and the task keeps waiting" do
      first = build_server(tools: [asking_tool])
      task_id = first.handle(tool_call(name: "asking", arguments: {})).dig(:result, :taskId)

      error = @second.handle(tasks_update(task_id, { "first" => { action: "accept" } }))[:error]

      assert_equal(-32603, error[:code])
      assert_match(/another process/, error[:data])
      assert_empty @reported
      waiting = first.handle(tasks_request(Methods::TASKS_GET, task_id: task_id)).dig(:result, :inputRequests)
      assert_equal ["first", "second"], waiting.keys
    end

    test "tasks/update for a finished task of another server is acknowledged" do
      task_id = @first.handle(tool_call(text: "done")).dig(:result, :taskId)

      result = @second.handle(tasks_update(task_id, { "first" => { action: "accept" } }))[:result]

      assert_equal({ resultType: "complete" }, result)
    end

    test "status notifications are honored for a task by the server that runs it only" do
      task_id = @first.handle(tool_call(text: "mine")).dig(:result, :taskId)

      assert_equal [task_id], @first.owned_task_ids([task_id])
      assert_empty @second.owned_task_ids([task_id])
    end

    test "a task whose record cannot be written is not created, and its place is given back" do
      server = build_server(max_tasks: 1)
      @store.failing = true

      result = server.handle(tool_call(text: "now"))[:result]

      assert_equal "complete", result[:resultType]
      assert_equal "now", result.dig(:content, 0, :text)
      assert_equal ["the store is down"], @reported.map(&:message)

      @store.failing = false
      assert_equal "task", server.handle(tool_call(text: "again")).dig(:result, :resultType)
    end

    test "a first write that fails after the store kept the record leaves no record" do
      @store.failing_after_write = true

      result = @first.handle(tool_call(text: "now"))[:result]

      assert_equal "complete", result[:resultType]
      assert_empty @store.records
    end

    test "a task that is gone before its record is written gets no record and leaves no writer" do
      Server::TaskRegistry::InMemory.any_instance.stubs(:find).returns(nil)

      result = @first.handle(tool_call(text: "gone"))[:result]

      assert_equal "task", result[:resultType]
      assert_empty @store.records
      assert_empty @first.instance_variable_get(:@task_manager).instance_variable_get(:@record_writers)
    end

    test "a request that requires a task is refused while its record cannot be written" do
      server = build_server(augmentation: ->(_request) { :required })
      @store.failing = true

      error = server.handle(tool_call(text: "now"))[:error]

      assert_equal(-32603, error[:code])
      assert_empty @store.records
    end

    test "a later record that cannot be written is reported and leaves the task as it is" do
      executor = GatedExecutor.new
      first = build_server(executor: executor)
      task_id = first.handle(tool_call(text: "running")).dig(:result, :taskId)
      @store.failing = true

      executor.run!

      assert_includes @reported.map(&:message), "the store is down"
      assert_equal "completed", first.handle(tasks_request(Methods::TASKS_GET, task_id: task_id)).dig(:result, :status)
      assert_equal "working", @second.handle(tasks_request(Methods::TASKS_GET, task_id: task_id)).dig(:result, :status)
    end

    test "a record is kept for the time the task has left" do
      task_id = build_server(task_ttl_ms: 60_000).handle(tool_call(text: "hi")).dig(:result, :taskId)

      assert_operator @store.expirations[task_id], :>, 0
      assert_operator @store.expirations[task_id], :<=, 60
    end

    test "the record of an expired task is deleted when the task is discarded" do
      task_id = @first.handle(tool_call(text: "old")).dig(:result, :taskId)
      assert @store.records.key?(task_id)
      Server::Task.any_instance.stubs(:expired?).returns(true)

      error = @first.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:error]

      assert_equal(-32602, error[:code])
      refute @store.records.key?(task_id)
    end

    test "a change of a task whose retention has ended deletes the record instead of writing it" do
      executor = GatedExecutor.new
      first = build_server(executor: executor)
      task_id = first.handle(tool_call(text: "late")).dig(:result, :taskId)
      Server::TaskRecord.stubs(:expires_at).returns(Time.now.utc - 1)

      executor.run!

      refute @store.records.key?(task_id)
    end

    test "a write that was waiting when its task was discarded does not bring the record back" do
      store = SlowStore.new
      executor = GatedExecutor.new
      # The tool publishes nothing, so the only write after the first is that of the finished task.
      quiet_tool = Tool.define(name: "quiet") { |**| Tool::Response.new([{ type: "text", text: "done" }]) }
      server = build_server(tools: [quiet_tool], store: store, executor: executor)
      task_id = server.handle(tool_call(name: "quiet", arguments: {})).dig(:result, :taskId)
      writing = Thread.new { executor.run! }
      wait_until { !store.entered.empty? }
      Server::Task.any_instance.stubs(:expired?).returns(true)

      # The task has finished, so discarding it changes nothing about it and only deletes its record,
      # which has to wait for the write in progress instead of being overtaken by it.
      discarding = Thread.new { server.handle(tasks_request(Methods::TASKS_GET, task_id: "another-id")) }
      wait_until { discarding.status == "sleep" || !discarding.alive? }
      store.release << true

      assert writing.join(5), "the write did not finish"
      assert discarding.join(5), "the discard did not finish"
      refute store.records.key?(task_id)
    ensure
      [writing, discarding].compact.each(&:kill)
    end

    test "a store that fails is an internal error for an id of another owner as for an unknown id" do
      alice = access_token(subject: "alice")
      task_id = @first.handle(tool_call(text: "private"), auth_info: alice).dig(:result, :taskId)
      @store.stubs(:read).raises(IOError, "the store is down")

      [task_id, "no-such-task"].each do |id|
        error = @first.handle(tasks_request(Methods::TASKS_GET, task_id: id), auth_info: access_token(subject: "bob"))[:error]

        assert_equal(-32603, error[:code])
      end
    end

    test "a record is served through the members of a task only" do
      task_id = @first.handle(tool_call(text: "plain")).dig(:result, :taskId)
      record = JSON.parse(@store.records[task_id])
      record["task"].merge!("resultType" => "task", "extra" => "smuggled")
      @store.records[task_id] = JSON.generate(record)

      result = @second.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]

      assert_equal "complete", result[:resultType]
      refute result.key?(:extra)
    end

    test "a task keeps an explicit null structured result and fails for a missing one, on every server" do
      tools = [
        Tool.define(name: "explicit", output_schema: { type: "null" }) { |**| Tool::Response.new(structured_content: nil) },
        Tool.define(name: "omitted", output_schema: { type: "null" }) { |**| Tool::Response.new },
      ]
      running, reading = Array.new(2) do
        Server.new(
          name: "task_store_test_server",
          tools: tools,
          configuration: MCP::Configuration.new(validate_tool_call_results: true),
          task_augmentation: ->(_request) { true },
          task_store: @store,
          task_executor: Server::TaskExecutor::Synchronous.new,
        )
      end

      explicit = running.handle(tool_call(name: "explicit", arguments: {})).dig(:result, :taskId)
      omitted = running.handle(tool_call(name: "omitted", arguments: {})).dig(:result, :taskId)

      [running, reading].each do |server|
        task = JSON.parse(JSON.generate(server.handle(tasks_request(Methods::TASKS_GET, task_id: explicit))[:result]))
        assert_equal "completed", task["status"]
        assert task["result"].key?("structuredContent")
        assert_nil task["result"]["structuredContent"]
        assert_equal [{ "type" => "text", "text" => "null" }], task["result"]["content"]

        assert_equal "failed", server.handle(tasks_request(Methods::TASKS_GET, task_id: omitted)).dig(:result, :status)
      end
    end

    test "a task store has to respond to write, read and delete" do
      incomplete = Class.new do
        def write(task_id, record, expires_in:); end

        def delete(task_id); end
      end

      error = assert_raises(ArgumentError) { build_server(store: incomplete.new) }

      assert_match(/`write`, `read` and `delete`/, error.message)
    end

    test "a task store is refused for tasks that are kept without a time limit" do
      error = assert_raises(ArgumentError) { build_server(task_ttl_ms: nil) }

      assert_match(/ttl_ms/, error.message)
    end

    private

    def build_server(
      tools: [@echo_tool],
      store: @store,
      augmentation: ->(_request) { true },
      executor: Server::TaskExecutor::Synchronous.new,
      **options
    )
      configuration = MCP::Configuration.new
      configuration.exception_reporter = ->(exception, _context) { @reported << exception }
      Server.new(
        name: "task_store_test_server",
        tools: tools,
        configuration: configuration,
        task_augmentation: augmentation,
        task_store: store,
        task_executor: executor,
        **options,
      )
    end

    def wait_until
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      until yield
        flunk("the condition was not met in time") if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep(0.005)
      end
    end

    def tool_call(text: nil, name: "echo", arguments: nil)
      arguments ||= { text: text }
      modern_request(Methods::TOOLS_CALL, { name: name, arguments: arguments })
    end

    def access_token(subject:, client_id: "app", issuer: "https://as.example")
      Server::OAuth::AccessToken.new(token: "token-of-#{subject}", client_id: client_id, subject: subject, issuer: issuer)
    end

    def asking_tool
      Tool.define(name: "asking") do |server_context:|
        if server_context.input_response("first") && server_context.input_response("second")
          Tool::Response.new([{ type: "text", text: "done" }])
        else
          Server::InputRequiredResult.new(
            input_requests: {
              "first" => { method: Methods::ELICITATION_CREATE, params: { message: "1?" } },
              "second" => { method: Methods::ELICITATION_CREATE, params: { message: "2?" } },
            },
          )
        end
      end
    end

    def tasks_update(task_id, input_responses)
      modern_request(Methods::TASKS_UPDATE, { taskId: task_id, inputResponses: input_responses })
    end

    def tasks_request(method, task_id:)
      modern_request(method, { taskId: task_id })
    end

    def modern_request(method, params)
      {
        jsonrpc: "2.0",
        method: method,
        id: 1,
        params: params.merge(
          _meta: {
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientInfo": { name: "modern_client", version: "2.0" },
            "io.modelcontextprotocol/clientCapabilities": TASKS_CAPABILITY,
          },
        ),
      }
    end
  end
end
