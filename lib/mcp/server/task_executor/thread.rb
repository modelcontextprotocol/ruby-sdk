# frozen_string_literal: true

require_relative "../task_executor"

module MCP
  class Server
    class TaskExecutor
      # Runs task work on a bounded number of threads. Work submitted while every thread is busy waits its turn,
      # so the number of threads does not follow the number of tasks clients create; a waiting task stays `working`.
      # Threads are started on demand and end when no work is left. Work that never returns keeps its thread for good,
      # since a thread is not interrupted.
      class Thread < TaskExecutor
        DEFAULT_MAX_THREADS = 16

        # What a block can raise without the process being at fault. A thread carries on with the waiting work
        # after any of them; only an exception that is not the block's own, such as an interrupt, ends it.
        BLOCK_ERRORS = [StandardError, ScriptError, SystemStackError].freeze
        private_constant :BLOCK_ERRORS

        def initialize(max_threads: DEFAULT_MAX_THREADS)
          super()
          unless max_threads.is_a?(Integer) && max_threads.positive?
            raise ArgumentError, "max_threads must be a positive Integer"
          end

          @max_threads = max_threads
          @mutex = Mutex.new
          @pending = []
          @running = 0
        end

        def execute(&block)
          @mutex.synchronize do
            @pending << block
            next if @running >= @max_threads

            begin
              start_thread
            rescue ThreadError
              # The caller is told the work was not taken, so it must not run later on another thread.
              @pending.delete_if { |pending| pending.equal?(block) }
              raise
            end
          end
        end

        private

        # Called with the lock held.
        def start_thread
          @running += 1
          ::Thread.new { drain }
        rescue ThreadError
          @running -= 1
          raise
        end

        def drain
          drained = false
          while (block = next_block)
            begin
              block.call
            rescue *BLOCK_ERRORS
              # `TaskManager` records the outcome of the work it submits; a block that still raises must not
              # end the thread while work is waiting.
              nil
            end
          end
          drained = true
        ensure
          # An exception that is not the block's own ends this thread without passing through `next_block`,
          # which is where a thread gives its slot back. The slot is released here, and the work still waiting
          # gets a thread of its own.
          release_slot unless drained
        end

        def release_slot
          @mutex.synchronize do
            @running -= 1
            start_thread unless @pending.empty?
          end
        rescue ThreadError
          # The waiting work gets its thread with the next `execute`.
          nil
        end

        # Taking the next block and giving the slot back happen under one lock, so work submitted while
        # the last thread is leaving either finds that thread still draining or starts a new one.
        def next_block
          @mutex.synchronize do
            block = @pending.shift
            @running -= 1 unless block
            block
          end
        end
      end
    end
  end
end
