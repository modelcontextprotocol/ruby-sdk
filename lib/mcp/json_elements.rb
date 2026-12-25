# frozen_string_literal: true

module MCP
  # Counts the elements of a JSON value: array elements and object members, combined and at every depth.
  # Validation keeps at least one result for each of them that the schema describes, so its cost follows their number
  # rather than the byte size.
  #
  # @api private
  module JsonElements
    class << self
      # Stops at the first container that takes the count past `limit`, so a refused value is not walked to its end.
      def exceed?(value, limit)
        count = 0
        pending = [value]

        until pending.empty?
          container = pending.pop
          next unless container.is_a?(Hash) || container.is_a?(Array)

          count += container.size
          return true if count > limit

          pending.concat(container.is_a?(Hash) ? container.values : container)
        end

        false
      end
    end
  end
end
