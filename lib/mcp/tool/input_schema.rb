# frozen_string_literal: true

require_relative "schema"

module MCP
  class Tool
    class InputSchema < Schema
      class ValidationError < StandardError; end

      def missing_required_arguments?(arguments)
        missing_required_arguments(arguments).any?
      end

      def missing_required_arguments(arguments)
        return [] unless @schema[:required].is_a?(Array)

        (@schema[:required] - arguments.keys.map(&:to_s))
      end

      def validate_arguments(arguments)
        errors = fully_validate(arguments)
        if errors.any?
          raise ValidationError, "Invalid arguments: #{errors.join(", ")}"
        end
      end

      # The `x-mcp-header` declarations of this schema (SEP-2243), as `McpParamHeaders.scan` reports them.
      # The Streamable HTTP transport needs them on every modern `tools/call`, and the scan walks the whole schema
      # document, so it runs once per instance: schema content is fixed at construction, which is also what lets
      # the compiled `schemer` be kept. A frozen schema cannot keep the result and is scanned on each read.
      #
      # @api private
      def mcp_param_headers
        return scan_mcp_param_headers if frozen?

        @mcp_param_headers ||= scan_mcp_param_headers
      end

      private

      def apply_default_root_type!
        super
        return if @schema[:type] == "object"

        raise ArgumentError, "Invalid JSON Schema: the root of an input schema must have type \"object\" (got #{@schema[:type].inspect})."
      end

      # The result, its declarations and their paths are frozen, since every call of the tool shares them.
      def scan_mcp_param_headers
        scan = McpParamHeaders.scan(to_h)
        scan[:declarations]&.each do |declaration|
          declaration[:path].freeze
          declaration.freeze
        end
        scan[:declarations].freeze
        scan.freeze
      end
    end
  end
end
