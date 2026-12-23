# frozen_string_literal: true

require "timeout"

# A time limit for each test. On Windows a test that waited for something that never came held the whole run
# until the CI job timed out, and the log named neither that test nor the ones after it. Under the limit
# such a test is reported as an error, and the run goes on to the next one.
module TestTimeLimit
  SECONDS = 10

  class Exceeded < StandardError; end

  def run
    Timeout.timeout(time_limit, Exceeded, "#{self.class}##{name} did not finish within #{time_limit} seconds") { super }
  rescue Exceeded => e
    # The limit passed outside the part of the run that records what a test raises.
    failures << Minitest::UnexpectedError.new(e)
    self.time ||= time_limit
    Minitest::Result.from(self)
  end

  def time_limit
    SECONDS
  end
end
