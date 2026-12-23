# frozen_string_literal: true

require_relative "../core_ext/abstract_method_error"

module MCP
  class Server
    # Abstract base class that runs the background work behind a task.
    #
    # The default is `TaskExecutor::Thread` (a bounded number of threads).
    # Swap in `TaskExecutor::Synchronous` for deterministic tests,
    # or provide a custom subclass for job systems like Sidekiq/ActiveJob.
    class TaskExecutor
      def execute(&block)
        raise AbstractMethodError, "Subclasses must implement execute"
      end
    end
  end
end
