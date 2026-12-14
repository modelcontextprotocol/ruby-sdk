# frozen_string_literal: true

require "test_helper"
require "open3"
require "rbconfig"

module MCP
  class SubscriptionsTest < ActiveSupport::TestCase
    test "the module resolves right after require mcp, before any server file is loaded" do
      # A custom bus restores events from its broker, typically at boot before the transport exists,
      # so the constant must autoload on its own rather than as a side effect of loading the bus.
      lib = File.expand_path("../../lib", __dir__)
      script = 'require "mcp"; MCP::Subscriptions::ResourceUpdated.new(uri: "file:///a.txt"); puts "resolved"'

      output, status = Open3.capture2e(RbConfig.ruby, "-I", lib, "-e", script)

      assert_predicate status, :success?, output
      assert_includes output, "resolved"
    end

    test "list-changed events compare by class" do
      assert_equal Subscriptions::ToolsListChanged.new, Subscriptions::ToolsListChanged.new
      refute_equal Subscriptions::ToolsListChanged.new, Subscriptions::PromptsListChanged.new
      assert_equal Subscriptions::ToolsListChanged.new.hash, Subscriptions::ToolsListChanged.new.hash
      assert_predicate Subscriptions::ToolsListChanged.new, :frozen?
    end

    test "resource-updated events compare by URI and validate it" do
      updated = Subscriptions::ResourceUpdated.new(uri: "file:///a.txt")

      assert_equal "file:///a.txt", updated.uri
      assert_predicate updated, :frozen?
      assert_equal Subscriptions::ResourceUpdated.new(uri: "file:///a.txt"), updated
      refute_equal Subscriptions::ResourceUpdated.new(uri: "file:///b.txt"), updated
      assert_raises(ArgumentError) { Subscriptions::ResourceUpdated.new(uri: nil) }
    end

    test "event_from_wire decodes the four change notifications" do
      assert_equal Subscriptions::ToolsListChanged.new, Subscriptions.event_from_wire("notifications/tools/list_changed", nil)
      assert_equal Subscriptions::PromptsListChanged.new, Subscriptions.event_from_wire("notifications/prompts/list_changed", nil)
      assert_equal Subscriptions::ResourcesListChanged.new, Subscriptions.event_from_wire("notifications/resources/list_changed", nil)
      assert_equal(
        Subscriptions::ResourceUpdated.new(uri: "file:///a.txt"), Subscriptions.event_from_wire("notifications/resources/updated", { uri: "file:///a.txt" })
      )
    end

    test "event_from_wire accepts string params keys" do
      assert_equal(
        Subscriptions::ResourceUpdated.new(uri: "file:///a.txt"), Subscriptions.event_from_wire("notifications/resources/updated", { "uri" => "file:///a.txt" })
      )
    end

    test "event_from_wire returns nil for other methods and malformed params" do
      assert_nil Subscriptions.event_from_wire("notifications/progress", { progress: 1 })
      assert_nil Subscriptions.event_from_wire("notifications/resources/updated", nil)
      assert_nil Subscriptions.event_from_wire("notifications/resources/updated", { uri: 42 })
    end

    test "event_from_wire decodes notifications/tasks into the status of the task" do
      task = { taskId: "task-1", status: "completed", result: { content: [] } }

      event = Subscriptions.event_from_wire(Methods::NOTIFICATIONS_TASKS, task)

      assert_instance_of Subscriptions::TaskStatusChanged, event
      assert_equal "task-1", event.task_id
      assert_equal task, event.task
      assert_equal "task-1", Subscriptions::TaskStatusChanged.new(task: { "taskId" => "task-1" }).task_id
      assert_nil Subscriptions.event_from_wire(Methods::NOTIFICATIONS_TASKS, { status: "working" })
      assert_nil Subscriptions.event_from_wire(Methods::NOTIFICATIONS_TASKS, nil)
    end

    test "a task status needs a Hash with a String taskId" do
      [nil, "task-1", {}, { taskId: 1 }].each do |task|
        assert_raises(ArgumentError) { Subscriptions::TaskStatusChanged.new(task: task) }
      end
    end

    test "a task request names its task and the owner it was checked against" do
      owner = ["https://as.example", "alice", nil]
      cancel = Subscriptions::TaskCancelRequested.new(task_id: "task-1", owner: owner)
      input = Subscriptions::TaskInputSupplied.new(task_id: "task-1", owner: nil, input_responses: { "who" => {} })

      assert_kind_of Subscriptions::TaskRequest, cancel
      assert_kind_of Subscriptions::TaskRequest, input
      assert_equal owner, cancel.owner
      assert_predicate cancel.owner, :frozen?
      assert_equal({ "who" => {} }, input.input_responses)
      assert_equal cancel, Subscriptions::TaskCancelRequested.new(task_id: "task-1", owner: owner.dup)
      refute_equal cancel, Subscriptions::TaskCancelRequested.new(task_id: "task-1", owner: nil)
      refute_equal cancel, Subscriptions::TaskInputSupplied.new(task_id: "task-1", owner: owner, input_responses: {})
    end

    test "a task request refuses an owner or a task id it could not be checked against" do
      assert_raises(ArgumentError) { Subscriptions::TaskCancelRequested.new(task_id: nil, owner: nil) }
      [Object.new, "alice", ["alice", 1]].each do |owner|
        assert_raises(ArgumentError) { Subscriptions::TaskCancelRequested.new(task_id: "task-1", owner: owner) }
      end
      assert_raises(ArgumentError) { Subscriptions::TaskInputSupplied.new(task_id: "task-1", owner: nil, input_responses: "answers") }
    end
  end
end
