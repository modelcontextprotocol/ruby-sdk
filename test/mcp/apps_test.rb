# frozen_string_literal: true

require "test_helper"

module MCP
  class AppsTest < ActiveSupport::TestCase
    test "exposes the SEP-1865 wire vocabulary" do
      # The exact strings are shared with the reference ext-apps package and the Python SDK.
      assert_equal "io.modelcontextprotocol/ui", Apps::EXTENSION_ID
      assert_equal "text/html;profile=mcp-app", Apps::RESOURCE_MIME_TYPE
      assert_equal "ui://", Apps::URI_SCHEME
      assert_equal "ui/resourceUri", Apps::RESOURCE_URI_META_KEY
    end

    test ".capability builds the extensions fragment" do
      assert_equal({ "io.modelcontextprotocol/ui" => { mimeTypes: ["text/html;profile=mcp-app"] } }, Apps.capability)
      assert_equal({ "io.modelcontextprotocol/ui" => { mimeTypes: ["text/html"] } }, Apps.capability(mime_types: ["text/html"]))
    end

    test ".ui_resource builds a Resource with the spec defaults and validates the scheme" do
      resource = Apps.ui_resource(uri: "ui://weather/dashboard", name: "dashboard", description: "Weather UI")

      assert_instance_of Resource, resource
      assert_equal "ui://weather/dashboard", resource.uri
      assert_equal "text/html;profile=mcp-app", resource.mime_type
      assert_equal "Weather UI", resource.description
      assert_raises(ArgumentError) do
        Apps.ui_resource(uri: "file:///dashboard.html", name: "dashboard")
      end
    end

    test ".resource_meta builds the UIResourceMeta of a template" do
      meta = Apps.resource_meta(
        csp: {
          connect_domains: ["https://api.example.com", "wss://realtime.example.com"],
          resource_domains: ["https://cdn.example.com"],
          frame_domains: [],
          base_uri_domains: ["https://cdn.example.com"],
        },
        permissions: [:camera, :microphone, :geolocation, :clipboard_write],
        domain: "a904794854a047f6.example-sandbox.com",
        prefers_border: false,
      )

      assert_equal(
        {
          ui: {
            csp: {
              connectDomains: ["https://api.example.com", "wss://realtime.example.com"],
              resourceDomains: ["https://cdn.example.com"],
              frameDomains: [],
              baseUriDomains: ["https://cdn.example.com"],
            },
            permissions: { camera: {}, microphone: {}, geolocation: {}, clipboardWrite: {} },
            domain: "a904794854a047f6.example-sandbox.com",
            prefersBorder: false,
          },
        },
        meta,
      )
    end

    test ".resource_meta accepts the camelCase names of the specification and String keys" do
      meta = Apps.resource_meta(
        csp: { "connectDomains" => ["https://api.example.com"], "resource_domains" => ["https://cdn.example.com"] },
        permissions: ["clipboardWrite", "camera"],
      )

      assert_equal(
        {
          ui: {
            csp: { connectDomains: ["https://api.example.com"], resourceDomains: ["https://cdn.example.com"] },
            permissions: { clipboardWrite: {}, camera: {} },
          },
        },
        meta,
      )
    end

    test ".resource_meta accepts permissions in the Hash form of the specification" do
      expected = { ui: { permissions: { camera: {}, clipboardWrite: {} } } }

      assert_equal expected, Apps.resource_meta(permissions: { camera: {}, clipboardWrite: {} })
      assert_equal expected, Apps.resource_meta(permissions: { "camera" => {}, clipboard_write: {} })
    end

    test ".resource_meta does not follow later changes to the caller's origin lists" do
      origins = [+"https://api.example.com"]
      meta = Apps.resource_meta(csp: { connect_domains: origins })

      origins.first << "/changed"
      origins << "https://other.example.com"

      assert_equal ["https://api.example.com"], meta.dig(:ui, :csp, :connectDomains)
      assert_predicate meta[:ui], :frozen?
      assert_predicate meta.dig(:ui, :csp, :connectDomains), :frozen?
    end

    test ".resource_meta merges into caller meta and omits an empty ui entry" do
      caller_meta = { custom: "value" }

      assert_equal({ custom: "value", ui: { prefersBorder: true } }, Apps.resource_meta(prefers_border: true, meta: caller_meta))
      assert_equal({ custom: "value" }, caller_meta)
      assert_equal({ custom: "value" }, Apps.resource_meta(meta: caller_meta))
      assert_empty(Apps.resource_meta)
    end

    test ".resource_meta rejects values a host could not read" do
      assert_raises(ArgumentError) { Apps.resource_meta(csp: { script_domains: ["https://cdn.example.com"] }) }
      assert_raises(ArgumentError) { Apps.resource_meta(csp: { connect_domains: "https://api.example.com" }) }
      assert_raises(ArgumentError) { Apps.resource_meta(csp: { connect_domains: [nil] }) }
      assert_raises(ArgumentError) { Apps.resource_meta(csp: ["https://api.example.com"]) }
      assert_raises(ArgumentError) { Apps.resource_meta(permissions: [:bluetooth]) }
      assert_raises(ArgumentError) { Apps.resource_meta(permissions: { bluetooth: {} }) }
      assert_raises(ArgumentError) { Apps.resource_meta(permissions: { camera: true }) }
      assert_raises(ArgumentError) { Apps.resource_meta(permissions: { camera: { facing: "user" } }) }
      assert_raises(ArgumentError) { Apps.resource_meta(permissions: "camera") }
      assert_raises(ArgumentError) { Apps.resource_meta(meta: "custom") }
      assert_raises(ArgumentError) { Apps.resource_meta(prefers_border: true, meta: "custom") }
      assert_raises(ArgumentError) { Apps.resource_meta(domain: "") }
      assert_raises(ArgumentError) { Apps.resource_meta(prefers_border: "yes") }
    end

    test ".html_contents builds a resources/read content item" do
      meta = Apps.resource_meta(prefers_border: true)

      assert_equal(
        { uri: "ui://weather/dashboard", mimeType: "text/html;profile=mcp-app", text: "<html></html>" },
        Apps.html_contents(uri: "ui://weather/dashboard", html: "<html></html>"),
      )
      assert_equal(
        { ui: { prefersBorder: true } },
        Apps.html_contents(uri: "ui://weather/dashboard", html: "<html></html>", meta: meta)[:_meta],
      )
      refute Apps.html_contents(uri: "ui://weather/dashboard", html: "<html></html>", meta: {}).key?(:_meta)
      assert_raises(ArgumentError) { Apps.html_contents(uri: "https://example.com", html: "<html></html>") }
      assert_raises(ArgumentError) { Apps.html_contents(uri: "ui://weather/dashboard", html: nil) }
      assert_raises(ArgumentError) { Apps.html_contents(uri: "ui://weather/dashboard", html: "<html></html>", meta: "custom") }
    end

    test ".html_resource builds a class-based resource that lists and serves the template" do
      resource = Apps.html_resource(
        uri: "ui://weather/dashboard",
        name: "dashboard",
        title: "Weather Dashboard",
        description: "Weather UI",
        html: "<html></html>",
        csp: { connect_domains: ["https://api.example.com"] },
        meta: { custom: "value" },
      )
      expected_meta = { custom: "value", ui: { csp: { connectDomains: ["https://api.example.com"] } } }

      assert_operator resource, :<, Resource
      assert_equal(
        {
          uri: "ui://weather/dashboard",
          name: "dashboard",
          title: "Weather Dashboard",
          description: "Weather UI",
          mimeType: "text/html;profile=mcp-app",
          _meta: expected_meta,
        },
        resource.to_h,
      )
      assert_equal(
        [{ uri: "ui://weather/dashboard", mimeType: "text/html;profile=mcp-app", text: "<html></html>", _meta: expected_meta }],
        resource.contents,
      )
    end

    test ".html_resource without UI metadata carries no _meta" do
      resource = Apps.html_resource(uri: "ui://weather/dashboard", name: "dashboard", html: "<html></html>")

      refute resource.to_h.key?(:_meta)
      refute resource.contents.first.key?(:_meta)
    end

    test ".html_resource evaluates a block on every read" do
      reads = 0
      resource = Apps.html_resource(uri: "ui://weather/dashboard", name: "dashboard") do
        reads += 1
        "<html>#{reads}</html>"
      end

      assert_equal "<html>1</html>", resource.contents.first[:text]
      assert_equal "<html>2</html>", resource.contents.first[:text]
    end

    test ".html_resource passes server_context to a block that declares it" do
      resource = Apps.html_resource(uri: "ui://weather/dashboard", name: "dashboard") do |server_context:|
        "<html>#{server_context[:theme]}</html>"
      end

      assert_equal "<html>dark</html>", resource.contents(server_context: { theme: "dark" }).first[:text]
    end

    test ".html_resource passes server_context to a block that takes arbitrary keywords" do
      resource = Apps.html_resource(uri: "ui://weather/dashboard", name: "dashboard") do |**options|
        "<html>#{options[:server_context][:theme]}</html>"
      end

      assert_equal "<html>dark</html>", resource.contents(server_context: { theme: "dark" }).first[:text]
    end

    test ".html_resource shares one frozen _meta between the list entry and the content item" do
      resource = Apps.html_resource(uri: "ui://weather/dashboard", name: "dashboard", html: "<html></html>", prefers_border: true)

      assert_predicate resource.to_h[:_meta], :frozen?
      assert_same resource.to_h[:_meta], resource.contents.first[:_meta]
    end

    test ".html_resource validates its arguments" do
      error = assert_raises(ArgumentError) do
        Apps.html_resource(uri: "ui://weather/dashboard", name: "dashboard", html: "<html></html>", mime_type: "text/html")
      end
      assert_match(/mime_type: is not accepted/, error.message)
      assert_raises(ArgumentError) { Apps.html_resource(uri: "file:///dashboard.html", name: "dashboard", html: "<html></html>") }
      assert_raises(ArgumentError) { Apps.html_resource(uri: "ui://weather/dashboard", name: "dashboard") }
      assert_raises(ArgumentError) { Apps.html_resource(uri: "ui://weather/dashboard", name: "dashboard", html: :dashboard) }
      assert_raises(ArgumentError) do
        Apps.html_resource(uri: "ui://weather/dashboard", name: "dashboard", html: "<html></html>") { "<html></html>" }
      end
      assert_raises(ArgumentError) do
        Apps.html_resource(uri: "ui://weather/dashboard", name: "dashboard", html: "<html></html>", permissions: [:bluetooth])
      end

      not_a_document = Apps.html_resource(uri: "ui://weather/dashboard", name: "dashboard") { nil }
      assert_raises(ArgumentError) { not_a_document.contents }
    end

    test ".tool_meta links a tool to its template without clobbering caller meta" do
      meta = Apps.tool_meta(
        resource_uri: "ui://weather/dashboard",
        visibility: ["model", "app"],
        meta: { custom: "value" },
      )

      assert_equal({ custom: "value", ui: { resourceUri: "ui://weather/dashboard", visibility: ["model", "app"] } }, meta)
      assert_raises(ArgumentError) do
        Apps.tool_meta(resource_uri: "https://example.com")
      end
    end

    test ".tool_meta emits the legacy flat key when requested" do
      meta = Apps.tool_meta(resource_uri: "ui://weather/dashboard", legacy: true)

      assert_equal "ui://weather/dashboard", meta.dig(:ui, :resourceUri)
      assert_equal "ui://weather/dashboard", meta[:"ui/resourceUri"]
    end

    test ".client_supports? checks the declared extension and mime types" do
      declared = { extensions: { "io.modelcontextprotocol/ui" => { mimeTypes: ["text/html;profile=mcp-app"] } } }
      string_keys = {
        "extensions" => { "io.modelcontextprotocol/ui" => { "mimeTypes" => ["text/html;profile=mcp-app"] } },
      }
      without_mime_types = { extensions: { "io.modelcontextprotocol/ui" => {} } }
      other_mime_type = { extensions: { "io.modelcontextprotocol/ui" => { mimeTypes: ["text/html"] } } }

      assert Apps.client_supports?(declared)
      assert Apps.client_supports?(string_keys)
      assert Apps.client_supports?(without_mime_types)
      refute Apps.client_supports?(other_mime_type)
      refute Apps.client_supports?({})
      refute Apps.client_supports?(nil)
      refute Apps.client_supports?({ extensions: {} })
    end
  end
end
