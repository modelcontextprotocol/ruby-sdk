# frozen_string_literal: true

require "test_helper"

module MCP
  # Requests for a task that reach a process other than the one that runs it, handed over the subscription bus.
  # Two servers that share a task store and a bus stand in for two processes.
  class ServerTaskBusTest < ActiveSupport::TestCase
    CAPABILITIES = { extensions: { Tasks::EXTENSION_ID => {} }, elicitation: { form: {} } }.freeze

    class Store
      attr_reader :records

      def initialize
        @records = {}
      end

      def write(task_id, record, expires_in:)
        @records[task_id] = record
      end

      def read(task_id)
        @records[task_id]
      end

      def delete(task_id)
        @records.delete(task_id)
      end
    end

    # A bus that keeps what was published and can be made to fail, standing in for a broker.
    class RecordingBus < Server::SubscriptionBus
      attr_reader :published
      attr_accessor :failing

      def initialize
        super
        @published = []
        @failing = false
      end

      def publish(event)
        raise IOError, "the broker is down" if failing

        @published << event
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
      @bus = RecordingBus.new
      @reported = []
      @transports = []
      @executor = GatedExecutor.new
      @first = build_server(executor: @executor)
      @second = build_server
    end

    teardown do
      @transports.each(&:close)
    end

    test "tasks/cancel that reaches another server cancels the task where it runs" do
      task_id = @first.handle(tool_call).dig(:result, :taskId)

      result = @second.handle(tasks_request(Methods::TASKS_CANCEL, task_id: task_id))[:result]

      assert_equal({ resultType: "complete" }, result)
      assert_equal "cancelled", @first.handle(tasks_request(Methods::TASKS_GET, task_id: task_id)).dig(:result, :status)
      assert_equal "cancelled", @second.handle(tasks_request(Methods::TASKS_GET, task_id: task_id)).dig(:result, :status)
      @executor.run!
      assert_equal "cancelled", @first.handle(tasks_request(Methods::TASKS_GET, task_id: task_id)).dig(:result, :status)
    end

    test "tasks/update that reaches another server delivers the answers where the tool waits" do
      first = build_server(tools: [greeting_tool])
      task_id = first.handle(tool_call(name: "greeter")).dig(:result, :taskId)
      assert_equal "input_required", @second.handle(tasks_request(Methods::TASKS_GET, task_id: task_id)).dig(:result, :status)

      result = @second.handle(tasks_update(task_id, { "who" => { action: "accept", content: { name: "Ruby" } } }))[:result]

      assert_equal({ resultType: "complete" }, result)
      finished = @second.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]
      assert_equal "completed", finished[:status]
      assert_equal "Hello, Ruby!", finished.dig(:result, "content", 0, "text")
    end

    test "the answers reach the tool as a request delivers them after a bus carried them as JSON" do
      first = build_server(tools: [greeting_tool])
      task_id = first.handle(tool_call(name: "greeter")).dig(:result, :taskId)
      carried = JSON.parse(JSON.generate({ "who" => { action: "accept", content: { name: "Ruby" } } }))

      @bus.publish(Subscriptions::TaskInputSupplied.new(task_id: task_id, owner: nil, input_responses: carried))

      finished = first.handle(tasks_request(Methods::TASKS_GET, task_id: task_id))[:result]
      assert_equal "Hello, Ruby!", finished.dig(:result, :content, 0, :text)
    end

    test "a request of another principal is refused where it arrives and never reaches the bus" do
      alice = access_token(subject: "alice")
      task_id = @first.handle(tool_call, auth_info: alice).dig(:result, :taskId)

      [Methods::TASKS_CANCEL, Methods::TASKS_GET].each do |method|
        error = @second.handle(tasks_request(method, task_id: task_id), auth_info: access_token(subject: "bob"))[:error]

        assert_equal(-32602, error[:code])
      end
      error = @second.handle(tasks_update(task_id, { "who" => { action: "accept" } }), auth_info: access_token(subject: "bob"))[:error]

      assert_equal(-32602, error[:code])
      assert_empty(@bus.published.grep(Subscriptions::TaskRequest))
      assert_equal "working", @first.handle(tasks_request(Methods::TASKS_GET, task_id: task_id), auth_info: alice).dig(:result, :status)
    end

    test "a request on the bus that names another owner than the task has is ignored where the task runs" do
      alice = access_token(subject: "alice")
      task_id = @first.handle(tool_call, auth_info: alice).dig(:result, :taskId)

      [nil, ["https://as.example", "bob", "app"], ["https://other.example", "alice", "app"]].each do |owner|
        @bus.publish(Subscriptions::TaskCancelRequested.new(task_id: task_id, owner: owner))
      end

      assert_equal "working", @first.handle(tasks_request(Methods::TASKS_GET, task_id: task_id), auth_info: alice).dig(:result, :status)

      @bus.publish(Subscriptions::TaskCancelRequested.new(task_id: task_id, owner: ["https://as.example", "alice", "app"]))

      assert_equal "cancelled", @first.handle(tasks_request(Methods::TASKS_GET, task_id: task_id), auth_info: alice).dig(:result, :status)
    end

    test "a request for a task no server holds changes nothing" do
      @bus.publish(Subscriptions::TaskCancelRequested.new(task_id: "no-such-task", owner: nil))
      @bus.publish(Subscriptions::TaskInputSupplied.new(task_id: "no-such-task", owner: nil, input_responses: {}))

      assert_empty @reported
    end

    test "a request the bus delivers twice is carried out once" do
      runs = 0
      counting = Tool.define(name: "greeter") do |server_context:|
        runs += 1
        next Tool::Response.new([{ type: "text", text: "done" }]) if server_context.input_response("who")

        Server::InputRequiredResult.new(input_requests: { "who" => { method: Methods::ELICITATION_CREATE, params: {} } })
      end
      first = build_server(tools: [counting])
      task_id = first.handle(tool_call(name: "greeter")).dig(:result, :taskId)
      answers = Subscriptions::TaskInputSupplied.new(task_id: task_id, owner: nil, input_responses: { "who" => { action: "accept" } })
      cancel = Subscriptions::TaskCancelRequested.new(task_id: task_id, owner: nil)

      2.times { @bus.publish(answers) }
      2.times { @bus.publish(cancel) }

      assert_equal 2, runs
      assert_equal "completed", first.handle(tasks_request(Methods::TASKS_GET, task_id: task_id)).dig(:result, :status)
      assert_empty @reported
    end

    test "a listen request stops asking a task store that fails, and reports it once" do
      reads = 0
      @store.define_singleton_method(:read) do |_task_id|
        reads += 1
        raise IOError, "the store is down"
      end

      followed = @second.owned_task_ids(["task-1", "task-2", "task-3"])

      assert_empty followed
      assert_equal 1, reads
      assert_equal ["the store is down"], @reported.map(&:message)
    end

    test "a finished task of another server is not handed any request" do
      task_id = build_server.handle(tool_call).dig(:result, :taskId)

      @second.handle(tasks_request(Methods::TASKS_CANCEL, task_id: task_id))
      @second.handle(tasks_update(task_id, { "who" => { action: "accept" } }))

      assert_empty(@bus.published.grep(Subscriptions::TaskRequest))
    end

    test "without a bus the host passed, a request for a task of another server stays where it arrived" do
      second = build_server(bus: nil)
      first = build_server(tools: [greeting_tool], bus: nil)
      task_id = first.handle(tool_call(name: "greeter")).dig(:result, :taskId)

      update_error = second.handle(tasks_update(task_id, { "who" => { action: "accept" } }))[:error]
      cancel_result = second.handle(tasks_request(Methods::TASKS_CANCEL, task_id: task_id))[:result]

      assert_equal(-32603, update_error[:code])
      assert_equal({ resultType: "complete" }, cancel_result)
      assert_equal "input_required", first.handle(tasks_request(Methods::TASKS_GET, task_id: task_id)).dig(:result, :status)
    end

    test "a closed transport does not act on a request that a listener the bus kept receives" do
      listeners = []
      bus = Object.new
      bus.define_singleton_method(:publish) { |event| listeners.each { |listener| listener.call(event) } }
      bus.define_singleton_method(:subscribe) do |&listener|
        listeners << listener
        proc {}
      end
      closed = build_server(bus: bus, executor: @executor)
      open = build_server(bus: bus, executor: @executor)
      closed_task_id = closed.handle(tool_call).dig(:result, :taskId)
      open_task_id = open.handle(tool_call).dig(:result, :taskId)
      closed.transport.close

      bus.publish(Subscriptions::TaskCancelRequested.new(task_id: closed_task_id, owner: nil))
      bus.publish(Subscriptions::TaskCancelRequested.new(task_id: open_task_id, owner: nil))

      assert_equal "working", closed.handle(tasks_request(Methods::TASKS_GET, task_id: closed_task_id)).dig(:result, :status)
      assert_equal "cancelled", open.handle(tasks_request(Methods::TASKS_GET, task_id: open_task_id)).dig(:result, :status)
    end

    test "tasks/update is refused when the bus cannot take the answers, and the failure is reported" do
      first = build_server(tools: [greeting_tool])
      task_id = first.handle(tool_call(name: "greeter")).dig(:result, :taskId)
      @bus.failing = true

      error = @second.handle(tasks_update(task_id, { "who" => { action: "accept" } }))[:error]

      assert_equal(-32603, error[:code])
      assert_includes @reported.map(&:message), "the broker is down"
      @bus.failing = false
      assert_equal "input_required", first.handle(tasks_request(Methods::TASKS_GET, task_id: task_id)).dig(:result, :status)
    end

    test "tasks/cancel is acknowledged when the bus cannot take it, and the failure is reported" do
      task_id = @first.handle(tool_call).dig(:result, :taskId)
      @bus.failing = true

      result = @second.handle(tasks_request(Methods::TASKS_CANCEL, task_id: task_id))[:result]

      assert_equal({ resultType: "complete" }, result)
      assert_includes @reported.map(&:message), "the broker is down"
    end

    private

    def build_server(tools: [echo_tool], bus: @bus, executor: Server::TaskExecutor::Synchronous.new)
      configuration = MCP::Configuration.new
      configuration.exception_reporter = ->(exception, _context) { @reported << exception }
      server = Server.new(
        name: "task_bus_test_server",
        tools: tools,
        configuration: configuration,
        task_augmentation: ->(_request) { true },
        task_store: @store,
        task_executor: executor,
      )
      options = bus ? { subscription_bus: bus } : {}
      transport = Server::Transports::StreamableHTTPTransport.new(server, **options)
      server.transport = transport
      @transports << transport
      server
    end

    def echo_tool
      Tool.define(name: "echo") { |**| Tool::Response.new([{ type: "text", text: "done" }]) }
    end

    def greeting_tool
      Tool.define(name: "greeter") do |server_context:|
        answer = server_context.input_response("who")
        if answer
          Tool::Response.new([{ type: "text", text: "Hello, #{answer.dig(:content, :name)}!" }])
        else
          Server::InputRequiredResult.new(
            input_requests: { "who" => { method: Methods::ELICITATION_CREATE, params: { message: "Who should I greet?" } } },
          )
        end
      end
    end

    def tool_call(name: "echo")
      modern_request(Methods::TOOLS_CALL, { name: name, arguments: {} })
    end

    def access_token(subject:, client_id: "app", issuer: "https://as.example")
      Server::OAuth::AccessToken.new(token: "token-of-#{subject}", client_id: client_id, subject: subject, issuer: issuer)
    end

    def tasks_request(method, task_id:)
      modern_request(method, { taskId: task_id })
    end

    def tasks_update(task_id, input_responses)
      modern_request(Methods::TASKS_UPDATE, { taskId: task_id, inputResponses: input_responses })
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
            "io.modelcontextprotocol/clientCapabilities": CAPABILITIES,
          },
        ),
      }
    end
  end
end
