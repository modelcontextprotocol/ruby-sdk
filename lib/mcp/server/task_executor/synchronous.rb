# frozen_string_literal: true

require_relative "../task_executor"

module MCP
  class Server
    class TaskExecutor
      # Runs the block inline on the calling thread.
      # Useful for tests where determinism matters more than parallelism.
      class Synchronous < TaskExecutor
        def execute(&block)
          block.call
        end
      end
    end
  end
end
