# frozen_string_literal: true

module MCP
  # @api private
  module Duration
    class << self
      def positive_finite?(value)
        value.is_a?(Numeric) && value.real? && value.finite? && value.positive?
      end
    end
  end
  private_constant :Duration
end
