# frozen_string_literal: true

require "json"
require_relative "task"

module MCP
  class Server
    # What `TaskManager` writes to the `task_store:` of a server for each of its tasks, and reads back for a task of
    # another process: a JSON document with the owner of the task, the time its retention ends, and what `tasks/get`
    # answers for it. The format belongs to the SDK and may change between releases; a store keeps the string as it is.
    #
    # @api private
    module TaskRecord
      # The members a task carries in one status only, and that status.
      STATUS_MEMBERS = {
        "result" => Task::STATUS_COMPLETED,
        "error" => Task::STATUS_FAILED,
        "inputRequests" => Task::STATUS_INPUT_REQUIRED,
      }.freeze

      # The members of a record that are served. Nothing else it might carry is passed on to a client.
      MEMBERS = (["taskId", "status", "statusMessage", "createdAt", "lastUpdatedAt", "ttlMs", "pollIntervalMs"] + STATUS_MEMBERS.keys).freeze

      class << self
        def dump(task)
          raise ArgumentError, "The owner of the task cannot be written to a record" unless recordable?(task.owner)

          JSON.generate(owner: task.owner, expiresAt: expires_at(task).to_f, task: task.to_detailed_hash)
        end

        # What `tasks/get` answers for the task of `task_id`, read from `document`, or `nil` when the document is not
        # the record of that task, names another owner, has outlived its retention, or does not have the shape of a task.
        # A store keeps strings and decides nothing, so whom the record is for and how long are checked here.
        # What the task says, its result included, is the word of whoever wrote the record.
        def load(document, task_id:, owner:, now: Time.now.utc)
          return unless document.is_a?(String) && recordable?(owner)

          record = JSON.parse(document)
          return unless record.is_a?(Hash) && record.key?("owner") && record["owner"] == owner

          expires_at = record["expiresAt"]
          return unless expires_at.is_a?(Numeric) && expires_at.finite? && now.to_f < expires_at

          detailed = record["task"]
          return unless detailed.is_a?(Hash) && detailed["taskId"] == task_id && well_formed?(detailed)

          detailed.slice(*MEMBERS)
        rescue JSON::ParserError
          nil
        end

        def expires_at(task)
          task.created_at + (task.ttl_ms / 1000.0)
        end

        private

        # An owner is `nil`, for a server that verifies no token, or the issuer, subject and client of a token.
        # Only those compare equal after a round trip through JSON.
        def recordable?(owner)
          owner.nil? || (owner.is_a?(Array) && owner.all? { |part| part.nil? || part.is_a?(String) })
        end

        def well_formed?(detailed)
          status = detailed["status"]
          return false unless Task::ALL_STATUSES.include?(status)
          return false unless detailed["createdAt"].is_a?(String) && detailed["lastUpdatedAt"].is_a?(String)
          return false unless optional?(detailed, "ttlMs", Integer) && optional?(detailed, "pollIntervalMs", Integer)
          return false unless optional?(detailed, "statusMessage", String)

          STATUS_MEMBERS.all? do |name, its_status|
            detailed[name].nil? || (status == its_status && detailed[name].is_a?(Hash))
          end
        end

        def optional?(detailed, name, type)
          detailed[name].nil? || detailed[name].is_a?(type)
        end
      end
    end

    # A task that another process runs, as its record reports it. It can be read, and nothing else:
    # the process that runs a task is the only one that changes it.
    #
    # @api private
    class RemoteTask
      attr_reader :task_id

      def initialize(detailed)
        @task_id = detailed["taskId"]
        @detailed = detailed.transform_keys(&:to_sym).freeze
      end

      def status
        @detailed[:status]
      end

      def terminal?
        Task::TERMINAL_STATUSES.include?(status)
      end

      def to_detailed_hash
        @detailed
      end
    end
  end
end
