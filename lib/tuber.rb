# frozen_string_literal: true

require 'thread' unless defined?(Mutex)

%w(version configuration errors reply_body http_address backoff outage session fair_lock connection tube job stats schedules cons rates capacity worker).each do |f|
  require "tuber/#{f}"
end

class Tuber

  # @!attribute connection
  #   @return <Tuber::Connection> returns the associated connection object
  attr_reader :connection

  # Initialize new instance of Tuber
  #
  # @param [String] address in the form "host:port", "unix:path" for a server
  #   listening on a Unix socket, or "http://host" or "https://host" for
  #   tuber's --http-port or a proxy in front of it
  # @param [Boolean, String, nil] session Whether to keep the jobs it has
  #   reserved when its connection drops or tuber restarts, rather than have
  #   them go back to the queue and run twice (Tuber after 0.30.0). nil for
  #   the configured default (see Tuber::Configuration#sessions), which is
  #   to. A name, such as "worker-1", lets a worker that was killed and started
  #   again under it give its old jobs back at once: only one client may use
  #   it at a time. Without a name the session has a random ID.
  # @example
  #   Tuber.new('127.0.0.1:11300')
  #   Tuber.new('unix:/run/tuber.sock')
  #   Tuber.new('https://queue.example.com')
  #
  #   ENV['TUBER_URL'] = '127.0.0.1:11300'
  #   @b = Tuber.new
  #   @b.connection.host # => '127.0.0.1'
  #   @b.connection.port # => '11300'
  #
  def initialize(address=nil, session: nil)
    @connection =  Connection.new(address, session: session)
  end

  # Returns Tuber::Tubes object for accessing tube related functions.
  #
  # @return [Tuber::Tubes] tubes object
  # @api public
  def tubes
    @tubes ||= Tuber::Tubes.new(self)
  end

  # Returns Tuber::Jobs object for accessing job related functions.
  #
  # @return [Tuber::Jobs] jobs object
  # @api public
  def jobs
    @jobs ||= Tuber::Jobs.new(self)
  end

  # Returns Tuber::Stats object for accessing beanstalk stats.
  #
  # @return [Tuber::Stats] stats object
  # @api public
  def stats
    @stats ||= Stats.new(self)
  end

  # Returns Tuber::Schedules object for the server's recurring schedules
  # (Tuber only).
  #
  # @return [Tuber::Schedules] schedules object
  # @api public
  def schedules
    @schedules ||= Schedules.new(self)
  end

  # Returns Tuber::Cons object for the limits of the server's `con:` keys:
  # how many of each key's jobs run at once (Tuber 0.22.0+).
  #
  # @return [Tuber::Cons] cons object
  # @api public
  def cons
    @cons ||= Cons.new(self)
  end

  # Returns Tuber::Rates object for the intervals of the server's `rate:`
  # keys: how often each key's jobs start (Tuber 0.24.0+).
  #
  # @return [Tuber::Rates] rates object
  # @api public
  def rates
    @rates ||= Rates.new(self)
  end

  # How full the server is against its two put budgets, memory
  # (`--max-jobs-size`) and disk (`--max-storage-bytes`), from one `stats`
  # round trip. Nothing is cached: each call asks the server.
  #
  # On beanstalkd, or a Tuber that doesn't report a budget, that budget reads
  # as unknown rather than raising.
  #
  # @return [Tuber::Capacity]
  # @example
  #  @tuber_instance.capacity.fraction # => 0.42, the fuller budget
  # @api public
  def capacity
    Capacity.from_stats(connection.transmit('stats')[:body])
  end

  # Puts the server into drain mode, rejecting new puts.
  #
  # @return [Hash] Response from beanstalkd
  # @example
  #  @tuber_instance.drain
  #
  def drain
    connection.transmit("drain")
  end

  # Takes the server out of drain mode, allowing new puts.
  #
  # @return [Hash] Response from beanstalkd
  # @example
  #  @tuber_instance.undrain
  #
  def undrain
    connection.transmit("undrain")
  end

  # Re-establishes the connection and replays its tube state: watched tubes
  # with their weights, the used tube, and the reserve mode.
  #
  # Use this rather than building a new Tuber when a connection drops — a new
  # client starts with no tube state and, by default, gets a single connect
  # attempt, so it loses a race a reconnect would have won.
  #
  # @param [Integer, nil] tries Maximum number of connect attempts, nil for the
  #   configured default (see Tuber::Configuration#connect_retries)
  # @param [Numeric, nil] retry_interval Seconds between attempts, nil for the
  #   configured default
  # @return [Tuber] self
  # @raise [Tuber::NotConnected] Every connect attempt failed
  # @example
  #  @tuber_instance.reconnect!
  #
  def reconnect!(tries: nil, retry_interval: nil)
    connection.reconnect!(tries: tries, retry_interval: retry_interval)
    self
  end

  # Closes the related connection
  #
  # @example
  #  @tuber_instance.close
  #
  def close
    connection.close if connection
  end

  protected

  class << self
    # Yields a configuration block
    #
    # @example
    #   Tuber.configure do |config|
    #     config.job_parser = lamda { |body| Yaml.load(body)}
    #   end
    #
    def configure(&block)
      yield(configuration) if block_given?
      configuration
    end

    # Returns the configuration options set for Backburner
    #
    # @example
    #   Tuber.configuration.default_put_ttr => 120
    #
    def configuration
      @_configuration ||= Configuration.new
    end

    # The job this thread is running, under Tuber::Worker or
    # Tuber::Jobs#process!, or nil. Code far from the job can ask, such as a
    # put with an `idp:` key: one that's answered with this job's id is a
    # duplicate of the job that's making it.
    #
    # It's the thread's, so it's there inside an Enumerator too, which has a
    # Thread.current[] of its own, but not in a thread the job starts.
    #
    # A lane of a worker's with batches has several, and this is nil there. Its
    # block can say which it's on, with #with_current_job.
    #
    # @return [Tuber::Job, nil]
    # @example
    #   Tuber.current_job.touch if Tuber.current_job
    #
    def current_job
      Thread.current.thread_variable_get(:tuber_current_job)
    end

    # Runs the block with +job+ as #current_job, for a worker loop of your own.
    #
    # @param [Tuber::Job] job
    # @return What the block returns
    # @example
    #   Tuber.with_current_job(job) { import(job.body) }
    #
    def with_current_job(job)
      before = current_job
      Thread.current.thread_variable_set(:tuber_current_job, job)
      yield
    ensure
      Thread.current.thread_variable_set(:tuber_current_job, before)
    end
  end
end # Tuber
