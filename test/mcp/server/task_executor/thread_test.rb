# frozen_string_literal: true

require "test_helper"

module MCP
  class Server
    class TaskExecutor
      class ThreadTest < ActiveSupport::TestCase
        test "runs no more blocks at once than max_threads, and runs them all" do
          executor = Thread.new(max_threads: 2)
          mutex = Mutex.new
          running = 0
          peak = 0
          started = Queue.new
          gate = Queue.new
          done = Queue.new

          6.times do
            executor.execute do
              mutex.synchronize do
                running += 1
                peak = [peak, running].max
              end
              started << :ok
              gate.pop
              mutex.synchronize { running -= 1 }
              done << :ok
            end
          end

          # Two blocks have started and wait at the gate; the other four have no thread to start on.
          2.times { started.pop }
          assert_equal 2, mutex.synchronize { running }
          6.times { gate << :go }
          6.times { done.pop }

          assert_equal 2, peak
        end

        test "keeps running the work that waits when a block raises" do
          executor = Thread.new(max_threads: 1)
          done = Queue.new

          executor.execute { raise "boom" }
          executor.execute { done << :ok }

          assert_equal :ok, done.pop
        end

        test "keeps its thread for the waiting work when a block raises what a tool can raise" do
          executor = Thread.new(max_threads: 1)
          threads = Queue.new
          gate = Queue.new

          # The first block is held until the second is queued: a thread that finds no work waiting ends,
          # and the second block would then rightly get a thread of its own.
          executor.execute do
            threads << ::Thread.current
            gate.pop
            raise NotImplementedError, "todo"
          end
          executor.execute { threads << ::Thread.current }
          gate << :go

          assert_same threads.pop, threads.pop
        end

        test "gives the slot back and runs the waiting work when a block raises an exception that is not its own" do
          executor = Thread.new(max_threads: 1)
          done = Queue.new
          previous = ::Thread.report_on_exception
          ::Thread.report_on_exception = false

          executor.execute { raise Interrupt, "stop" }
          executor.execute { done << :ok }

          assert_equal :ok, done.pop
          assert wait_until { executor.instance_variable_get(:@running).zero? }, "a slot was not given back"
        ensure
          ::Thread.report_on_exception = previous
        end

        test "does not keep work whose thread could not be started" do
          executor = Thread.new(max_threads: 1)
          ran = false
          ::Thread.stubs(:new).raises(ThreadError, "can't create Thread")

          assert_raises(ThreadError) { executor.execute { ran = true } }
          ::Thread.unstub(:new)

          done = Queue.new
          executor.execute { done << :ok }

          assert_equal :ok, done.pop
          refute ran
          assert_empty executor.instance_variable_get(:@pending)
        ensure
          ::Thread.unstub(:new)
        end

        test "starts a thread again for work submitted after the earlier work ended" do
          executor = Thread.new(max_threads: 1)
          done = Queue.new

          executor.execute { done << :first }
          assert_equal :first, done.pop
          # Once the first thread has given its slot back, the next work can only run on a new one.
          assert wait_until { executor.instance_variable_get(:@running).zero? }, "the first thread did not end"
          executor.execute { done << :second }

          assert_equal :second, done.pop
        end

        test "rejects a max_threads that is not a positive Integer" do
          [0, -1, 1.5, nil].each do |value|
            assert_raises(ArgumentError) { Thread.new(max_threads: value) }
          end
        end

        private

        # Polls for a state another thread is about to reach, for at most five seconds.
        def wait_until
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
          until yield
            return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

            sleep(0.005)
          end
          true
        end
      end
    end
  end
end
