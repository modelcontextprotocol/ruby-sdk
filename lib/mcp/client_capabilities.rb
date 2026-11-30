# frozen_string_literal: true

module MCP
  # @api private
  module ClientCapabilities
    class << self
      def value(capabilities, name)
        return unless capabilities.is_a?(Hash)

        value = capabilities[name.to_sym]
        value.nil? ? capabilities[name.to_s] : value
      end

      def elicitation?(capabilities, mode)
        modes = value(capabilities, :elicitation)
        return false unless modes.is_a?(Hash)

        # A declaration naming neither mode, such as `elicitation: {}`, implies form mode only,
        # matching the multi round-trip checks of the TypeScript and Python SDKs.
        (mode == :form && value(modes, :form).nil? && value(modes, :url).nil?) || !!value(modes, mode)
      end
    end
  end
  private_constant :ClientCapabilities
end
