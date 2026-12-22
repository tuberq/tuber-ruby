# frozen_string_literal: true

class Tuber
  # Raises when a beanstalkd instance is no longer accessible.
  class NotConnected < RuntimeError; end

  # Why an http:// or https:// address couldn't be connected to, when there was
  # an answer but not a switch to tuber's protocol. It's the +cause+ of the
  # Tuber::NotConnected raised.
  #
  # @example
  #   rescue Tuber::NotConnected => e
  #     e.cause.status if e.cause.is_a?(Tuber::NotUpgraded) # => 502
  class NotUpgraded < IOError
    # @!attribute status
    #   @return [Integer, nil] the HTTP status, nil if it didn't answer in HTTP
    attr_reader :status

    def initialize(status, message)
      @status = status
      super(message)
    end

    # Whether trying again gets the same answer, until someone changes the
    # address or what it's allowed: it refused the client, or isn't an HTTP
    # port. Any other answer can be a proxy or a server that's starting.
    def permanent?
      [nil, 401, 403].include?(status)
    end
  end

  # A reply the client couldn't read: one the command can't have, as a word
  # no reply to it starts with, or something that isn't a number where the
  # reply has one (INSERTED one). It isn't a success, and not a refusal
  # either: what the command did is unknown, as when the connection drops
  # before the reply, so a put may have stored its job. The client can't
  # tell where the next reply starts, so it drops the socket, and the next
  # command reconnects.
  #
  # @example
  #   rescue Tuber::MalformedReply => e
  #     e.reply # => "STORED 1"
  #     e.cmd   # => "put 0 0 60 5"
  class MalformedReply < IOError
    # @!attribute reply
    #   @return [String] the reply's line, without its CRLF
    # @!attribute cmd
    #   @return [String] the command's line, without its body
    attr_reader :reply, :cmd

    # @param [String] reply The reply's line
    # @param [String] cmd The command, which can have its body after its line
    def initialize(reply, cmd)
      @reply = reply.to_s.chomp
      @cmd = cmd.to_s[/\A[^\r\n]*/]
      super("#{@cmd.inspect} was answered #{@reply.inspect}, which isn't a reply it can have: " \
            "what it did is unknown")
    end
  end

  # Another client has taken over this connection's session, which had the same
  # ID. The connection starts a new one and sends the command again, as it
  # wasn't run, so no caller sees this (see Tuber::Session).
  #
  # @api private
  class SessionTaken < IOError; end

  # Raises when the tube name specified is invalid: before anything is sent,
  # for one that isn't up to 200 bytes of letters, digits and - + / ; . $ _
  # ( ) not starting with -, or when the server refuses it.
  class InvalidTubeName < RuntimeError; end
  # Raises when a job has not been reserved properly.
  class JobNotReserved < RuntimeError; end

  # Abstract class for errors that occur when a command does not complete successfully.
  class UnexpectedResponse < RuntimeError
    # Set of status states that are considered errors
    ERROR_STATES = %w(OUT_OF_MEMORY OUT_OF_STORAGE INTERNAL_ERROR
      BAD_FORMAT UNKNOWN_COMMAND JOB_TOO_BIG DRAINING
      TIMED_OUT DEADLINE_SOON NOT_FOUND NOT_IGNORED EXPECTED_CRLF)

    # @!attribute status
    #   @return [String] returns beanstalkd response status
    #   @example @ex.status # => "NOT_FOUND"
    # @!attribute cmd
    #   @return [String] returns beanstalkd request command
    #   @example @ex.cmd # => "stats-job 23"
    attr_reader :status, :cmd

    # @!attribute inserted
    #   @return [Array<Hash>, nil] for an error raised by Tube#put_batch, the
    #     results of the jobs that got in before the refusal: always the
    #     batch's first jobs, so +jobs.drop(error.inserted.size)+ is the refused
    #     job and the ones never tried. nil for an error from any other call.
    #   @example
    #     rescue Tuber::OutOfStorageError => e
    #       retry_later(jobs.drop(e.inserted.size)) if e.inserted
    attr_reader :inserted

    # Initialize unexpected response error
    #
    # @param [Tuber::UnexpectedResponse] status Unexpected response object
    # @param [String] cmd Beanstalkd request command
    # @param [String, nil] message Overrides the default "Response failed with: <status>"
    #
    # @example
    #   Tuber::UnexpectedResponse.new(NotFoundError, 'bury 123')
    #
    def initialize(status, cmd, message = nil)
      @status, @cmd = status, cmd
      super(message || "Response failed with: #{status}")
    end

    # Translate beanstalkd error status to ruby Exeception
    #
    # A status with no error class of its own, such as one a newer server
    # added, is a plain UnexpectedResponse, so `rescue
    # Tuber::UnexpectedResponse` still catches it.
    #
    # @param [String] status Beanstalkd error status
    # @param [String] cmd Beanstalkd request command
    #
    # @return [Tuber::UnexpectedResponse] Exception for the status provided
    # @example
    #   Tuber::UnexpectedResponse.from_status('NOT_FOUND', 'bury 123') # => #<Tuber::NotFoundError>
    #   Tuber::UnexpectedResponse.from_status('BAD_OWNER', 'list-schedules') # => #<Tuber::UnexpectedResponse>
    #
    def self.from_status(status, cmd)
      name = status.to_s.split('_').map(&:capitalize).join
      name << "Error" unless name.end_with?("Error")
      klass = Tuber.const_get(name, false) if name.match?(/\A[A-Z]\w*\z/) && Tuber.const_defined?(name, false)
      klass = UnexpectedResponse unless klass.is_a?(Class) && klass <= UnexpectedResponse
      klass.new(status, cmd)
    end
  end

  # Tags every error Tube#put_batch raises that the server or the
  # connection caused, whatever its class: a refusal (a
  # Tuber::UnexpectedResponse), a dropped connection (EOFError,
  # Errno::ECONNRESET, IO::TimeoutError, ...) or a reconnect that failed
  # (Tuber::NotConnected). The error keeps its class, so a rescue that caught
  # it before still does. Rescue this instead to learn which jobs got in.
  #
  # Jobs go in order, so they fall in three runs:
  #
  # - +jobs.first(e.inserted.size)+ got in. #inserted holds their results.
  # - +jobs.drop(e.inserted.size).first(e.in_doubt)+ may have got in: the
  #   connection failed after they were sent, before the reply said. Any
  #   that did are the first of them.
  # - +jobs.drop(e.inserted.size + e.in_doubt)+ were never sent, and can be
  #   sent again as they are.
  #
  # #in_doubt is 0 unless the connection failed with jobs sent and their
  # reply unread: then it is the jobs of the put-batch sent last, or 1 where
  # the server has no put-batch. It can count a job that wasn't sent, but
  # never leaves out one that was. Jobs with +idp:+ keys can be sent again
  # from the first in doubt: the server takes each only once.
  #
  # @example
  #   begin
  #     tube.put_batch(jobs)
  #   rescue Tuber::PutBatchFailure => e
  #     unsent = jobs.drop(e.inserted.size + e.in_doubt)
  #     maybe = jobs.drop(e.inserted.size).first(e.in_doubt)
  #   end
  module PutBatchFailure
    # @!attribute inserted
    #   @return [Array<Hash>] the results of the jobs that got in, each what
    #     Tube#put returns, in order
    # @!attribute in_doubt
    #   @return [Integer] how many jobs after those may have got in
    attr_reader :inserted, :in_doubt

    # Tags +error+ with what the call it ended got done: the results of the
    # jobs that got in, and how many after those may have. Tube#put_batch
    # tags every error it raises this way.
    #
    # Call it yourself to make the error a put_batch would raise: in a
    # wrapper that sends jobs over more than one call, to count what got in
    # from the first of its own jobs, not the first of the last call's; or
    # in a test, to stand in for a failed put_batch.
    #
    # +error+ keeps its class, so a rescue that caught it before still does.
    # It is changed, not copied. Tagging an error that is already tagged
    # replaces what it said.
    #
    # @param [Exception] error the error to tag
    # @param [Array<Hash>] inserted the results of the jobs that got in, in
    #   order, each what Tube#put returns
    # @param [Integer] in_doubt how many jobs after those may have got in
    # @return [Exception] +error+
    # @example A second send, counted from the first job
    #   begin
    #     tube.put_batch(jobs)
    #   rescue Tuber::PutBatchFailure => e
    #     # Every job has an idp: key, so the ones in doubt can go again.
    #     begin
    #       e.inserted + tube.put_batch(jobs.drop(e.inserted.size))
    #     rescue Tuber::PutBatchFailure => again
    #       raise Tuber::PutBatchFailure.tag(again, e.inserted + again.inserted, again.in_doubt)
    #     end
    #   end
    # @example A failure in a test
    #   Tuber::PutBatchFailure.tag(EOFError.new("end of file reached"), [{status: "INSERTED", id: "1"}], 1)
    # @api public
    def self.tag(error, inserted, in_doubt)
      error.extend(self)
      error.instance_variable_set(:@inserted, inserted)
      error.instance_variable_set(:@in_doubt, in_doubt)
      error
    end
  end

  # Raises when the beanstalkd instance runs out of memory
  class OutOfMemoryError < UnexpectedResponse; end
  # Raises when a persistent Tuber server's disk budget (--max-storage-bytes) is spent
  class OutOfStorageError < UnexpectedResponse; end
  # Raises when the beanstalkd instance is draining and new jobs cannot be inserted
  class DrainingError < UnexpectedResponse; end
  # Raises when beanstalkd couldn't queue a job being released, for want of
  # memory above all, and buried it instead. It runs again only once it's
  # kicked. The client no longer holds it. Tuber never does this.
  class BuriedError < UnexpectedResponse; end
  # Raises when the job or tube cannot be found
  class NotFoundError < UnexpectedResponse; end
  # Raises when the job reserved is going to be released within a second.
  class DeadlineSoonError < UnexpectedResponse; end
  # Raises when a beanstalkd has an internal error.
  class InternalError < UnexpectedResponse; end
  # Raises when a command was not properly formatted.
  class BadFormatError < UnexpectedResponse; end
  # Raises when a command was sent that is unknown.
  class UnknownCommandError < UnexpectedResponse; end
  # Raises when command does not have proper CRLF suffix.
  class ExpectedCrlfError < UnexpectedResponse; end
  # Raises when the body of a job was too large.
  class JobTooBigError < UnexpectedResponse; end
  # Raises when a job was attempted to be reserved but the timeout occurred.
  class TimedOutError < UnexpectedResponse; end
  # Raises when a tube could not be ignored because it is the last watched tube.
  class NotIgnoredError < UnexpectedResponse; end

  # Raises when a Tuber server refuses a schedule sync (see Tuber::Schedules#sync).
  #
  # Unless #applied? is true, nothing changed: the owner's previous schedule
  # is still the one in effect.
  class ScheduleSyncError < UnexpectedResponse
    # @!attribute owner
    #   @return [String] the owner whose sync was refused
    # @!attribute entry
    #   @return [String, nil] the entry tuber refused, nil when it refused the
    #     sync as a whole (on begin or commit)
    attr_reader :owner, :entry

    # @param [String] status The server's reply, e.g. "BAD_SCHEDULE"
    # @param [String] cmd The command it refused
    # @param [String] owner The owner being synced
    # @param [String, nil] entry The refused entry's name
    def initialize(status, cmd, owner:, entry: nil)
      @owner, @entry = owner, entry
      super(status, cmd, describe(status, cmd, owner, entry))
    end

    # True when the new set is live despite the error: the commit took effect
    # in memory but tuber couldn't write it to disk (INTERNAL_ERROR). A tuber
    # restart before the next successful sync brings back the previous set.
    #
    # @return [Boolean]
    def applied?
      cmd == 'schedule-commit' && status == 'INTERNAL_ERROR'
    end

    private

    def describe(status, cmd, owner, entry)
      if entry
        "tuber refused schedule #{entry.inspect} (#{status}): #{cmd}. " \
          "Nothing changed: #{owner.inspect}'s previous schedule is still in effect."
      elsif cmd == 'schedule-commit' && status == 'INTERNAL_ERROR'
        "#{owner.inspect}'s new schedule is live, but tuber couldn't write it to disk " \
          "(INTERNAL_ERROR). A tuber restart before the next successful sync brings back the previous one."
      elsif cmd == 'schedule-commit'
        "tuber refused #{owner.inspect}'s schedule on commit (#{status}). " \
          "Nothing changed: the previous schedule is still in effect."
      elsif status == 'UNKNOWN_COMMAND'
        "this server has no recurring schedules (UNKNOWN_COMMAND to #{cmd.inspect}): " \
          "it is beanstalkd, or a tuber older than the scheduler."
      else
        "tuber refused to begin a schedule sync for #{owner.inspect} (#{status})."
      end
    end
  end
end
