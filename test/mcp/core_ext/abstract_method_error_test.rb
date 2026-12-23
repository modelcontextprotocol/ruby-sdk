# frozen_string_literal: true

require "test_helper"
require "open3"
require "rbconfig"

module MCP
  class AbstractMethodErrorTest < ActiveSupport::TestCase
    test "AbstractMethodError has the superclass it has in Ruby 4.1" do
      assert_equal ScriptError, AbstractMethodError.superclass
    end

    test "loading the file again leaves a defined AbstractMethodError alone" do
      defined_before = AbstractMethodError

      load File.expand_path("../../../lib/mcp/core_ext/abstract_method_error.rb", __dir__)

      assert_same defined_before, AbstractMethodError
    end

    [
      "mcp/prompt",
      "mcp/resource",
      "mcp/resource_template",
      "mcp/tool",
      "mcp/transport",
      "mcp/server/task_executor",
      "mcp/server/task_registry",
      "mcp/server/oauth/token_verifier",
      "mcp/server/transports/event_store",
    ].each do |feature|
      test "#{feature} brings AbstractMethodError with it when it is required without the rest of the library" do
        output, error, status = run_ruby("require #{feature.inspect}; print AbstractMethodError.superclass")

        assert_predicate status, :success?, error
        assert_equal "ScriptError", output
      end
    end

    test "a top-level AbstractMethodError defined before the library is left alone and is what the methods raise" do
      skip "Ruby defines the class itself" if RUBY_VERSION >= "4.1"

      output, error, status = run_ruby(<<~RUBY)
        class AbstractMethodError < StandardError; end
        require "mcp/tool"
        begin
          Class.new(MCP::Tool).call
        rescue => e
          print e.class, " < ", e.class.superclass
        end
      RUBY

      assert_predicate status, :success?, error
      assert_equal "AbstractMethodError < StandardError", output
    end

    test "a top-level AbstractMethodError with another superclass cannot be defined after the library" do
      output, error, status = run_ruby(<<~RUBY)
        require "mcp/tool"
        begin
          class AbstractMethodError < StandardError; end
        rescue TypeError => e
          print e.message
        end
      RUBY

      assert_predicate status, :success?, error
      assert_equal "superclass mismatch for class AbstractMethodError", output
    end

    transport = Transport.allocate
    registry = Server::TaskRegistry.new
    event_store = Server::Transports::EventStore.new
    {
      "Tool.call" => -> { Class.new(Tool).call },
      "Prompt.template" => -> { Class.new(Prompt).template({}) },
      "Resource.contents" => -> { Class.new(Resource).contents },
      "ResourceTemplate.contents" => -> { Class.new(ResourceTemplate).contents(user_id: "42") },
      "Transport#send_response" => -> { transport.send_response({}) },
      "Transport#open" => -> { transport.open },
      "Transport#close" => -> { transport.close },
      "Transport#send_notification" => -> { transport.send_notification("notifications/message") },
      "Transport#send_request" => -> { transport.send_request("ping") },
      "Server::TaskExecutor#execute" => -> { Server::TaskExecutor.new.execute {} },
      "Server::TaskRegistry#save" => -> { registry.save(nil) },
      "Server::TaskRegistry#find" => -> { registry.find("task") },
      "Server::TaskRegistry#delete" => -> { registry.delete("task") },
      "Server::TaskRegistry#delete_expired" => -> { registry.delete_expired },
      "Server::TaskRegistry#size" => -> { registry.size },
      "Server::Transports::EventStore#store_event" => -> { event_store.store_event("stream", nil) },
      "Server::Transports::EventStore#events_after" => -> { event_store.events_after("event") },
      "Server::OAuth::TokenVerifier#verify" => -> { Server::OAuth::TokenVerifier.new.verify("token") },
    }.each do |name, call|
      test "#{name} raises AbstractMethodError unless implemented" do
        assert_raises(AbstractMethodError, &call)
      end
    end

    private

    def run_ruby(script)
      Open3.capture3(RbConfig.ruby, "-I", File.expand_path("../../../lib", __dir__), "-e", script)
    end
  end
end
