# frozen_string_literal: true

require_relative "../core_ext/abstract_method_error"

module MCP
  class Server
    # Abstract base class for holding the live `Task` objects of this process (SEP-2663). What a server shares with
    # other processes is something else: the `task_store:` of `Server.new`, which `TaskManager` writes a record of each task to.
    #
    # Concrete implementations must be thread-safe; TaskRegistry is accessed concurrently from request-handling threads
    # and TaskExecutor threads.
    # Implementations must also enforce TTL: a task whose `ttlMs` has elapsed must no longer be found.
    # There is deliberately no listing operation - SEP-2663 removed `tasks/list` because a server cannot safely scope
    # an enumeration, so the task ID is the only retrieval key.
    #
    # A store keeps `Task#owner` with the task: `TaskManager` reads it back from the task `find` returns to decide
    # whether the caller may see the task at all.
    #
    # @api private
    class TaskRegistry
      def save(task)
        raise AbstractMethodError, "Subclasses must implement save"
      end

      def find(task_id)
        raise AbstractMethodError, "Subclasses must implement find"
      end

      def delete(task_id)
        raise AbstractMethodError, "Subclasses must implement delete"
      end

      # Removes every task whose TTL has elapsed, whether or not it was ever looked up again, and returns the removed tasks.
      # `TaskManager` calls it before it looks a task up and before it creates one, and stops the work of each task returned,
      # so an expired task has to be returned here once, not dropped silently by `find`.
      #
      # @return [Array<Task>]
      def delete_expired
        raise AbstractMethodError, "Subclasses must implement delete_expired"
      end

      # The number of tasks held, which `TaskManager` compares with its `max_tasks`.
      #
      # @return [Integer]
      def size
        raise AbstractMethodError, "Subclasses must implement size"
      end
    end
  end
end
