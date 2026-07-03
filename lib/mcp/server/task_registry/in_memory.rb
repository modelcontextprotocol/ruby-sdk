# frozen_string_literal: true

require_relative "../task_registry"

module MCP
  class Server
    class TaskRegistry
      # Default single-process store. An expired task is no longer found, and it leaves the store when
      # `delete_expired` runs, which `TaskManager` does before it looks a task up or creates one, so no reaper
      # thread is needed. `find` does not remove it itself: the task has to come back from `delete_expired`
      # for `TaskManager` to stop its work.
      class InMemory < TaskRegistry
        def initialize
          super
          @mutex = Mutex.new
          @tasks = {}
        end

        def save(task)
          @mutex.synchronize { @tasks[task.task_id] = task }
          task
        end

        def find(task_id)
          @mutex.synchronize do
            task = @tasks[task_id]
            task unless task.nil? || task.expired?
          end
        end

        def delete(task_id)
          @mutex.synchronize { @tasks.delete(task_id) }
        end

        def delete_expired
          @mutex.synchronize do
            expired = @tasks.values.select(&:expired?)
            expired.each { |task| @tasks.delete(task.task_id) }
            expired
          end
        end

        def size
          @mutex.synchronize { @tasks.size }
        end
      end
    end
  end
end
