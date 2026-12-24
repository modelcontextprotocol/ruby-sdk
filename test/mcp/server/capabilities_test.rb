# frozen_string_literal: true

require "test_helper"

module MCP
  class Server
    class CapabilitiesTest < ActiveSupport::TestCase
      test "to_h omits everything by default" do
        assert_empty(Capabilities.new.to_h)
      end

      test "constructor reads a capabilities hash with String keys like one with Symbol keys" do
        capabilities = Capabilities.new(
          "completions" => {},
          "experimental" => { "feature" => true },
          "extensions" => { "com.example/feature" => {} },
          "logging" => {},
          "prompts" => { "listChanged" => true },
          "resources" => { "listChanged" => true, "subscribe" => true },
          "tools" => { "listChanged" => true },
        )

        assert_equal(
          {
            completions: {},
            experimental: { "feature" => true },
            extensions: { "com.example/feature" => {} },
            logging: {},
            prompts: { listChanged: true },
            resources: { listChanged: true, subscribe: true },
            tools: { listChanged: true },
          },
          capabilities.to_h,
        )
      end

      test "constructor declares no capability whose value is nil or false" do
        assert_empty(Capabilities.new("tools" => false, prompts: false, "resources" => false, logging: false, completions: false).to_h)
        assert_empty(Capabilities.new("tools" => nil, prompts: nil, "resources" => nil, logging: nil, completions: nil).to_h)
        assert_equal({ experimental: {}, extensions: {} }, Capabilities.new(experimental: nil, "extensions" => nil).to_h)
        assert_equal({ experimental: {}, extensions: {} }, Capabilities.new(experimental: false, "extensions" => false).to_h)
      end

      test "constructor reads no default of the Hash for a member that is not given" do
        given = Hash.new { |hash, key| hash[key] = {} }

        assert_empty(Capabilities.new(given).to_h)
        assert_empty(given)
        assert_equal({ tools: { listChanged: true } }, Capabilities.new(tools: Hash.new { |_, key| key == :listChanged }).to_h)
      end

      test "constructor reads the Symbol key where a Hash holds both keys of one name" do
        assert_equal({ tools: { listChanged: true } }, Capabilities.new(tools: { listChanged: true }, "tools" => {}).to_h)
        assert_equal({ tools: { listChanged: true } }, Capabilities.new("tools" => {}, tools: { listChanged: true }).to_h)
        assert_equal({ tools: { listChanged: true } }, Capabilities.new(tools: Hash.new(true)).to_h)
      end

      test "constructor refuses a prompts, resources or tools capability that is not a Hash, naming it" do
        [:prompts, :resources, :tools].each do |name|
          [name, name.to_s].each do |key|
            [true, "yes", [], Object.new].each do |value|
              error = assert_raises(ArgumentError) { Capabilities.new(key => value) }

              assert_equal("The `#{name}` capability must be a Hash (got #{value.class}).", error.message)
            end
          end
        end
      end

      test "a server built from capabilities with String keys serves the methods they declare" do
        tool = Tool.define(name: "t") { |**| Tool::Response.new([]) }
        server = MCP::Server.new(name: "test_server", tools: [tool], capabilities: Capabilities.new("tools" => {}))

        response = server.handle({ jsonrpc: "2.0", id: 1, method: "tools/list" })

        assert_equal(["t"], response.dig(:result, :tools).map { |listed| listed[:name] })
      end

      test "constructor accepts a capabilities hash" do
        capabilities = Capabilities.new(
          completions: {},
          logging: {},
          prompts: { listChanged: true },
          resources: { listChanged: true, subscribe: true },
          tools: { listChanged: true },
        )

        assert_equal(
          {
            completions: {},
            logging: {},
            prompts: { listChanged: true },
            resources: { listChanged: true, subscribe: true },
            tools: { listChanged: true },
          },
          capabilities.to_h,
        )
      end

      test "constructor accepts extensions" do
        capabilities = Capabilities.new(
          tools: {},
          extensions: { "com.example/feature" => { enabled: true } },
        )

        assert_equal({ "com.example/feature" => { enabled: true } }, capabilities.to_h[:extensions])
      end

      test "support_extensions merges repeated declarations" do
        capabilities = Capabilities.new
        capabilities.support_extensions("com.example/feature" => { enabled: true })
        capabilities.support_extensions("io.modelcontextprotocol/tasks" => {})

        assert_equal(
          { "com.example/feature" => { enabled: true }, "io.modelcontextprotocol/tasks" => {} },
          capabilities.to_h[:extensions],
        )
      end

      test "support_extensions with no arguments declares an empty extensions object" do
        capabilities = Capabilities.new
        capabilities.support_extensions

        assert_equal({}, capabilities.to_h[:extensions])
      end

      test "support_extensions tolerates nil" do
        capabilities = Capabilities.new(extensions: nil)

        assert_equal({}, capabilities.to_h[:extensions])
      end

      test "to_h omits extensions when never declared" do
        refute(Capabilities.new(tools: {}).to_h.key?(:extensions))
      end
    end
  end
end
