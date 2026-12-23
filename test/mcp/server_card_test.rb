# frozen_string_literal: true

require "test_helper"

module MCP
  class ServerCardTest < ActiveSupport::TestCase
    test "exposes the Server Card wire vocabulary" do
      assert_equal "https://static.modelcontextprotocol.io/schemas/v1/server-card.schema.json", ServerCard::SCHEMA_URI
      assert_equal "application/mcp-server-card+json", ServerCard::MEDIA_TYPE
      assert_equal "/server-card", ServerCard::RESERVED_PATH_SUFFIX
    end

    test "serializes the smallest card with its schema" do
      card = ServerCard.new(name: "example-org/minimal", version: "1.0.0", description: "Smallest valid card.")

      assert_equal(
        {
          "$schema": ServerCard::SCHEMA_URI,
          name: "example-org/minimal",
          version: "1.0.0",
          description: "Smallest valid card.",
        },
        card.to_h,
      )
      assert_equal card.to_h.to_json, card.to_json
    end

    test "serializes every member under its wire name" do
      card = ServerCard.new(
        name: "com.example/weather",
        version: "2.1.0-alpha",
        description: "Weather forecasts and alerts",
        title: "Weather",
        website_url: "https://example.com/weather",
        repository: { url: "https://github.com/example/weather", source: "github", subfolder: "server", id: "42" },
        icons: [{ src: "https://example.com/icon.png", mime_type: "image/png", sizes: ["48x48"] }],
        remotes: [
          {
            type: "streamable-http",
            url: "https://{tenant}.example.com/mcp",
            headers: [
              {
                name: "Authorization",
                description: "Bearer token.",
                is_required: true,
                is_secret: true,
                value: "Bearer {token}",
                variables: { token: { description: "API token.", is_required: true, is_secret: true } },
              },
            ],
            variables: { tenant: { description: "Tenant subdomain.", is_required: true, default: "default" } },
            supported_protocol_versions: ["2025-11-25", "2026-07-28"],
            extensions_info: { "io.modelcontextprotocol/events" => { webhooks: { egressIpRanges: ["203.0.113.0/24"] } } },
          },
        ],
        meta: { "com.example/region" => "eu" },
      )

      assert_equal(
        {
          "$schema" => ServerCard::SCHEMA_URI,
          "name" => "com.example/weather",
          "version" => "2.1.0-alpha",
          "description" => "Weather forecasts and alerts",
          "title" => "Weather",
          "websiteUrl" => "https://example.com/weather",
          "repository" => { "url" => "https://github.com/example/weather", "source" => "github", "subfolder" => "server", "id" => "42" },
          "icons" => [{ "mimeType" => "image/png", "sizes" => ["48x48"], "src" => "https://example.com/icon.png" }],
          "remotes" => [
            {
              "type" => "streamable-http",
              "url" => "https://{tenant}.example.com/mcp",
              "headers" => [
                {
                  "name" => "Authorization",
                  "description" => "Bearer token.",
                  "isRequired" => true,
                  "isSecret" => true,
                  "value" => "Bearer {token}",
                  "variables" => { "token" => { "description" => "API token.", "isRequired" => true, "isSecret" => true } },
                },
              ],
              "variables" => { "tenant" => { "description" => "Tenant subdomain.", "isRequired" => true, "default" => "default" } },
              "supportedProtocolVersions" => ["2025-11-25", "2026-07-28"],
              "extensionsInfo" => { "io.modelcontextprotocol/events" => { "webhooks" => { "egressIpRanges" => ["203.0.113.0/24"] } } },
            },
          ],
          "_meta" => { "com.example/region" => "eu" },
        },
        JSON.parse(card.to_json),
      )
    end

    test "accepts the camelCase keys of the schema in a remote and its inputs" do
      card = ServerCard.new(
        name: "com.example/weather",
        version: "1.0.0",
        description: "Weather",
        remotes: [
          {
            "type" => "sse",
            "url" => "https://mcp.example.com/sse",
            "headers" => [{ "name" => "X-Region", "isRequired" => false, "choices" => ["eu", "us"], "format" => "string" }],
            "supportedProtocolVersions" => ["2024-11-05"],
            "extensionsInfo" => { "com.example/audit" => {} },
          },
        ],
      )

      assert_equal(
        {
          type: "sse",
          url: "https://mcp.example.com/sse",
          headers: [{ name: "X-Region", isRequired: false, choices: ["eu", "us"], format: "string" }],
          supportedProtocolVersions: ["2024-11-05"],
          extensionsInfo: { "com.example/audit" => {} },
        },
        card.to_h[:remotes].first,
      )
    end

    test "refuses a name that is not a reverse-DNS name with one slash" do
      ["no-slash-in-name", "a/b/c", "com.example/", "/weather", "com example/weather", "a/", nil, :"com.example/weather", "x" * 198 + "/yz"].each do |name|
        assert_raises(ArgumentError, name.inspect) { ServerCard.new(name: name, version: "1.0.0", description: "d") }
      end
    end

    test "refuses a version that is missing, too long, or a range" do
      ["", nil, 1, "x" * 256, "^1.2.3", "~1.2.3", ">=1.2.3", "<2", "=1.0.0", "1.x", "1.*", "1.X.0", "*", "1.2.3 - 2.0.0", "1.2.3 || 2.0.0"].each do |version|
        assert_raises(ArgumentError, version.inspect) { ServerCard.new(name: "com.example/weather", version: version, description: "d") }
      end
      ["1.0.0", "2.1.0-alpha", "2026.12", "v1", "1.0.0+exp.sha.5114f85", "x" * 255].each do |version|
        assert_equal version, ServerCard.new(name: "com.example/weather", version: version, description: "d").version
      end
    end

    test "refuses a description or a title outside 1 to 100 characters" do
      ["", "x" * 101, nil, 1].each do |description|
        assert_raises(ArgumentError, description.inspect) { ServerCard.new(name: "com.example/weather", version: "1.0.0", description: description) }
      end
      ["", "x" * 101, 1].each do |title|
        assert_raises(ArgumentError, title.inspect) { ServerCard.new(name: "com.example/weather", version: "1.0.0", description: "d", title: title) }
      end

      assert_equal "x" * 100, ServerCard.new(name: "com.example/weather", version: "1.0.0", description: "x" * 100).description
    end

    test "refuses a website URL or a repository that the schema does not allow" do
      base = { name: "com.example/weather", version: "1.0.0", description: "d" }

      [
        "example.com",
        "/docs",
        "https://exa mple.com",
        "javascript:alert(1)",
        "data:text/html,x",
        "file:///etc/hosts",
        "https:///docs",
        "https://user:password@example.com/docs",
        1,
      ].each do |url|
        assert_raises(ArgumentError, url.inspect) { ServerCard.new(**base, website_url: url) }
      end
      [
        "https://github.com/example/weather",
        { url: "https://github.com/example/weather" },
        { source: "github" },
        { url: "not a uri", source: "github" },
        { url: "https://github.com/example/weather", source: "github", branch: "main" },
        { url: "https://github.com/example/weather", source: :github },
        { url: "javascript:alert(1)", source: "github" },
        { url: "https://user:token@github.com/example/weather", source: "github" },
        { :url => "https://github.com/example/weather", "url" => "https://github.com/example/other", :source => "github" },
      ].each do |repository|
        assert_raises(ArgumentError, repository.inspect) { ServerCard.new(**base, repository: repository) }
      end
    end

    test "refuses icons, remotes or meta of the wrong shape" do
      base = { name: "com.example/weather", version: "1.0.0", description: "d" }

      assert_raises(ArgumentError) { ServerCard.new(**base, icons: [{ theme: "light" }]) }
      assert_raises(ArgumentError) { ServerCard.new(**base, remotes: { url: "https://mcp.example.com/mcp" }) }
      assert_raises(ArgumentError) { ServerCard.new(**base, remotes: ["https://mcp.example.com/mcp"]) }
      assert_raises(ArgumentError) { ServerCard.new(**base, meta: "eu") }
      assert_raises(ArgumentError) { ServerCard.new(**base, meta: { 1 => "eu" }) }
    end

    test "refuses a remote whose type or url the schema does not allow" do
      assert_raises(ArgumentError) { ServerCard::Remote.new(type: "stdio", url: "https://mcp.example.com/mcp") }
      ["mcp.example.com/mcp", "ftp://mcp.example.com/mcp", "https://mcp.example.com/m cp", "{1tenant}.example.com", "", nil].each do |url|
        assert_raises(ArgumentError, url.inspect) { ServerCard::Remote.new(url: url) }
      end
      assert_raises(ArgumentError) { ServerCard::Remote.from({ type: "sse" }) }
      assert_raises(ArgumentError) { ServerCard::Remote.from({ url: "https://mcp.example.com/mcp", transport: "sse" }) }

      assert_equal 1, ServerCard::Remote.new(url: "https://mcp.example.com/m#{[0x0085].pack("U")}cp").url.count([0x0085].pack("U"))
      [0x00A0, 0x1680, 0x2003, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF].each do |space|
        url = "https://mcp.example.com/m#{[space].pack("U")}cp"
        assert_raises(ArgumentError, format("U+%04X", space)) { ServerCard::Remote.new(url: url) }
      end
      [[0xC3, 0xA9].pack("C*"), [0xFF].pack("C*").force_encoding("UTF-8")].each do |bytes|
        assert_raises(ArgumentError, bytes.inspect) { ServerCard::Remote.new(url: "https://mcp.example.com/m".b + bytes) }
      end
      assert_raises(ArgumentError) { ServerCard::Remote.new(url: "https://mcp.example.com/mcp".encode("UTF-16LE")) }

      assert_equal "{base_url}/mcp", ServerCard::Remote.new(url: "{base_url}/mcp").url
      assert_equal "http://localhost:3000/mcp", ServerCard::Remote.new(url: "http://localhost:3000/mcp").url
    end

    test "refuses a remote url that spells out userinfo and accepts one that references variables there" do
      [
        "https://user:password@mcp.example.com/mcp",
        "https://token@mcp.example.com/mcp",
        "https://{user}:password@mcp.example.com/mcp",
        "{scheme}://user:password@mcp.example.com/mcp",
        "https://::@mcp.example.com/mcp",
        "https://{user}:{password}:@mcp.example.com/mcp",
        "https://{user}::@mcp.example.com/mcp",
      ].each do |url|
        error = assert_raises(ArgumentError, url) { ServerCard::Remote.new(url: url) }
        assert_match(/userinfo/, error.message)
      end

      assert_equal "{scheme}://{user}@mcp.example.com/mcp", ServerCard::Remote.new(url: "{scheme}://{user}@mcp.example.com/mcp").url
      assert_equal "https://{user}:{password}@mcp.example.com/mcp", ServerCard::Remote.new(url: "https://{user}:{password}@mcp.example.com/mcp").url
      assert_equal "https://mcp.example.com/users/@me", ServerCard::Remote.new(url: "https://mcp.example.com/users/@me").url
    end

    test "refuses a secret input that carries the secret" do
      remote = ->(header) { ServerCard::Remote.new(url: "https://mcp.example.com/mcp", headers: [header]) }

      [
        { name: "Authorization", is_secret: true, value: "Bearer abc123" },
        { name: "Authorization", is_secret: true, default: "Bearer abc123" },
        { name: "Authorization", is_secret: true, choices: ["Bearer abc123"] },
        { name: "Authorization", value: "Bearer {token}", variables: { token: { is_secret: true, default: "abc123" } } },
      ].each do |header|
        error = assert_raises(ArgumentError, header.inspect) { remote.call(header) }
        assert_match(/secret/, error.message)
      end
      assert_raises(ArgumentError) do
        ServerCard::Remote.new(url: "https://{tenant}.example.com/mcp", variables: { tenant: { is_secret: true, value: "acme" } })
      end

      accepted = remote.call({ name: "Authorization", is_secret: true, value: "Bearer {token}", placeholder: "Bearer ..." })
      assert_equal "Bearer {token}", accepted.headers.first[:value]
      assert_equal "eu", remote.call({ name: "X-Region", value: "eu" }).headers.first[:value]
    end

    test "holds a header that carries credentials to the rules of a secret whether or not it is marked" do
      remote = ->(header) { ServerCard::Remote.new(url: "https://mcp.example.com/mcp", headers: [header]) }

      [
        { name: "Authorization", value: "Bearer abc123" },
        { name: "authorization", default: "Bearer abc123" },
        { name: "Proxy-Authorization", choices: ["Basic abc123"] },
        { name: "Cookie", value: "session=abc123" },
        { name: "Authorization", value: "Bearer {token}", variables: { token: { default: "abc123" } } },
        { name: "X-Api-Key", is_secret: true, value: "{key}", variables: { key: { choices: ["abc123"] } } },
        { name: "X-Api-Key", is_secret: true, value: "{key}", variables: { key: { value: "abc123" } } },
        { name: "Authorization", value: "Bearer {token}", variables: { token: { value: "abc123" } } },
      ].each do |header|
        error = assert_raises(ArgumentError, header.inspect) { remote.call(header) }
        assert_match(/secret/, error.message)
      end

      accepted = remote.call({ name: "Authorization", value: "Bearer {token}", variables: { token: { description: "API token." } } })
      assert_equal "Bearer {token}", accepted.headers.first[:value]
      accepted = remote.call({ name: "X-Region", value: "{region}", variables: { region: { default: "eu", choices: ["eu", "us"] } } })
      assert_equal "eu", accepted.headers.first[:variables]["region"][:default]
    end

    test "refuses a variable that fills the userinfo of the url and says what it holds" do
      remote = ->(variables) { ServerCard::Remote.new(url: "https://{user}:{password}@{tenant}.example.com/mcp", variables: variables) }

      [{ default: "abc123" }, { choices: ["abc123"] }, { value: "abc123" }].each do |input|
        error = assert_raises(ArgumentError, input.inspect) { remote.call({ password: input }) }
        assert_match(/userinfo/, error.message)
        assert_raises(ArgumentError, input.inspect) { remote.call({ "user" => input }) }
      end

      accepted = remote.call({ user: { description: "Account." }, password: { is_secret: true }, tenant: { default: "acme" } })
      assert_equal "acme", accepted.variables["tenant"][:default]
    end

    test "refuses userinfo behind a variable that stands for the scheme" do
      [
        "{base}user:password@mcp.example.com/mcp",
        "{base}{user}:password@mcp.example.com/mcp",
        "{scheme}s://user:password@mcp.example.com/mcp",
        "{a}{b}://user:password@mcp.example.com/mcp",
        "{scheme}user:password@mcp.example.com//{segment}@archive/mcp",
        "{scheme}user:password@mcp.example.com//@/mcp",
      ].each do |url|
        error = assert_raises(ArgumentError, url) { ServerCard::Remote.new(url: url) }
        assert_match(/userinfo/, error.message)
      end
      assert_raises(ArgumentError) do
        ServerCard::Remote.new(url: "{base}{user}:{password}@mcp.example.com/mcp", variables: { password: { value: "abc123" } })
      end
      assert_raises(ArgumentError) do
        ServerCard::Remote.new(
          url: "{scheme}{credentials}@mcp.example.com//{segment}@archive/mcp",
          variables: { credentials: { default: "user:password" } },
        )
      end
      ["https://mcp.example.com/a//b@c", "https://mcp.example.com/mcp?next=//x@y", "{scheme}s://mcp.example.com/mcp"].each do |url|
        assert_equal url, ServerCard::Remote.new(url: url).url
      end

      assert_equal "{base}/users/@me", ServerCard::Remote.new(url: "{base}/users/@me", variables: { base: { default: "https://mcp.example.com" } }).url
    end

    test "refuses a variable of the remote that fills a secret header and says what it holds" do
      remote = lambda do |header, variables|
        ServerCard::Remote.new(url: "https://{tenant}.example.com/mcp", headers: [header], variables: variables)
      end

      [
        [{ name: "Authorization", value: "Bearer {token}" }, { token: { value: "abc123" } }],
        [{ name: "Authorization", value: "Bearer {token}" }, { token: { default: "abc123" } }],
        [{ name: "X-Api-Key", is_secret: true, value: "{key}" }, { key: { choices: ["abc123"] } }],
      ].each do |header, variables|
        error = assert_raises(ArgumentError, variables.inspect) { remote.call(header, variables) }
        assert_match(/secret/, error.message)
      end

      accepted = remote.call({ name: "Authorization", value: "Bearer {token}" }, { token: { is_secret: true }, tenant: { default: "acme" } })
      assert_equal "acme", accepted.variables["tenant"][:default]
      accepted = remote.call({ name: "X-Region", value: "{region}" }, { region: { default: "eu" } })
      assert_equal "eu", accepted.variables["region"][:default]
    end

    test "refuses a key that is not valid UTF-8 with ArgumentError" do
      remote = ->(**options) { ServerCard::Remote.new(url: "https://mcp.example.com/mcp", **options) }

      assert_raises(ArgumentError) { remote.call(variables: { "tenant".encode("UTF-16LE") => {} }) }
      assert_raises(ArgumentError) { remote.call(extensions_info: { "com.example/audit".encode("UTF-16LE") => {} }) }
      assert_raises(ArgumentError) { remote.call(variables: { "tenant".encode("UTF-16LE").to_sym => {} }) }
      assert_raises(ArgumentError) { remote.call(headers: [{ name: "X-Region", variables: { "region".encode("UTF-16LE").to_sym => {} } }]) }
      assert_raises(ArgumentError) { remote.call(extensions_info: { "com.example/audit".encode("UTF-16LE").to_sym => {} }) }
    end

    test "refuses text that is not valid UTF-8" do
      broken = [0xFF].pack("C*").force_encoding("UTF-8")
      binary = [0xC3, 0xA9].pack("C*")
      base = { name: "com.example/weather", version: "1.0.0", description: "d" }
      remote = ->(**options) { ServerCard::Remote.new(url: "https://mcp.example.com/mcp", **options) }

      [broken, binary].each do |text|
        assert_raises(ArgumentError) { ServerCard.new(**base, description: text) }
        assert_raises(ArgumentError) { ServerCard.new(**base, title: text) }
        assert_raises(ArgumentError) { ServerCard.new(**base, version: text) }
        assert_raises(ArgumentError) { ServerCard.new(**base, repository: { url: "https://github.com/example/weather", source: text }) }
        assert_raises(ArgumentError) { remote.call(headers: [{ name: "X-Region", description: text }]) }
        assert_raises(ArgumentError) { remote.call(headers: [{ name: "X-Region", choices: [text] }]) }
        assert_raises(ArgumentError) { remote.call(supported_protocol_versions: [text]) }
        assert_raises(ArgumentError) { remote.call(extensions_info: { "com.example/audit" => { "note" => text } }) }
        assert_raises(ArgumentError) { remote.call(extensions_info: { "com.example/audit" => { text => 1 } }) }
      end

      accented = [0xC3, 0xA9].pack("C*").force_encoding("UTF-8")
      assert_equal accented, ServerCard.new(**base, title: accented).title
    end

    test "refuses extension information that contains itself" do
      info = {}
      info["self"] = info
      list = []
      list << list

      [info, { "list" => list }].each do |value|
        error = assert_raises(ArgumentError) do
          ServerCard::Remote.new(url: "https://mcp.example.com/mcp", extensions_info: { "com.example/audit" => value })
        end
        assert_match(/nested deeper/, error.message)
      end
    end

    test "refuses a header name that is not an HTTP field name" do
      remote = ->(name) { ServerCard::Remote.new(url: "https://mcp.example.com/mcp", headers: [{ name: name }]) }

      ["", "X Api Key", "X-Api-Key:", "X-Api-Key\r\nX-Other", "X-Api-Key\n", "(key)", [0xC3, 0xA9].pack("C*").force_encoding("UTF-8"), 1].each do |name|
        assert_raises(ArgumentError, name.inspect) { remote.call(name) }
      end
      error = assert_raises(ArgumentError) do
        ServerCard::Remote.new(url: "https://mcp.example.com/mcp", headers: [{ name: "X Api Key", value: "abc123" }])
      end
      refute_match(/abc123/, error.message)
      ["Authorization", "X-Api-Key", "x_custom.header~1"].each do |name|
        assert_equal name, remote.call(name).headers.first[:name]
      end
    end

    test "does not show a credential in the error for a url or choices of the wrong form" do
      error = assert_raises(ArgumentError) { ServerCard::Remote.new(url: "https://user:abc123@mcp.example.com/m cp") }
      assert_match(/userinfo/, error.message)
      refute_match(/abc123/, error.message)

      [
        "https://user:abc123@mcp.example.com/".b + [0xFF].pack("C*"),
        "https://user:abc123@mcp.example.com/mcp".encode("UTF-16LE"),
      ].each do |url|
        error = assert_raises(ArgumentError) { ServerCard::Remote.new(url: url) }
        refute_match(/abc123/, error.message.dup.force_encoding("BINARY").delete("\0"))
      end

      [["abc123", 1], "abc123"].each do |choices|
        error = assert_raises(ArgumentError) do
          ServerCard::Remote.new(url: "https://mcp.example.com/mcp", headers: [{ name: "Authorization", choices: choices }])
        end
        refute_match(/abc123/, error.message)
      end
    end

    test "refuses a key given in both of its spellings" do
      remote = ->(**options) { ServerCard::Remote.new(url: "https://mcp.example.com/mcp", **options) }

      assert_raises(ArgumentError) { remote.call(headers: [{ name: "X-Api-Key", is_secret: true, isSecret: false, default: "abc123" }]) }
      assert_raises(ArgumentError) { remote.call(headers: [{ name: "X-Api-Key", isSecret: false, is_secret: true }]) }
      assert_raises(ArgumentError) { remote.call(variables: { tenant: { :default => "a", "default" => "b" } }) }
      assert_raises(ArgumentError) do
        ServerCard::Remote.from({ url: "https://mcp.example.com/mcp", supportedProtocolVersions: ["2025-11-25"], supported_protocol_versions: ["2026-07-28"] })
      end
    end

    test "refuses extension information the schema has no JSON value for" do
      remote = ->(info) { ServerCard::Remote.new(url: "https://mcp.example.com/mcp", extensions_info: { "com.example/audit" => info }) }

      [{ ratio: 1.5 }, { key: nil }, { list: [1, :two] }, { nested: { 1 => "one" } }, { at: Time.at(0) }].each do |info|
        assert_raises(ArgumentError, info.inspect) { remote.call(info) }
      end

      accepted = remote.call({ "limit" => 3, enabled: true, ranges: ["203.0.113.0/24"], nested: { "a" => false } })
      assert_equal({ "limit" => 3, enabled: true, ranges: ["203.0.113.0/24"], nested: { "a" => false } }, accepted.extensions_info["com.example/audit"])
    end

    test "does not follow later changes to the type, a format or extension information" do
      type = +"sse"
      format = +"string"
      info = { "ranges" => ["203.0.113.0/24"] }
      remote = ServerCard::Remote.new(
        type: type,
        url: "https://mcp.example.com/mcp",
        headers: [{ name: "X-Region", format: format }],
        extensions_info: { "com.example/audit" => info },
      )

      type.replace("stdio")
      format.replace("integer")
      info["ranges"] << 1.5
      info["added"] = nil

      assert_equal "sse", remote.to_h[:type]
      assert_equal "string", remote.to_h[:headers].first[:format]
      assert_equal({ "ranges" => ["203.0.113.0/24"] }, remote.to_h[:extensionsInfo]["com.example/audit"])
      assert_raises(FrozenError) { remote.extensions_info["com.example/audit"]["ranges"] << "x" }
    end

    test "refuses headers, variables, versions and extension information of the wrong shape" do
      remote = ->(**options) { ServerCard::Remote.new(url: "https://mcp.example.com/mcp", **options) }

      assert_raises(ArgumentError) { remote.call(headers: { name: "X-Region" }) }
      assert_raises(ArgumentError) { remote.call(headers: [{ description: "no name" }]) }
      assert_raises(ArgumentError) { remote.call(headers: [{ name: "X-Region", secret: true }]) }
      assert_raises(ArgumentError) { remote.call(headers: [{ name: "X-Region", is_required: "yes" }]) }
      assert_raises(ArgumentError) { remote.call(headers: [{ name: "X-Region", format: "integer" }]) }
      assert_raises(ArgumentError) { remote.call(headers: [{ name: "X-Region", choices: "eu" }]) }
      assert_raises(ArgumentError) { remote.call(headers: [{ name: "X-Region", value: 1 }]) }
      assert_raises(ArgumentError) { remote.call(variables: [{ tenant: {} }]) }
      assert_raises(ArgumentError) { remote.call(variables: { "1tenant" => {} }) }
      assert_raises(ArgumentError) { remote.call(variables: { tenant: "acme" }) }
      assert_raises(ArgumentError) { remote.call(variables: { tenant: { name: "tenant" } }) }
      assert_raises(ArgumentError) { remote.call(supported_protocol_versions: "2026-07-28") }
      assert_raises(ArgumentError) { remote.call(supported_protocol_versions: ["2026-07-28", ""]) }
      assert_raises(ArgumentError) { remote.call(extensions_info: { "io.modelcontextprotocol/tasks" => true }) }
      assert_raises(ArgumentError) { remote.call(extensions_info: { "tasks" => {} }) }
      assert_raises(ArgumentError) { remote.call(extensions_info: ["io.modelcontextprotocol/tasks"]) }
    end

    test "does not follow later changes to what it was given" do
      versions = ["2026-07-28"]
      meta = { "com.example/region" => "eu" }
      card = ServerCard.new(
        name: "com.example/weather",
        version: "1.0.0",
        description: "Weather",
        remotes: [{ url: "https://mcp.example.com/mcp", supported_protocol_versions: versions }],
        meta: meta,
      )

      versions << "2025-11-25"
      meta["com.example/extra"] = true

      assert_equal ["2026-07-28"], card.to_h[:remotes].first[:supportedProtocolVersions]
      assert_equal({ "com.example/region" => "eu" }, card.to_h[:_meta])
    end

    test ".from_server reads the identity of the card from the server" do
      server = Server.new(
        name: "weather_server",
        version: "1.4.0",
        title: "Weather",
        description: "Weather forecasts and alerts",
        website_url: "https://example.com/weather",
        icons: [{ src: "https://example.com/icon.png" }],
      )

      card = ServerCard.from_server(server, name: "com.example/weather", url: "https://mcp.example.com/mcp")

      assert_equal(
        {
          "$schema": ServerCard::SCHEMA_URI,
          name: "com.example/weather",
          version: "1.4.0",
          description: "Weather forecasts and alerts",
          title: "Weather",
          websiteUrl: "https://example.com/weather",
          icons: [{ src: "https://example.com/icon.png" }],
          remotes: [
            {
              type: "streamable-http",
              url: "https://mcp.example.com/mcp",
              supportedProtocolVersions: Configuration::SUPPORTED_STABLE_PROTOCOL_VERSIONS,
            },
          ],
        },
        card.to_h,
      )
    end

    test ".from_server takes the name of the server unless it is given one" do
      server = Server.new(name: "com.example/weather", version: "1.4.0", description: "Weather")

      assert_equal "com.example/weather", ServerCard.from_server(server, url: "https://mcp.example.com/mcp").name
      assert_equal "com.example/forecast", ServerCard.from_server(server, name: "com.example/forecast", url: "https://mcp.example.com/mcp").name

      error = assert_raises(ArgumentError) do
        ServerCard.from_server(Server.new(name: "weather_server", version: "1.4.0", description: "Weather"), url: "https://mcp.example.com/mcp")
      end
      assert_match(/reverse-DNS/, error.message)
      assert_match(/pass name:/, error.message)
    end

    test ".from_server lists every protocol version the server names in server/discover" do
      server = Server.new(name: "weather_server", description: "Weather")
      discovered = server.handle({ jsonrpc: "2.0", id: 1, method: "server/discover" }).dig(:result, :supportedVersions)

      card = ServerCard.from_server(server, name: "com.example/weather", url: "https://mcp.example.com/mcp")

      assert_empty discovered - card.remotes.first.supported_protocol_versions
    end

    test ".from_server takes the remote options and a description of its own" do
      server = Server.new(name: "weather_server", version: "1.4.0", description: "x" * 150)

      card = ServerCard.from_server(
        server,
        name: "com.example/weather",
        url: "https://{tenant}.example.com/mcp",
        description: "Weather",
        supported_protocol_versions: ["2026-07-28"],
        headers: [{ name: "X-Region", choices: ["eu", "us"] }],
        variables: { tenant: { is_required: true } },
        extensions_info: { "com.example/audit" => {} },
        repository: { url: "https://github.com/example/weather", source: "github" },
        meta: { "com.example/region" => "eu" },
      )

      assert_equal "Weather", card.description
      assert_equal ["2026-07-28"], card.remotes.first.supported_protocol_versions
      assert_equal [{ name: "X-Region", choices: ["eu", "us"] }], card.remotes.first.headers
      assert_equal({ "tenant" => { isRequired: true } }, card.remotes.first.variables)
      assert_equal({ "com.example/audit" => {} }, card.remotes.first.extensions_info)
      assert_equal "github", card.repository[:source]
      assert_equal({ "com.example/region" => "eu" }, card.meta)
    end

    test ".from_server refuses a server whose description the card cannot carry" do
      assert_raises(ArgumentError) do
        ServerCard.from_server(Server.new(name: "weather_server"), name: "com.example/weather", url: "https://mcp.example.com/mcp")
      end
      assert_raises(ArgumentError) do
        ServerCard.from_server(
          Server.new(name: "weather_server", description: "x" * 150),
          name: "com.example/weather",
          url: "https://mcp.example.com/mcp",
        )
      end
    end
  end
end
