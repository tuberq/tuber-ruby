# frozen_string_literal: true

# test/worker_test.rb

require File.expand_path('../test_helper', __FILE__)
require File.expand_path('../outage_proxy', __FILE__)

describe Tuber::Worker do
  before do
    @beanstalk = Tuber.new(tuber_address) # for what other clients see and do
    @tube = @beanstalk.tubes.find('worker_test')
    @tube.clear
    @logged = Queue.new
    logged = @logged
    logger = Object.new
    logger.define_singleton_method(:warn) { |message| logged << message }
    Tuber.configuration.logger = logger
    Tuber.configuration.connect_retry_interval = 0.01
    Tuber::Worker::Lane.any_instance.stubs(:rand).returns(0.5) # no jitter
    @done = Queue.new
    @workers = []
  end

  after do
    @workers.each do |worker, thread|
      next unless thread.alive?

      worker.stop!
      @tube.put('wake up') # rather than wait out the reserve
      thread.join(12) || thread.kill
    end
    @proxy.stop rescue nil if @proxy
    Tuber.configuration.logger = nil
    Tuber.configuration.connect_retry_interval = 1
  end

  # Runs a worker with one lane on the test's tube, in a thread. +options+ are
  # the lane's, but for the worker's own.
  def work(address: tuber_address, session: nil, shutdown_timeout: 8, on_connect: nil, on_error: nil, **options, &block)
    worker = Tuber::Worker.new(address, session: session, shutdown_timeout: shutdown_timeout)
    worker.lane(tubes: @tube.name, **options, &block)
    worker.on_connect(&on_connect) if on_connect
    worker.on_error(&on_error) if on_error
    start(worker)
    worker
  end

  # @return [Thread] Its value is what #run raised, or nil
  def start(worker)
    thread = Thread.new do
      worker.run
      nil
    rescue Exception => e # rubocop:disable Lint/RescueException
      e
    end
    @workers << [worker, thread]
    thread
  end

  # What #run raised, once it's over.
  def result
    thread = @workers.last.last
    assert thread.join(12), "the worker didn't stop"
    thread.value
  end

  def stop(worker)
    worker.stop!
    result
  end

  def take(queue = @done)
    Timeout.timeout(12) { queue.pop }
  end

  def logged
    Array.new(@logged.size) { @logged.pop }
  end

  def eventually(message)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 6
    until yield
      flunk(message) if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.01
    end
  end

  def state(put)
    @beanstalk.jobs.find(put[:id])&.stats&.state
  rescue Tuber::NotFoundError
    nil
  end

  def reason(put)
    @beanstalk.jobs.find(put[:id]).stats.bury_reason
  end

  describe 'a job' do
    it "is deleted once the block returns" do
      put = @tube.put('one')
      work { |job| @done << [job.class, job.body] }

      assert_equal [Tuber::Job, 'one'], take
      eventually("not deleted") { state(put).nil? }
      assert_empty logged
    end

    it "is buried with the error's class as its reason, and the next one runs" do
      put = @tube.put('bad')
      worker = work do |job|
        raise KeyError, "no such key\nsecond line" if job.body == 'bad'

        @done << job.body
      end
      @tube.put('good')

      assert_equal 'good', take
      eventually("not buried") { state(put) == 'buried' }
      assert_equal 'KeyError', reason(put) if bury_reasons?
      assert_nil stop(worker)
      message, *rest = logged
      assert_match(/\A\[tuber\] job #{put[:id]} failed: KeyError: no such key at .*worker_test\.rb/, message)
      assert_empty rest
    end

    it "is buried for an error that isn't a StandardError but is the job's own" do
      put = @tube.put('one')
      work { raise NotImplementedError }
      eventually("not buried") { state(put) == 'buried' }
    end

    it "is left as the block left it" do
      released, buried, raised = %w[release bury raise].map { |body| @tube.put(body) }
      worker = work do |job|
        case job.body
        when 'release' then job.release(delay: 100)
        when 'bury' then job.bury
        when 'raise'
          job.release(delay: 100)
          raise 'after it was settled'
        end
        @done << 1
      end
      2.times { take }
      eventually("not run") { state(raised) == 'delayed' }
      stop(worker)

      assert_equal %w[delayed buried delayed], [released, buried, raised].map { |put| state(put) }
    end

    it "is Tuber.current_job while it runs, also inside an Enumerator" do
      @tube.put('one')
      worker = work do |job|
        inside = Enumerator.new { |yielder| yielder << Tuber.current_job }
        @done << [job, Tuber.current_job, inside.next]
      end

      job, current, inside = take
      assert_same job, current
      assert_same job, inside
      assert_nil Tuber.current_job
      stop(worker)
    end

    it "can take longer than its ttr" do
      put = @tube.put('slow', ttr: 1)
      worker = work(threads: 2) do |job| # the other thread would take it if it went back
        sleep 2.5
        stats = @beanstalk.jobs.find(job.id).stats
        @done << [stats.state, stats.reserves, stats.timeouts]
      end

      assert_equal ['reserved', 1, 0], take
      eventually("not deleted") { state(put).nil? }
      stop(worker)
      assert_empty logged
    end

    it "that's gone when it finishes is logged, and the worker goes on" do
      require_cancel!
      put = @tube.put('cancelled')
      work do |job|
        @beanstalk.jobs.cancel(job.id) if job.body == 'cancelled'
        @done << job.body
      end
      @tube.put('next')

      assert_equal %w[cancelled next], [take, take]
      assert_match(/couldn't delete job #{put[:id]}, which may run again: Tuber::NotFoundError/, take(@logged))
    end
  end

  describe 'retries' do
    before do
      @retry_delay = Tuber::Worker::Lane.send(:remove_const, :RETRY_DELAY)
      Tuber::Worker::Lane.const_set(:RETRY_DELAY, 0)
    end

    after do
      Tuber::Worker::Lane.send(:remove_const, :RETRY_DELAY)
      Tuber::Worker::Lane.const_set(:RETRY_DELAY, @retry_delay)
    end

    it "release the job until they run out, then it's buried" do
      put = @tube.put('one')
      work(retries: 2) do
        @done << 1
        raise 'again'
      end
      3.times { take }
      eventually("not buried") { state(put) == 'buried' }

      assert_equal 2, @beanstalk.jobs.find(put[:id]).stats.releases
      assert_equal 0, @done.size
    end

    it "start again when the job is kicked" do
      require_cancel! # the version with releases-since-kick
      put = @tube.put('one')
      work(retries: 1) do
        @done << 1
        raise 'again'
      end
      2.times { take }
      eventually("not buried") { state(put) == 'buried' }
      @beanstalk.jobs.find(put[:id]).kick
      2.times { take }
      eventually("not buried again") { state(put) == 'buried' }

      assert_equal 2, @beanstalk.jobs.find(put[:id]).stats.releases
    end
  end

  it "waits longer before each retry, up to a limit" do
    lane = Tuber::Worker::Lane.new(tubes: 'a', threads: 1, batch: nil, retries: 20, keep_alive: 60, handler: proc {})
    job = Struct.new(:reserve_stats)
    stats = Struct.new(:releases, :releases_since_kick)
    delays = [0, 1, 2, 6, 19, 20].map { |n| lane.retry_delay(job.new(stats.new(n, nil))) }

    assert_equal [5, 10, 20, 300, 300, nil], delays
    assert_equal 5, lane.retry_delay(job.new(stats.new(50, 0)))
  end

  describe 'a batch' do
    before { require_tuber! }

    it "is given together, and what the block didn't settle is deleted" do
      puts = Array.new(5) { |i| @tube.put("job #{i}") }
      worker = work(batch: 4) do |jobs|
        jobs.first.bury if jobs.size == 4
        @done << jobs.map(&:body)
      end

      assert_equal [['job 0', 'job 1', 'job 2', 'job 3'], ['job 4']], [take, take]
      stop(worker)
      assert_equal ['buried', nil, nil, nil, nil], puts.map { |put| state(put) }
      assert_empty logged
    end

    it "that fails is buried, but for the jobs that were settled" do
      puts = Array.new(3) { |i| @tube.put("job #{i}") }
      told = Queue.new
      worker = work(batch: 10, on_error: ->(error, jobs) { told << [error.message, jobs.size] }) do |jobs|
        jobs.first.delete
        raise 'search is down'
      end

      assert_equal ['search is down', 3], take(told)
      eventually("not buried") { puts.map { |put| state(put) } == [nil, 'buried', 'buried'] }
      stop(worker)
      assert_match(/a batch of 3 failed: RuntimeError: search is down/, logged.first)
    end

    it "has no current job until the block names one" do
      @tube.put('one')
      work(batch: 10) do |jobs|
        @done << [Tuber.current_job, Tuber.with_current_job(jobs.first) { Tuber.current_job.body }]
      end
      assert_equal [nil, 'one'], take
    end
  end

  describe 'an on_error' do
    it "is told of the error and the job" do
      @tube.put('one')
      told = Queue.new
      work(on_error: ->(error, job) { told << [error.class, job.body] }) { raise KeyError }
      assert_equal [KeyError, 'one'], take(told)
    end

    it "that raises is logged, and the job is still buried" do
      put = @tube.put('one')
      work(on_error: ->(*) { raise 'the tracker is down' }) { raise KeyError }
      eventually("not buried") { state(put) == 'buried' }
      assert_match(/on_error raised RuntimeError: the tracker is down/, logged.last)
    end
  end

  describe 'an on_connect' do
    it "is given each thread's client, before it takes a job" do
      clients = Queue.new
      2.times { @tube.put('x') }
      work(threads: 2, on_connect: ->(client) { sleep 0.2; clients << client }) do |job|
        @done << [job.client, clients.size]
        sleep 0.5
      end
      ran = [take, take]

      assert_equal 2, clients.size
      assert_equal Array.new(2) { clients.pop.object_id }.sort, ran.map { |client, _| client.object_id }.sort
      assert_operator ran.first.last, :>=, 1
    end

    it "can give a key its limit" do
      require_cons!
      key = "worker-test-#{rand(1 << 30)}"
      2.times { @tube.put('x', con: key) }
      started = Queue.new
      work(threads: 2, on_connect: ->(client) { client.cons.default(key, limit: 2) }) do
        started << 1
        sleep 0.01 until started.size == 2 # which one at a time never is
        @done << 1
      end

      take
      take
    ensure
      @beanstalk.cons.set(key, limit: nil) if key
    end

    it "can change how a lane's weights work" do
      require_tuber!
      @tube.put('x')
      worker = Tuber::Worker.new(tuber_address)
      worker.lane(tubes: { @tube.name => 2, 'worker_test_other' => 1 }) do |job|
        @done << job.client.connection.instance_variable_get(:@reserve_mode).to_s
      end
      worker.on_connect { |client| client.tubes.reserve_mode(:weighted) }
      start(worker)

      assert_equal 'weighted', take
    end

    it "that raises stops the worker, and run raises why" do
      put = @tube.put('x')
      work(on_connect: ->(_) { File.read('/no/such/limits.yml') }) {}

      assert_instance_of Errno::ENOENT, result
      assert_equal 'ready', state(put)
      assert_empty logged
    end

    it "isn't called again when the client reconnects, and is when it never got through" do
      @proxy = OutageProxy.new(tuber_host, tuber_port)
      calls = Queue.new
      connect = lambda do |client|
        calls << client
        @proxy.stop if calls.size == 1
        client.tubes.all
      end
      work(address: "127.0.0.1:#{@proxy.port}", on_connect: connect) { |job| @done << [job.body, job.client] }
      assert_match(/waiting for the server: Tuber::NotConnected/, take(@logged))
      @proxy.start
      @tube.put('one')
      body, client = take
      assert_equal 'one', body
      assert_equal 2, calls.size
      refute_same calls.pop, client
      assert_same calls.pop, client

      @proxy.stop
      @proxy.start
      @tube.put('two')
      assert_equal ['two', client], take
      assert_equal 0, calls.size
    end

    it "that's still running when the worker has to stop has its client closed" do
      worker = work(shutdown_timeout: 0.1, on_connect: ->(client) { @done << client; sleep }) {}
      client = take

      assert_nil stop(worker)
      assert_nil client.connection.connection
    end
  end

  describe 'lanes' do
    it "run at once, each on its own threads and tubes" do
      other = @beanstalk.tubes.find('worker_test_other')
      worker = Tuber::Worker.new(tuber_address)
      worker.lane(tubes: @tube.name, threads: 2) do |job|
        @done << [job.tube, Thread.current.name]
        sleep 0.5
      end
      worker.lane(tubes: [other.name]) { |job| @done << [job.tube, Thread.current.name] }
      2.times { @tube.put('x') }
      other.put('y')
      start(worker)

      assert_equal [[@tube.name, 'tuber-1'], [@tube.name, 'tuber-2'], [other.name, 'tuber-3']], [take, take, take].sort
    end

    it "with weights watch each tube with its own, and no other tube" do
      require_tuber!
      lane = Tuber::Worker::Lane.new(tubes: { fast: 6, 'slow' => 2 }, threads: 1, batch: nil, retries: 0,
                                     keep_alive: 60, handler: proc {})
      client = Tuber.new(tuber_address)
      sent = record_commands(client)
      lane.watch(client)

      assert_equal ['reserve-mode weighted-fair', 'watch fast 6', 'watch slow 2', 'ignore default'], sent
      assert_equal %w[fast slow], client.tubes.watched.map(&:name).sort
    ensure
      client.close if client
    end

    it "with weights work on a server that has none" do
      lane = Tuber::Worker::Lane.new(tubes: { 'a' => 6, 'default' => 2 }, threads: 1, batch: nil, retries: 0,
                                     keep_alive: 60, handler: proc {})
      @beanstalk.tubes.stubs(:reserve_mode).raises(Tuber::UnknownCommandError.new('UNKNOWN_COMMAND', 'reserve-mode'))
      sent = record_commands
      lane.watch(@beanstalk)

      assert_equal ['watch a', 'watch default'], sent
      assert_match(/no weighted-fair mode, so the weights of a, default are ignored/, logged.first)
    end

    it "refuse what they couldn't run with" do
      worker = Tuber::Worker.new(tuber_address)
      [{ tubes: [] }, { tubes: { 'a' => 0 } }, { tubes: 'a', threads: 0 }, { tubes: 'a', batch: 0 },
       { tubes: 'a', retries: -1 }, { tubes: 'a', keep_alive: nil }].each do |options|
        assert_raises(ArgumentError, options.inspect) { worker.lane(**options) {} }
      end
      assert_raises(ArgumentError) { worker.lane(tubes: 'a') }
      assert_raises(Tuber::InvalidTubeName) { worker.lane(tubes: 'a b') {} }
      assert_raises(ArgumentError) { worker.run }
      assert_raises(ArgumentError) { Tuber::Worker.new(shutdown_timeout: -1) }
    end
  end

  describe 'told to stop' do
    it "finishes the job it's running, and takes no other" do
      put = @tube.put('one')
      started = Queue.new
      worker = work do
        started << 1
        sleep 0.5
        @done << 1
      end
      take(started)
      second = @tube.put('two')

      assert_nil stop(worker)
      assert_equal 1, @done.size
      assert_equal [nil, 'ready'], [state(put), state(second)]
      assert worker.stopping?
    end

    it "gives back a job that doesn't finish in time, as released and not lost" do
      put = @tube.put('endless', ttr: 100)
      started = Queue.new
      ended = Queue.new
      worker = work(shutdown_timeout: 0.3) do
        started << 1
        sleep 60
      ensure
        ended << 1
      end
      take(started)
      began = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      assert_nil stop(worker)
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - began, :<, 2
      take(ended)
      stats = @beanstalk.jobs.find(put[:id]).stats
      assert_equal ['ready', 1, 0], [stats.state, stats.releases, stats.timeouts]
      assert_equal ['[tuber] stopping: gave back 1 job unfinished'], logged
    end

    it "gives back what's left of a batch" do
      require_tuber!
      puts = Array.new(3) { |i| @tube.put("job #{i}", ttr: 100) }
      started = Queue.new
      worker = work(batch: 3, shutdown_timeout: 0.2) do |jobs|
        jobs.first.delete
        started << 1
        sleep 60
      end
      take(started)
      stop(worker)

      assert_equal [nil, 'ready', 'ready'], puts.map { |put| state(put) }
    end

    it "with nothing to do stops within a reserve" do
      worker = work {}
      eventually("no reserve") { @tube.stats.current_waiting == 1 }
      began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      stop(worker)
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - began, :<, 3
    end

    it "by TERM stops as well, and puts back the handler there was" do
      mine = proc {}
      before = Signal.trap('TERM', mine)
      begin
        worker = work {}
        eventually("no reserve") { @tube.stats.current_waiting == 1 }
        Process.kill('TERM', Process.pid)

        assert_nil result
        assert worker.stopping?
        assert_same mine, Signal.trap('TERM', 'DEFAULT')
      ensure
        Signal.trap('TERM', before || 'DEFAULT')
      end
    end
  end

  describe 'a thread that dies' do
    it "stops the worker, and run raises why" do
      error = Class.new(Exception)
      other = @beanstalk.tubes.find('worker_test_other')
      worker = Tuber::Worker.new(tuber_address)
      worker.lane(tubes: @tube.name) { raise error, 'out of memory, say' }
      worker.lane(tubes: other.name) do
        @done << :started
        sleep 0.5
        @done << :finished
      end
      other.put('running')
      start(worker)
      assert_equal :started, take
      put = @tube.put('deadly')

      assert_instance_of error, result
      assert_equal :finished, take
      assert_equal 'ready', state(put)
    end

    it "without an error is noticed too" do
      @tube.put('one')
      work { Thread.exit }
      assert_instance_of Tuber::Worker::ThreadLost, result
    end
  end

  describe 'a server that is away' do
    before { @proxy = OutageProxy.new(tuber_host, tuber_port) }

    it "is waited for from the start, and says so once" do
      @proxy.stop
      @tube.put('one')
      work(address: "127.0.0.1:#{@proxy.port}") { |job| @done << job.body }
      assert_match(/waiting for the server: Tuber::NotConnected/, take(@logged))
      sleep 1.2
      @proxy.start

      assert_equal 'one', take
      assert_empty logged
    end

    it "while a job runs has the job deleted when it's back" do
      require_sessions!
      put = @tube.put('one')
      started = Queue.new
      runs = 0
      work(address: "127.0.0.1:#{@proxy.port}") do
        runs += 1
        started << 1
        sleep 0.5
      end
      take(started)
      @proxy.stop
      sleep 1
      @proxy.start

      eventually("not deleted") { state(put).nil? }
      assert_equal 1, runs
    end

    it "doesn't keep the worker from stopping" do
      worker = work(address: "127.0.0.1:#{@proxy.port}", shutdown_timeout: 0.3) do
        @done << 1
        sleep 0.5
      end
      @tube.put('one')
      take
      @proxy.stop
      began = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      assert_nil stop(worker)
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - began, :<, 5
      before = logged
      assert(before.any? { |message| message =~ /couldn't (delete|give back) job \d+, which may run again/ }, before.inspect)
      refute(before.any? { |message| message =~ /gave back/ }, before.inspect)
      sleep 0.5
      assert_empty logged, "something went on after run returned"
    end

    it "is not what an address with something else on it has" do
      server = TCPServer.new('127.0.0.1', 0)
      answering = Thread.new do
        loop do
          socket = server.accept
          socket.gets
          socket.write("HTTP/1.1 400 Bad Request\r\n\r\n")
          socket.close
        end
      rescue IOError
        nil
      end
      work(address: "127.0.0.1:#{server.addr[1]}") {}

      assert_instance_of Tuber::NotConnected, result
    ensure
      server.close
      answering.join
    end
  end

  it "names each thread's session after its own" do
    require_sessions!
    sessions = Queue.new
    worker = Tuber::Worker.new(tuber_address, session: 'named')
    worker.lane(tubes: @tube.name, threads: 2) do |job|
      sessions << job.client.connection.instance_variable_get(:@session).id
      sleep 0.5
    end
    2.times { @tube.put('x') }
    start(worker)

    assert_equal %w[named-1 named-2], [take(sessions), take(sessions)].sort
  end
end

describe 'Tuber.current_job' do
  it "is the job process! is running" do
    @beanstalk = Tuber.new(tuber_address)
    @beanstalk.tubes.find('current_job_test').put('one')
    seen = nil
    @beanstalk.jobs.register('current_job_test') do
      seen = Tuber.current_job
      raise Tuber::AbortProcessingError
    end
    @beanstalk.jobs.process!

    assert_equal 'one', seen.body
    assert_nil Tuber.current_job
  end
end
