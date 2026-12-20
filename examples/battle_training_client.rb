# frozen_string_literal: true

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "mcp"
require "json"

# Read-only Streamable HTTP client example connecting to the public battle.training MCP server.
# Discovery and read-only tools (get_rules, get_ladder, list_matches, get_bot) require no auth.
# Account write tools (create_bot, upload_version) require an account bearer token and are omitted here.
BATTLE_TRAINING_MCP_URL = "https://api.battle.training/mcp"

def print_tool_text(response)
  text = response.dig("result", "content", 0, "text")
  if text
    puts text
  else
    puts JSON.pretty_generate(response)
  end
end

def main
  transport = MCP::Client::HTTP.new(url: BATTLE_TRAINING_MCP_URL)
  client = MCP::Client.new(transport: transport)

  puts "=== Connecting to #{BATTLE_TRAINING_MCP_URL} ==="
  client.connect(client_info: { name: "ruby-sdk-battle-training-example", version: "1.0" })

  puts "=== Listing available tools ==="
  page = client.list_tools
  page.tools.each do |tool|
    puts "  - #{tool.name}: #{tool.description}"
  end

  puts "=== Calling get_rules (read-only) ==="
  rules_response = client.call_tool(name: "get_rules", arguments: {})
  print_tool_text(rules_response)

  puts "=== Calling get_ladder (arena_1v1, top 5) ==="
  ladder_response = client.call_tool(
    name: "get_ladder",
    arguments: { theater: "arena_1v1", limit: 5 }
  )
  print_tool_text(ladder_response)
rescue MCP::Client::RequestHandlerError => e
  warn("MCP request error: #{e.message}")
  exit(1)
rescue StandardError => e
  warn("Error: #{e.message}")
  exit(1)
ensure
  transport.close if transport&.connected?
end

main
