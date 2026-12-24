# frozen_string_literal: true

module MCP
  class Server
    class Capabilities
      def initialize(capabilities_hash = nil)
        @completions = nil
        @experimental = nil
        @extensions = nil
        @logging = nil
        @prompts = nil
        @resources = nil
        @tools = nil

        if capabilities_hash
          support_completions if declared?(capabilities_hash, :completions)
          support_experimental(member(capabilities_hash, :experimental)) if given?(capabilities_hash, :experimental)
          support_extensions(member(capabilities_hash, :extensions)) if given?(capabilities_hash, :extensions)
          support_logging if declared?(capabilities_hash, :logging)

          if declared?(capabilities_hash, :prompts)
            support_prompts
            prompts_config = options(capabilities_hash, :prompts)
            support_prompts_list_changed if member(prompts_config, :listChanged)
          end

          if declared?(capabilities_hash, :resources)
            support_resources
            resources_config = options(capabilities_hash, :resources)
            support_resources_list_changed if member(resources_config, :listChanged)
            support_resources_subscribe if member(resources_config, :subscribe)
          end

          if declared?(capabilities_hash, :tools)
            support_tools
            tools_config = options(capabilities_hash, :tools)
            support_tools_list_changed if member(tools_config, :listChanged)
          end
        end
      end

      def support_completions
        @completions ||= {}
      end

      def support_experimental(config = {})
        @experimental = config || {}
      end

      # Declares support for capability extensions per SEP-2133. Keys are
      # extension identifiers using the reverse-DNS prefix convention
      # (e.g. `"io.modelcontextprotocol/tasks"`, `"com.example/feature"`);
      # values are arbitrary extension-defined configuration objects,
      # with an empty hash meaning "supported with no settings".
      # Repeated calls merge, so several extensions can be declared independently.
      # https://github.com/modelcontextprotocol/modelcontextprotocol/pull/2133
      def support_extensions(extensions = {})
        @extensions = (@extensions || {}).merge(extensions || {})
      end

      def support_logging
        @logging ||= {}
      end

      def support_prompts
        @prompts ||= {}
      end

      def support_prompts_list_changed
        support_prompts
        @prompts[:listChanged] = true
      end

      def support_resources
        @resources ||= {}
      end

      def support_resources_list_changed
        support_resources
        @resources[:listChanged] = true
      end

      def support_resources_subscribe
        support_resources
        @resources[:subscribe] = true
      end

      def support_tools
        @tools ||= {}
      end

      def support_tools_list_changed
        support_tools
        @tools[:listChanged] = true
      end

      def to_h
        {
          completions: @completions,
          experimental: @experimental,
          extensions: @extensions,
          logging: @logging,
          prompts: @prompts,
          resources: @resources,
          tools: @tools,
        }.compact
      end

      private

      # A member is read under its Symbol key, or under the String key that a parsed JSON or YAML file gives it.
      def member(config, name)
        config.key?(name.to_s) && !config.key?(name) ? config[name.to_s] : config[name]
      end

      def given?(config, name)
        config.key?(name) || config.key?(name.to_s)
      end

      # As in a Hash given to the server, a capability whose value is `nil` or `false` is not declared.
      def declared?(config, name)
        given?(config, name) && member(config, name) ? true : false
      end

      def options(config, name)
        value = member(config, name)
        return value if value.is_a?(Hash)

        raise ArgumentError, "The `#{name}` capability must be a Hash (got #{value.class})."
      end
    end
  end
end
