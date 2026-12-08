# frozen_string_literal: true

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "mcp"
require "json"

# Client example that connects to Floo, a remote Streamable HTTP MCP server.
#
# Floo - build and run production web apps with your agent: hosting, Postgres, auth,
# scheduled jobs and storage, managed through MCP. Its MCP server is live at
# https://api.getfloo.com/mcp and authenticates with a Floo API key sent as a
# Bearer token (Floo also supports OAuth; see https://getfloo.com/docs/guides/mcp).
#
# Usage:
#   FLOO_KEY=your-floo-api-key ruby examples/floo_client.rb
#
# Get a key from your Floo account and export it as FLOO_KEY before running.

SERVER_URL = "https://api.getfloo.com/mcp"

floo_key = ENV.fetch("FLOO_KEY", nil)
if floo_key.nil? || floo_key.empty?
  warn "Set FLOO_KEY to your Floo API key first: FLOO_KEY=your-floo-api-key ruby examples/floo_client.rb"
  exit 1
end

transport = MCP::Client::HTTP.new(
  url: SERVER_URL,
  headers: { "Authorization" => "Bearer #{floo_key}" },
)
client = MCP::Client.new(transport: transport)

begin
  puts <<~MESSAGE
    MCP Floo Client
    Connecting to Floo at #{SERVER_URL}
    #{"=" * 60}
  MESSAGE

  # Perform the MCP initialization handshake before sending any requests.
  # The default `mode: :auto` adopts the lifecycle the server supports.
  client.connect(client_info: { name: "floo-client", version: "1.0" })

  # List available tools (Floo exposes tools such as `list_orgs`, `list_apps`,
  # `create_app`, `plan_deploy`, `list_deploys`, `get_logs`, and `set_env_var`).
  puts "=== Listing tools ==="
  tools = client.tools
  tools.each do |tool|
    puts "  Tool: #{tool.name} - #{tool.description}"
  end

  # Call a read-only tool to show a real round trip against Floo.
  puts "\n=== Calling tool: list_orgs ==="
  tool = tools.find { |t| t.name == "list_orgs" }
  if tool
    response = client.call_tool(tool: tool, arguments: {})
    puts "  Response: #{JSON.pretty_generate(response.dig("result", "content"))}"
  else
    puts "  list_orgs tool not available on this server"
  end
rescue => e
  puts "Error: #{e.message}"
  puts e.backtrace.first(5).join("\n")
ensure
  transport.close if transport.connected?
end
