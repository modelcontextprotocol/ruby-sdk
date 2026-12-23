# frozen_string_literal: true

require "test_helper"

class TestTimeLimitTest < Minitest::Test
  def test_a_test_that_outlasts_the_limit_is_reported_as_an_error_and_the_next_one_still_runs
    # The methods are not named `test_*`, so that the suite does not run them by itself.
    limited = Class.new(Minitest::Test) do
      # On Windows every test already runs under the limit, and a second one around it would report the test twice.
      prepend TestTimeLimit unless ancestors.include?(TestTimeLimit)

      # Prepended after it, so that this limit is the one `TestTimeLimit#run` reads.
      prepend(Module.new { define_method(:time_limit) { 0.05 } })

      def waits_for_good
        sleep
      end

      def finishes
        assert(true)
      end
    end

    stuck = limited.new("waits_for_good").run
    finished = limited.new("finishes").run

    assert_equal(1, stuck.failures.size)
    assert_kind_of(Minitest::UnexpectedError, stuck.failures.first)
    assert_match(/#waits_for_good did not finish within 0.05 seconds/, stuck.failures.first.message)
    assert_predicate(finished, :passed?)
  end
end
