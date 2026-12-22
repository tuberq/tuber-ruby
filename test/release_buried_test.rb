# frozen_string_literal: true

# test/release_buried_test.rb

require File.expand_path('../test_helper', __FILE__)

# beanstalkd answers a release BURIED when it couldn't queue the job, for want
# of memory above all, and has buried it. No server can be made to on demand,
# so this one is scripted: a job per id given, and BURIED to every release.
describe "a release answered BURIED" do
  before do
    @commands = commands = []
    @server = server = TCPServer.new('127.0.0.1', 0)
    @ids = ids = [7, 8]
    @thread = Thread.new do
      loop do
        socket = server.accept
        while (line = socket.gets("\r\n"))
          commands << (command = line.chomp)
          socket.write(answer(command, ids))
        end
      end
    rescue IOError, SystemCallError
      # closed by the after block, or by the client
    end
    @client = Tuber.new("127.0.0.1:#{@server.addr[1]}", session: false)
  end

  after do
    @client.close
    @server.close
    @thread.join(1)
  end

  def answer(command, ids)
    verb, id = command.split
    case verb
    when 'watch', 'ignore' then "WATCHING 1\r\n"
    when 'list-tubes-watched' then ok("- default\n")
    when 'stats-job' then ok("id: #{id}\ntube: buried\nstate: reserved\npri: 5\ndelay: 0\nreleases: 0\n")
    when /\Areserve(-with-timeout)?\z/ then (id = ids.shift) ? "RESERVED #{id} 5\r\nhello\r\n" : "TIMED_OUT\r\n"
    when 'release' then "BURIED\r\n"
    when 'delete' then "DELETED\r\n"
    else "UNKNOWN_COMMAND\r\n"
    end
  end

  def ok(yaml)
    body = "---\n#{yaml}"
    "OK #{body.bytesize}\r\n#{body}\r\n"
  end

  # What the client sent about a job, but for asking its stats.
  def sent_for(id)
    @commands.grep(/ #{id}\b/).grep_v(/\Astats-job/)
  end

  it "raises BuriedError, and the job is no longer the client's" do
    job = @client.tubes.reserve(0)
    error = assert_raises(Tuber::BuriedError) { job.release(:pri => 5, :delay => 0) }
    assert_kind_of Tuber::UnexpectedResponse, error
    assert_equal 'BURIED', error.status
    assert_equal 'release 7 5 0', error.cmd
    assert job.settled?, "the job is still held, so a worker loop would bury it"
    assert_equal '8', @client.tubes.reserve(0).id.to_s, "the connection didn't go on"
  end

  it "doesn't end process!, which leaves the job buried and goes on to the next" do
    jobs = Tuber::Jobs.new(@client)
    jobs.register('buried', :retry_on => [Timeout::Error]) do |job|
      raise Timeout::Error if job.id.to_s == '7'
      jobs.stop!
    end
    Timeout.timeout(10) { jobs.process!(:release_delay => 3, :reserve_timeout => 0) }
    assert_equal ['release 7 5 3'], sent_for(7)
    assert_equal ['delete 8'], sent_for(8)
  end

  it "doesn't end process! when it was the handler's release" do
    jobs = Tuber::Jobs.new(@client)
    jobs.register('buried') do |job|
      job.release(:pri => 5, :delay => 0) if job.id.to_s == '7'
      jobs.stop!
    end
    Timeout.timeout(10) { jobs.process!(:reserve_timeout => 0) }
    assert_equal ['release 7 5 0'], sent_for(7)
    assert_equal ['delete 8'], sent_for(8)
  end
end
