# frozen_string_literal: true

# test/connection_test.rb

require File.expand_path('../test_helper', __FILE__)
require File.expand_path('../outage_proxy', __FILE__)
require 'tmpdir'

# Logs the port of every TCPSocket.new while $connects is an Array, and stalls
# a connect to a port in $connect_stall (port => seconds) to widen a race.
TCPSocket.singleton_class.prepend(Module.new do
  def new(*args, **kw, &block)
    if $connects
      $connects << args[1]
      stall = $connect_stall && $connect_stall[args[1]]
      sleep(stall) if stall
    end
    kw.empty? ? super(*args, &block) : super(*args, **kw, &block)
  end
end)

describe Tuber::Connection do

  describe 'for #new' do
    before do
      @host = 'localhost'
      @bc = Tuber::Connection.new(@host)
    end

    it "should store address, host and port" do
      assert_equal 'localhost', @bc.address
      assert_equal 'localhost', @bc.host
      assert_equal 11300, @bc.port
    end

    it "should init connection" do
      assert_kind_of TCPSocket, @bc.connection
      if @bc.connection.peeraddr[0] == 'AF_INET'
        assert_equal '127.0.0.1', @bc.connection.peeraddr[3]
      else
        assert_equal 'AF_INET6', @bc.connection.peeraddr[0]
        assert_equal '::1', @bc.connection.peeraddr[3]
      end
      assert_equal 11300, @bc.connection.peeraddr[1]
    end

    it "should raise on invalid connection" do
      assert_raises(Tuber::NotConnected) { Tuber::Connection.new("localhost:8544") }
    end

    it "should support array connection to single connection" do
      @bc2 = Tuber::Connection.new([@host])
      assert_equal 'localhost', @bc.address
      assert_equal 'localhost', @bc.host
      assert_equal 11300, @bc.port
    end

    it "should use TUBER_URL over BEANSTALKD_URL from env" do
      ENV['TUBER_URL'] = tuber_address.to_s
      ENV['BEANSTALKD_URL'] = 'unreachable.invalid:99999'
      bc = Tuber::Connection.new(nil)
      assert_equal tuber_address.to_s, bc.address
    ensure
      ENV.delete('TUBER_URL')
      ENV.delete('BEANSTALKD_URL')
    end

    it "should fall back to BEANSTALKD_URL from env" do
      ENV['BEANSTALKD_URL'] = tuber_address.to_s
      bc = Tuber::Connection.new(nil)
      assert_equal tuber_address.to_s, bc.address
    ensure
      ENV.delete('BEANSTALKD_URL')
    end
  end # new

  describe 'for timeout configuration' do
    after do
      Tuber.configure do |config|
        config.connect_timeout = nil
        config.resolv_timeout  = nil
        config.read_timeout    = nil
        config.write_timeout   = nil
      end
    end

    it "should pass connect_timeout and resolv_timeout to TCPSocket.new on Ruby >= 3.0" do
      skip("connect_timeout/resolv_timeout kwargs require Ruby >= 3.0") if RUBY_VERSION < "3.0"

      Tuber.configure do |config|
        config.connect_timeout = 2
        config.resolv_timeout  = 2
      end

      real_socket = TCPSocket.new('localhost', 11300)
      TCPSocket.expects(:new).with('localhost', 11300, connect_timeout: 2, resolv_timeout: 2).returns(real_socket)

      bc = Tuber::Connection.new('localhost')
      assert_kind_of TCPSocket, bc.connection
    end

    it "should ignore connect_timeout and resolv_timeout on Ruby < 3.0" do
      skip("connect_timeout/resolv_timeout kwargs are supported on Ruby >= 3.0") if RUBY_VERSION >= "3.0"

      Tuber.configure do |config|
        config.connect_timeout = 2
        config.resolv_timeout  = 4
      end

      real_socket = TCPSocket.new('localhost', 11300)
      TCPSocket.expects(:new).with('localhost', 11300).returns(real_socket)

      bc = Tuber::Connection.new('localhost')
      assert_same real_socket, bc.connection
    end

    it "should set SO_RCVTIMEO and SO_SNDTIMEO when read/write timeouts are configured on Ruby < 3.2" do
      # Ruby's sockets are non-blocking from 3.0 on and ignore these; from 3.2
      # IO#timeout does the job (see 'for read and write timeouts').
      skip("IO#timeout replaces SO_RCVTIMEO/SO_SNDTIMEO on Ruby >= 3.2") if Tuber::Connection::IO_TIMEOUTS

      Tuber.configure do |config|
        config.read_timeout  = 3
        config.write_timeout = 5
      end

      bc = Tuber::Connection.new('localhost')
      rcv = bc.connection.getsockopt(Socket::SOL_SOCKET, Socket::SO_RCVTIMEO).unpack('l_l_')[0]
      snd = bc.connection.getsockopt(Socket::SOL_SOCKET, Socket::SO_SNDTIMEO).unpack('l_l_')[0]
      assert_equal 3, rcv
      assert_equal 5, snd
    end

  end # timeout configuration

  # Settings changed in these blocks are put back by swapping in a copy of the
  # configuration and restoring the original afterwards.
  def swap_in_config_copy!
    @saved_config = Tuber.configuration
    Tuber.instance_variable_set(:@_configuration, @saved_config.dup)
  end

  def restore_config!
    Tuber.instance_variable_set(:@_configuration, @saved_config) if @saved_config
  end

  # A server that accepts connections and then never reads or answers: the
  # client side of a peer that has vanished without a FIN, as far as any one
  # read or write can tell. Returns its address.
  def start_silent_server
    @silent_server = TCPServer.new('127.0.0.1', 0)
    @silent_peers = []
    @silent_thread = Thread.new do
      loop { @silent_peers << @silent_server.accept }
    rescue IOError
      # closed by stop_silent_server
    end
    "127.0.0.1:#{@silent_server.addr[1]}"
  end

  def stop_silent_server
    return unless @silent_server
    @silent_server.close rescue nil
    @silent_thread.join(1)
    @silent_peers.each { |s| s.close rescue nil }
  end

  # The longest a test lets a call block before calling it a hang. Without the
  # guard a read the client never gives up on would stall the whole suite.
  def hang_guard
    10
  end

  def int_sockopt(socket, level, name)
    socket.getsockopt(level, name).int
  end

  describe 'for TCP keepalive' do
    before { swap_in_config_copy! }

    after do
      @bc.close if @bc
      restore_config!
    end

    it "enables keepalive by default, so a vanished server is noticed in about a minute" do
      @bc = Tuber::Connection.new(tuber_address)
      sock = @bc.connection

      assert sock.getsockopt(Socket::SOL_SOCKET, Socket::SO_KEEPALIVE).bool,
        "expected SO_KEEPALIVE on a fresh connection"
      if Socket.const_defined?(:TCP_KEEPIDLE)
        assert_equal 30, int_sockopt(sock, Socket::IPPROTO_TCP, Socket::TCP_KEEPIDLE)
      end
      if Socket.const_defined?(:TCP_KEEPINTVL)
        assert_equal 10, int_sockopt(sock, Socket::IPPROTO_TCP, Socket::TCP_KEEPINTVL)
      end
      if Socket.const_defined?(:TCP_KEEPCNT)
        assert_equal 3, int_sockopt(sock, Socket::IPPROTO_TCP, Socket::TCP_KEEPCNT)
      end
    end

    it "uses the configured probe timings" do
      skip "no TCP_KEEPIDLE on this platform" unless Socket.const_defined?(:TCP_KEEPIDLE)
      Tuber.configure do |config|
        config.keepalive_idle     = 7
        config.keepalive_interval = 2
        config.keepalive_count    = 5
      end

      @bc = Tuber::Connection.new(tuber_address)
      sock = @bc.connection

      assert_equal 7, int_sockopt(sock, Socket::IPPROTO_TCP, Socket::TCP_KEEPIDLE)
      assert_equal 2, int_sockopt(sock, Socket::IPPROTO_TCP, Socket::TCP_KEEPINTVL)
      assert_equal 5, int_sockopt(sock, Socket::IPPROTO_TCP, Socket::TCP_KEEPCNT)
    end

    it "keeps keepalive on the socket a reconnect builds" do
      @bc = Tuber::Connection.new(tuber_address)
      @bc.reconnect!

      assert @bc.connection.getsockopt(Socket::SOL_SOCKET, Socket::SO_KEEPALIVE).bool
    end

    it "leaves keepalive off when it is turned off" do
      Tuber.configure { |config| config.keepalive = false }

      @bc = Tuber::Connection.new(tuber_address)

      refute @bc.connection.getsockopt(Socket::SOL_SOCKET, Socket::SO_KEEPALIVE).bool
    end
  end # TCP keepalive

  describe 'for a dead peer noticed mid-command' do
    # What a blocked read raises once the kernel gives up on the peer:
    # Errno::ETIMEDOUT from failed keepalive probes, IO::TimeoutError from a
    # read_timeout. Either way the socket is dead and must be replaced.
    timeout_errors = [Errno::ETIMEDOUT]
    timeout_errors << IO::TimeoutError if defined?(IO::TimeoutError)

    before { @bc = Tuber::Connection.new(tuber_address) }
    after { @bc.close rescue nil }

    timeout_errors.each do |error_class|
      it "reconnects and retransmits an idempotent command after #{error_class}" do
        old_socket = @bc.connection
        TCPSocket.any_instance.expects(:readline).times(2).
          raises(error_class.new).then.
          returns("USING foo\n")

        res = @bc.transmit "use foo"

        assert_equal 'USING', res[:status]
        refute_same old_socket, @bc.connection, "expected a fresh socket after #{error_class}"
      end

      it "heals the connection but re-raises #{error_class} for a non-idempotent command" do
        old_socket = @bc.connection
        TCPSocket.any_instance.expects(:readline).times(1).raises(error_class.new)

        assert_raises(error_class) { @bc.transmit "delete 56" }
        refute_same old_socket, @bc.connection, "expected a fresh socket after #{error_class}"
      end
    end
  end # dead peer

  describe 'for read and write timeouts' do
    before do
      skip "IO#timeout= (and with it working read/write timeouts) needs Ruby >= 3.2" unless IO.method_defined?(:timeout=)
      swap_in_config_copy!
    end

    after do
      @bc&.close
      stop_silent_server
      restore_config!
    end

    it "read_timeout raises against a server that never answers" do
      address = start_silent_server
      Tuber.configure { |config| config.read_timeout = 0.3 }
      @bc = Tuber::Connection.new(address)

      started = Time.now
      Timeout.timeout(hang_guard) do
        assert_raises(IO::TimeoutError) { @bc.transmit 'stats' }
      end
      # One retransmit on a fresh connection, then give up: about two reads' worth.
      assert_operator Time.now - started, :<, 3
    end

    it "write_timeout raises when the server stops reading" do
      address = start_silent_server
      Tuber.configure { |config| config.write_timeout = 0.3 }
      @bc = Tuber::Connection.new(address)
      body = 'x' * (64 * 1024 * 1024) # far past any socket buffer

      Timeout.timeout(hang_guard) do
        assert_raises(IO::TimeoutError) { @bc.transmit "put 0 0 100 #{body.bytesize}\r\n#{body}" }
      end
    end

    it "lets reserve-with-timeout wait out its own timeout past read_timeout" do
      Tuber.configure { |config| config.read_timeout = 0.3 }
      client = Tuber.new(tuber_address)
      @bc = client.connection
      client.tubes.watch!("rt_empty_#{Process.pid}")

      Timeout.timeout(hang_guard) do
        assert_raises(Tuber::TimedOutError) { client.tubes.reserve(1) }
      end
    end

    it "lets a plain reserve block past read_timeout until a job arrives" do
      Tuber.configure { |config| config.read_timeout = 0.3 }
      tube = "rt_plain_#{Process.pid}"
      client = Tuber.new(tuber_address)
      @bc = client.connection
      client.tubes.watch!(tube)
      producer = Tuber.new(tuber_address)
      Thread.new { sleep 1; producer.tubes[tube].put("late") }

      job = Timeout.timeout(hang_guard) { client.tubes.reserve }

      assert_equal "late", job.body
      job.delete
    ensure
      producer.close if producer
    end

    it "lets reserve_batch long-poll past read_timeout" do
      require_tuber!
      Tuber.configure { |config| config.read_timeout = 0.3 }
      client = Tuber.new(tuber_address)
      @bc = client.connection
      client.tubes.watch!("rt_batch_#{Process.pid}")

      jobs = Timeout.timeout(hang_guard) { client.tubes.reserve_batch(5, 1) }

      assert_equal [], jobs
    end
  end # read and write timeouts

  describe 'for #transmit' do
    before do
      @host = tuber_address
      @bc = Tuber::Connection.new(@host)
    end

    it "should return yaml loaded response" do
      res = @bc.transmit 'stats'
      refute_nil res[:body]['current-connections']
      assert_equal 'OK', res[:status]
    end

    it "should return id" do
      res = @bc.transmit "put 0 0 100 1\r\nX"
      assert res[:id]
      assert_equal 'INSERTED', res[:status]
    end

    it "should support dashes in response" do
      res = @bc.transmit "use foo-bar"
      assert_equal 'USING', res[:status]
      assert_equal 'foo-bar', res[:id]
    end

    it "should pass crlf through without changing its length" do
      res = @bc.transmit "put 0 0 100 2\r\n\r\n"
      assert_equal 'INSERTED', res[:status]
    end

    it "should handle *any* byte value without changing length" do
      res = @bc.transmit "put 0 0 100 256\r\n"+(0..255).to_a.pack("c*")
      assert_equal 'INSERTED', res[:status]
    end

    it "should send a command that isn't valid in its own encoding" do
      res = @bc.transmit "put 0 0 100 2\r\n" + "\xff\xfe".dup.force_encoding(Encoding::UTF_8)
      assert_equal 'INSERTED', res[:status]
    end

    it "should retry idempotent command with success after one connection failure" do
      TCPSocket.any_instance.expects(:readline).times(2).
        raises(EOFError.new).then.
        returns("USING foo\n")

      res = @bc.transmit "use foo"
      assert_equal 'USING', res[:status]
    end

    it "should not retransmit delete after a connection failure" do
      TCPSocket.any_instance.expects(:readline).times(1).raises(EOFError.new)

      assert_raises(EOFError) { @bc.transmit "delete 56" }
    end

    it "should not retransmit put after a connection failure" do
      TCPSocket.any_instance.expects(:readline).times(1).raises(Errno::ECONNRESET.new)

      assert_raises(Errno::ECONNRESET) { @bc.transmit "put 0 0 100 4\r\ndata" }
    end

    it "heals the connection after a non-retransmitted failure" do
      $eof_once = false
      TCPSocket.prepend(Module.new do
        def readline
          if $eof_once == false
            $eof_once = true
            raise EOFError
          end
          super
        end
      end)

      assert_raises(EOFError) { @bc.transmit "delete 56" }

      # The reconnect still happened, so the next command works.
      res = @bc.transmit "use foo"
      assert_equal 'USING', res[:status]
    ensure
      $eof_once = true
    end

    it "should fail after exceeding retries with DrainingError" do
      TCPSocket.any_instance.expects(:readline).times(3).
        raises(Tuber::UnexpectedResponse.from_status("DRAINING", "delete 56"))

      assert_raises(Tuber::DrainingError) { @bc.transmit "delete 56" }
    end

    it "reconnects on the next command after giving up on a draining server" do
      # Giving up closes the socket. It used to close it as #close does,
      # leaving every later command to raise NotConnected.
      bc = Tuber::Connection.new(tuber_address)
      TCPSocket.any_instance.stubs(:readline).
        raises(Tuber::UnexpectedResponse.from_status("DRAINING", "delete 56"))
      assert_raises(Tuber::DrainingError) { bc.transmit "delete 56", retry_interval: 0.01 }
      TCPSocket.any_instance.unstub(:readline)

      assert_equal 'USING', bc.transmit("use foo")[:status]
    ensure
      bc.close if bc
    end

    it "drops the socket under the lock after giving up on a draining server" do
      # Dropped without it, the socket went from under another thread's
      # command between its write and its reply: a NoMethodError on nil or
      # a raw IOError instead of a reply.
      held = record_drops(@bc)
      TCPSocket.any_instance.stubs(:readline).
        raises(Tuber::UnexpectedResponse.from_status("DRAINING", "delete 56"))

      assert_raises(Tuber::DrainingError) { @bc.transmit "delete 56", retry_interval: 0.01 }
      assert_equal [true], held
    end

    it "should fail after exceeding reconnect max retries" do
      # next connection attempts should fail
      TCPSocket.stubs(:new).times(3).raises(Errno::ECONNREFUSED.new)
      TCPSocket.any_instance.stubs(:readline).times(1).raises(EOFError.new)

      assert_raises(Tuber::NotConnected) { @bc.transmit "delete 56" }
    end

    it "tubes_watched are restored after reconnect" do
      client = Tuber.new(tuber_address)
      client.tubes.watch! "another"

      $called = false
      TCPSocket.prepend Module.new {
        def readline
          if !$called
            $called = true
            raise EOFError
          end

          super
        end
      }

      assert_equal %w[another], client.tubes.watched.map(&:name)
    ensure
      # Leave the prepended module inert: with $called reset to nil it would
      # fire one more EOFError at an arbitrary later readline, which a
      # non-retransmitted command (delete/put) now surfaces as a failure.
      $called = true
    end

    it "replays tube weights and reserve mode after reconnect" do
      require_tuber!
      client = Tuber.new(tuber_address)
      client.tubes.watch("reconn_heavy", weight: 8)
      client.tubes.watch("reconn_light", weight: 1)
      client.tubes.ignore("default")
      client.tubes.reserve_mode(:weighted)

      $replayed = []
      $eof_pending = true
      TCPSocket.prepend Module.new {
        def write(data)
          $replayed << data.to_s if $replayed
          super
        end

        def readline
          if $eof_pending
            $eof_pending = false
            raise EOFError
          end

          super
        end
      }

      client.connection.transmit("list-tubes-watched")
      sent = $replayed

      assert_includes sent, "watch reconn_heavy 8\r\n"
      assert_includes sent, "watch reconn_light 1\r\n"
      assert_includes sent, "reserve-mode weighted\r\n"
      # Ordering matters: watch, then drop default, then set the mode.
      assert sent.index("watch reconn_heavy 8\r\n") < sent.index("ignore default\r\n"),
        "expected the watches to be replayed before 'ignore default'"
      assert sent.index("ignore default\r\n") < sent.index("reserve-mode weighted\r\n"),
        "expected 'reserve-mode' to be replayed after the tubes are watched"
    ensure
      # Leave the prepended module inert for the rest of the suite.
      $eof_pending = false
      $replayed = nil
      client.close if client
    end

    it "keeps watching default across a reconnect when default is watched" do
      client = Tuber.new(tuber_address)
      client.tubes.watch("reconn_extra")

      $replayed = []
      $eof_pending = true
      TCPSocket.prepend Module.new {
        def write(data)
          $replayed << data.to_s if $replayed
          super
        end

        def readline
          if $eof_pending
            $eof_pending = false
            raise EOFError
          end

          super
        end
      }

      client.connection.transmit("list-tubes-watched")
      sent = $replayed

      assert_includes sent, "watch reconn_extra\r\n"
      refute_includes sent, "ignore default\r\n"
      assert_equal %w[default reconn_extra].sort,
        client.tubes.watched.map(&:name).sort
    ensure
      $eof_pending = false
      $replayed = nil
      client.close if client
    end

    it "still reserves by weight after a reconnect" do
      require_tuber!
      consumer = Tuber.new(tuber_address)
      consumer.tubes.watch("reconn_heavy", weight: 8)
      consumer.tubes.watch("reconn_light", weight: 1)
      consumer.tubes.ignore("default")
      consumer.tubes.reserve_mode(:weighted)

      producer = Tuber.new(tuber_address)
      100.times do |i|
        producer.tubes["reconn_heavy"].put("h#{i}")
        producer.tubes["reconn_light"].put("l#{i}")
      end

      $eof_pending = true
      TCPSocket.prepend Module.new {
        def readline
          if $eof_pending
            $eof_pending = false
            raise EOFError
          end

          super
        end
      }

      counts = Hash.new(0)
      60.times do
        job = consumer.tubes.reserve(2)
        counts[job.body[0]] += 1
        job.delete
      end

      # 8:1 over interleaved puts is ~53/7; FIFO would be ~30/30.
      assert counts["h"] > 3 * counts["l"],
        "expected weighted reserve after reconnect, got heavy=#{counts["h"]} light=#{counts["l"]}"
    ensure
      $eof_pending = false
      if producer
        producer.connection.transmit("flush-tube reconn_heavy") rescue nil
        producer.connection.transmit("flush-tube reconn_light") rescue nil
        producer.close
      end
      consumer.close if consumer
    end
  end # transmit

  describe 'for idempotent insert response' do
    before do
      require_tuber!
      @host = tuber_address
      @bc = Tuber::Connection.new(@host)
      @idp_key = "testkey_#{Time.now.to_f}"
    end

    it "should return state for dedup hit" do
      @bc.transmit "use idp_test"
      res1 = @bc.transmit "put 0 0 100 4 idp:#{@idp_key}\r\ndata"
      assert_equal 'INSERTED', res1[:status]
      assert_nil res1[:state]

      res2 = @bc.transmit "put 0 0 100 4 idp:#{@idp_key}\r\ndata"
      assert_equal 'INSERTED', res2[:status]
      assert_equal res1[:id], res2[:id]
      assert_equal 'READY', res2[:state]
    end
  end # idempotent insert response

  describe 'for #reconnect!' do
    before do
      @host = tuber_address
      @bc = Tuber::Connection.new(@host)
    end

    after do
      @bc.close rescue nil
    end

    it "re-establishes a connection that was closed" do
      @bc.close
      assert_nil @bc.connection

      @bc.reconnect!

      assert_kind_of TCPSocket, @bc.connection
      assert_equal 'OK', @bc.transmit('stats')[:status]
    end

    it "replays watched tubes, weights and reserve mode" do
      require_tuber!
      client = Tuber.new(tuber_address)
      client.tubes.watch("reconn_bang_heavy", weight: 8)
      client.tubes.watch("reconn_bang_light", weight: 1)
      client.tubes.ignore("default")
      client.tubes.reserve_mode(:weighted)

      $replayed = []
      TCPSocket.prepend Module.new {
        def write(data)
          $replayed << data.to_s if $replayed
          super
        end
      }

      client.connection.reconnect!
      sent = $replayed

      assert_includes sent, "watch reconn_bang_heavy 8\r\n"
      assert_includes sent, "watch reconn_bang_light 1\r\n"
      assert_includes sent, "ignore default\r\n"
      assert_includes sent, "reserve-mode weighted\r\n"
      assert_equal %w[reconn_bang_heavy reconn_bang_light].sort,
        client.tubes.watched.map(&:name).sort
    ensure
      # Leave the prepended module inert for the rest of the suite.
      $replayed = nil
      client.close if client
    end

    it "retries while the server is still refusing connections" do
      # The outage shape: the socket is gone and the server will not accept
      # for another second or two. A single connect attempt loses that race.
      @bc.close
      real_socket = TCPSocket.new(tuber_host, tuber_port)
      TCPSocket.stubs(:new).
        raises(Errno::ECONNREFUSED.new).then.
        raises(Errno::ECONNREFUSED.new).then.
        returns(real_socket)

      @bc.reconnect!(retry_interval: 0.01)

      assert_same real_socket, @bc.connection
    end

    it "retries a connect that fails for a reason other than ECONNREFUSED" do
      # A remote host mid-restart answers EHOSTUNREACH or ETIMEDOUT as readily
      # as ECONNREFUSED; those must not escape as a raw Errno either.
      @bc.close
      real_socket = TCPSocket.new(tuber_host, tuber_port)
      TCPSocket.stubs(:new).
        raises(Errno::EHOSTUNREACH.new).then.
        returns(real_socket)

      @bc.reconnect!(retry_interval: 0.01)

      assert_same real_socket, @bc.connection
    end

    it "raises NotConnected naming the underlying error when the server stays down" do
      @bc.close
      TCPSocket.stubs(:new).raises(Errno::ECONNREFUSED.new)

      err = assert_raises(Tuber::NotConnected) { @bc.reconnect!(retry_interval: 0.01) }
      assert_match(/ECONNREFUSED/, err.message)
      assert_kind_of Errno::ECONNREFUSED, err.cause
    end

    it "raises NotConnected, not the raw error, for a connect failure it doesn't retry" do
      # As Connection.new does. With the local ports used up, connect raises
      # EADDRNOTAVAIL, which no caller rescuing Tuber::NotConnected expects.
      TCPSocket.stubs(:new).raises(Errno::EADDRNOTAVAIL.new)

      err = assert_raises(Tuber::NotConnected) { @bc.reconnect!(retry_interval: 0.01) }
      assert_match(/EADDRNOTAVAIL/, err.message)
      assert_kind_of Errno::EADDRNOTAVAIL, err.cause
    end

    it "raises NotConnected for it on the reconnect before a command, too" do
      @bc.send(:_drop_socket) # lost, not closed: the next command reconnects first
      TCPSocket.stubs(:new).raises(Errno::EADDRNOTAVAIL.new)

      err = assert_raises(Tuber::NotConnected) { @bc.transmit('stats') }
      assert_kind_of Errno::EADDRNOTAVAIL, err.cause
    end

    it "is reachable from the Tuber instance" do
      client = Tuber.new(tuber_address)
      client.tubes.watch("reconn_delegate")

      client.reconnect!

      assert_includes client.tubes.watched.map(&:name), "reconn_delegate"
    ensure
      client.close if client
    end
  end # reconnect!

  describe 'for connect retries' do
    after do
      Tuber.configure do |config|
        config.connect_retries        = 0
        config.connect_retry_interval = Tuber::Connection::DEFAULT_RETRY_INTERVAL
      end
    end

    it "should make a single connect attempt by default" do
      TCPSocket.expects(:new).times(1).raises(Errno::ECONNREFUSED.new)

      assert_raises(Tuber::NotConnected) { Tuber::Connection.new('localhost') }
    end

    it "should retry the initial connect when connect_retries is configured" do
      real_socket = TCPSocket.new(tuber_host, tuber_port)
      Tuber.configure do |config|
        config.connect_retries        = 3
        config.connect_retry_interval = 0.01
      end

      TCPSocket.stubs(:new).
        raises(Errno::ECONNREFUSED.new).then.
        raises(Errno::ECONNREFUSED.new).then.
        returns(real_socket)

      bc = Tuber::Connection.new(tuber_address)

      assert_same real_socket, bc.connection
    end

    it "should give up after connect_retries and name the cause" do
      Tuber.configure do |config|
        config.connect_retries        = 2
        config.connect_retry_interval = 0.01
      end
      TCPSocket.expects(:new).times(3).raises(Errno::ECONNREFUSED.new)

      err = assert_raises(Tuber::NotConnected) { Tuber::Connection.new('localhost') }
      assert_match(/ECONNREFUSED/, err.message)
      assert_kind_of Errno::ECONNREFUSED, err.cause
    end

    it "should lift an established connection's reconnect budget too" do
      # One knob for "how long should a client ride out a server restart":
      # raising connect_retries has to cover the connection you already hold,
      # not only a cold start.
      bc = Tuber::Connection.new(tuber_address)
      real_socket = TCPSocket.new(tuber_host, tuber_port)

      Tuber.configure do |config|
        config.connect_retries        = 5
        config.connect_retry_interval = 0.01
      end

      # One dropped read, then four refused connects: past the built-in budget
      # of MAX_RETRIES, inside the configured one.
      $eof_pending = true
      TCPSocket.prepend Module.new {
        def readline
          if $eof_pending
            $eof_pending = false
            raise EOFError
          end

          super
        end
      }
      TCPSocket.stubs(:new).
        raises(Errno::ECONNREFUSED.new).then.
        raises(Errno::ECONNREFUSED.new).then.
        raises(Errno::ECONNREFUSED.new).then.
        raises(Errno::ECONNREFUSED.new).then.
        returns(real_socket)

      assert_equal 'OK', bc.transmit('stats')[:status]
      assert_same real_socket, bc.connection
    ensure
      $eof_pending = false
    end

    # Drops the next read on bc's socket and refuses two connects, then
    # sends +command+ and returns how long each wait between connects was.
    def connect_waits(bc, command, **options)
      real_socket = TCPSocket.new(tuber_host, tuber_port)
      waits = []
      bc.stubs(:sleep).with { |secs| waits << secs }
      bc.connection.stubs(:readline).raises(EOFError.new)
      TCPSocket.stubs(:new).
        raises(Errno::ECONNREFUSED.new).then.
        raises(Errno::ECONNREFUSED.new).then.
        returns(real_socket)

      assert_equal 'OK', bc.transmit(command, **options)[:status]
      assert_same real_socket, bc.connection
      waits
    end

    it "should wait connect_retry_interval between an established connection's reconnects" do
      # It used to wait DEFAULT_RETRY_INTERVAL whatever the config said, so a
      # client already connected rode out a shorter outage than a cold start.
      bc = Tuber::Connection.new(tuber_address)
      Tuber.configure { |config| config.connect_retry_interval = 0.25 }

      assert_equal [0.25, 0.25], connect_waits(bc, 'stats')
    ensure
      bc.close if bc
    end

    it "should let a command's retry_interval override connect_retry_interval" do
      bc = Tuber::Connection.new(tuber_address)
      Tuber.configure { |config| config.connect_retry_interval = 0.25 }

      assert_equal [0.01, 0.01], connect_waits(bc, 'stats', retry_interval: 0.01)
    ensure
      bc.close if bc
    end

    it "should keep waiting DEFAULT_RETRY_INTERVAL between DRAINING retries" do
      # A draining server is up and answering: not a connect attempt.
      bc = Tuber::Connection.new(tuber_address)
      Tuber.configure { |config| config.connect_retry_interval = 0.25 }
      bc.expects(:sleep).with(Tuber::Connection::DEFAULT_RETRY_INTERVAL).twice
      bc.connection.stubs(:readline).
        raises(Tuber::UnexpectedResponse.from_status("DRAINING", "delete 56"))

      assert_raises(Tuber::DrainingError) { bc.transmit "delete 56" }
    ensure
      bc.close if bc
    end
  end # connect retries

  describe 'for NotConnected messages' do
    it "should keep the historical message as a prefix" do
      # Consumers match on this string. The cause is appended, never inserted.
      TCPSocket.stubs(:new).raises(Errno::ECONNREFUSED.new)

      err = assert_raises(Tuber::NotConnected) { Tuber::Connection.new('localhost:8544') }

      assert err.message.start_with?("Connection to beanstalk 'localhost:8544' is closed!"),
        "expected the historical message as a prefix, got #{err.message.inspect}"
    end

    it "should not blame an unrelated in-flight exception" do
      # Commands are very often issued from inside someone else's rescue block,
      # where $! is still set. The cause named has to be the one that stopped
      # this connect, not whatever the caller happened to be handling.
      bc = Tuber::Connection.new(tuber_address)
      bc.close

      err = begin
        raise ArgumentError, "something else entirely"
      rescue ArgumentError
        assert_raises(Tuber::NotConnected) { bc.transmit('stats') }
      end

      assert_equal "Connection to beanstalk '#{bc.host}:#{bc.port}' is closed!", err.message
    end
  end # NotConnected messages

  # What comes back isn't always a reply. A first word the connection didn't
  # know was taken for success, so these used to be too: a put to tuber's
  # HTTP port was reported as done, and the job was gone.
  describe 'for an answer that is not a reply' do
    # Answers the first line of each connection with +answer+ and closes it,
    # as tuber's HTTP port does a command. Returns its address.
    def start_answering(answer)
      @server = TCPServer.new('127.0.0.1', 0)
      @answering = Thread.new do
        loop do
          client = @server.accept
          client.readline
          client.write(answer)
          client.close
        rescue EOFError, SystemCallError
          nil # a connection that sent nothing
        end
      rescue IOError
        nil # closed by the test
      end
      "127.0.0.1:#{@server.addr[1]}"
    end

    after do
      @client.close if @client
      @server.close if @server
      @answering.join if @answering
    end

    http = "HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\nContent-Length: 16\r\n" \
           "Connection: close\r\n\r\n400 Bad Request\n"
    {
      'put'                       => ->(client) { client.tubes['default'].put('a job') },
      'put to a tube not yet used' => ->(client) { client.tubes['orders'].put('a job') },
      'put_batch'                 => ->(client) { client.tubes['orders'].put_batch([['a job']]) },
      'reserve'                   => ->(client) { client.tubes.reserve(1) },
      'reserve_batch'             => ->(client) { client.connection.reserve_batch(2) },
      'delete_batch'              => ->(client) { client.connection.delete_batch([1]) },
      'stats'                     => ->(client) { client.stats.version },
      'schedules.list'            => ->(client) { client.schedules.list },
    }.each do |name, command|
      it "raises NotConnected for a #{name} answered in HTTP, every time" do
        @client = Tuber.new(start_answering(http))

        # The second is on a new connection, and must not read what's left of
        # the first answer as its reply.
        2.times do
          err = assert_raises(Tuber::NotConnected) { command.call(@client) }
          assert err.message.start_with?("Connection to beanstalk '#{@client.connection.address}' is closed!"), err.message
          assert_includes err.message, '"HTTP/1.1 400 Bad Request"'
          assert_includes err.message, "give it as http://#{@client.connection.address}"
          # So a caller can tell it from a connection that dropped.
          assert_kind_of Tuber::UnexpectedResponse, err.cause
          assert_equal 'HTTP/1.1', err.cause.status
        end
      end
    end

    it "says none of a put_batch's jobs are in doubt, as none was sent" do
      @client = Tuber.new(start_answering(http))
      err = assert_raises(Tuber::NotConnected) { @client.tubes['orders'].put_batch([['a'], ['b']]) }
      assert_kind_of Tuber::PutBatchFailure, err
      assert_equal [[], 0], [err.inserted, err.in_doubt]
    end

    it "doesn't take a reply cut off partway for a whole one" do
      @client = Tuber.new(start_answering('INSER'))
      err = assert_raises(EOFError) { @client.connection.transmit("put 0 0 60 5\r\na job") }
      assert_match(/partway through a reply/, err.message)
    end
  end # not a reply

  # A reply that isn't one the command can have is no success: above all a
  # put's, as one reported as done that no queue has is a job lost without a
  # word. Nor is it a refusal: what the command did is unknown.
  describe 'for a reply the command can\'t have' do
    before do
      @clients = []
    end

    after do
      @clients.each(&:close)
    end

    # A server's batch limits, as its stats would have them.
    def limits(**changes)
      { max_put_batch: 1000, max_put_batch_bytes: nil, max_reserve_batch: 1000,
        max_delete_batch: 1000, max_job_size: nil, put_tube: false }.merge(changes)
    end

    # A connection whose every reply is +line+, and whose writes go nowhere.
    def answering(line, limits = self.limits)
      client = Tuber.new(tuber_address)
      @clients << client
      conn = client.connection
      conn.stubs(:_read_batch_limits).returns(limits)
      conn.connection.stubs(:write)
      conn.connection.stubs(:readline).returns("#{line}\r\n")
      conn
    end

    it "raises MalformedReply for a put answered with a word no reply to it has, and drops the socket" do
      ['STORED 1', 'USING default', 'OK 5', 'FOUND 1 5', 'NOT_DRAINING', 'HTTP2 400', ''].each do |line|
        conn = answering(line)
        err = assert_raises(Tuber::MalformedReply, line) { conn.transmit("put 0 0 60 5\r\nhello") }
        assert_equal [line, 'put 0 0 60 5'], [err.reply, err.cmd]
        assert_match(/isn't a reply it can have: what it did is unknown/, err.message)
        assert_nil conn.connection, line
      end
    end

    it "raises MalformedReply for a reply whose number isn't one" do
      {
        'put 0 0 60 5\r\nhello' => ['INSERTED', 'INSERTED one', 'INSERTED -1', 'INSERTED 1.5', 'BURIED x'],
        'peek 1' => ['FOUND 1', 'FOUND one 5', 'FOUND 1 five'],
        'stats' => ['OK', 'OK many'],
        'watch a' => ['WATCHING', 'WATCHING two'],
        'kick 5' => ['KICKED some'],
        'flush-tube a' => ['FLUSHED'],
        'touch-all' => ['TOUCHED_ALL'],
      }.each do |command, lines|
        lines.each do |line|
          assert_raises(Tuber::MalformedReply, "#{command}: #{line}") { answering(line).transmit(command) }
        end
      end
    end

    it "takes each of a command's own replies, and a field a later tuber adds" do
      {
        'put 0 0 60 5\r\nhello' => ['INSERTED 7', 'INSERTED 7 DELETED', 'INSERTED 7 READY 10', 'INSERTED 7 READY 10 more', 'BURIED 7'],
        'release 7 0 0' => ['RELEASED'],
        'bury 7 0' => ['BURIED'],
        'kick 5' => ['KICKED 3'],
        'kick-job 7' => ['KICKED'],
        'reserve-mode weighted' => ['RESERVE_MODE weighted', 'USING weighted'],
        'list-tube-used' => ['USING default'],
        'undrain' => ['NOT_DRAINING'],
      }.each do |command, lines|
        lines.each do |line|
          assert_equal line[/\A\S+/], answering(line).transmit(command)[:status], "#{command}: #{line}"
        end
      end
    end

    # Another command's success: see REFUSALS.
    it "raises a release's BURIED as a refusal, and keeps the socket" do
      conn = answering('BURIED')
      assert_raises(Tuber::BuriedError) { conn.transmit('release 7 0 0') }
      refute_nil conn.connection
    end

    it "raises a refusal as itself, and keeps the socket" do
      conn = answering('JOB_TOO_BIG')
      assert_raises(Tuber::JobTooBigError) { conn.transmit("put 0 0 60 5\r\nhello") }
      refute_nil conn.connection
    end

    it "takes any reply to a command it doesn't know, as a newer server's may be" do
      assert_equal 'FROBNICATED', answering('FROBNICATED 3').transmit('frobnicate')[:status]
    end

    it "reconnects on the next command" do
      conn = answering('STORED 1')
      assert_raises(Tuber::MalformedReply) { conn.transmit("put 0 0 60 5\r\nhello") }

      assert_equal 'USING', conn.transmit('list-tube-used')[:status]
    end

    it "counts a put whose reply couldn't be read as in doubt, where there's no put-batch" do
      conn = answering('STORED 1', limits(max_put_batch: nil))
      err = assert_raises(Tuber::MalformedReply) { conn.put_batch('default', [['0 0 60 1', 'a'], ['0 0 60 1', 'b']]) {} }
      assert_kind_of Tuber::PutBatchFailure, err
      assert_equal [[], 1], [err.inserted, err.in_doubt]
    end

    it "raises MalformedReply for a batch reply it can't read" do
      assert_raises(Tuber::MalformedReply) { answering('RESERVED_BATCH some').reserve_batch(2) }
      assert_raises(Tuber::MalformedReply) { answering('RESERVED 1 5').reserve_batch(2) }
      assert_raises(Tuber::MalformedReply) { answering('DELETED_BATCH one 0').delete_batch([1]) }
      assert_raises(Tuber::MalformedReply) { answering('DELETED 1').delete_batch([1]) }
      assert_raises(Tuber::MalformedReply) { answering('OK many').transmit_raw('list-schedules') }
      assert_raises(Tuber::MalformedReply) { answering('SCHEDULES 5').transmit_raw('list-schedules') }
    end
  end # a reply the command can't have

  describe 'for a unix: address' do
    before do
      # Resolved, as macOS's temporary directory is behind a symlink, which
      # Dir.chdir follows.
      @dir = File.realpath(Dir.mktmpdir('tuber'))
      @path = File.join(@dir, 'tuber.sock')
      @proxy = UnixOutageProxy.new(@path, tuber_host, tuber_port)
      Tuber.configure do |config|
        config.connect_retries        = 3
        config.connect_retry_interval = 0.01
      end
    end

    after do
      Tuber.configure do |config|
        config.connect_retries        = 0
        config.connect_retry_interval = Tuber::Connection::DEFAULT_RETRY_INTERVAL
      end
      @client.close if @client
      @proxy.stop rescue nil
      FileUtils.remove_entry(@dir)
    end

    # Waits until a connection that's been closed can be seen to be: its
    # reads are at the end.
    def wait_for_close(client)
      assert IO.select([client.connection.connection], nil, nil, 2), "the connection wasn't closed"
    end

    it "puts and reserves over the socket, which has no host or port" do
      @client = Tuber.new("unix:#{@path}")
      conn = @client.connection

      assert_kind_of UNIXSocket, conn.connection
      assert_equal "unix:#{@path}", conn.address
      assert_nil conn.host
      assert_nil conn.port
      assert_equal %(#<Tuber::Connection address="unix:#{@path}">), conn.to_s

      @client.tubes['unix-test'].put('over a socket')
      @client.tubes.watch!('unix-test')
      job = @client.tubes.reserve(1)
      assert_equal 'over a socket', job.body
      job.delete
    end

    it "takes one from TUBER_URL" do
      ENV['TUBER_URL'] = " unix:#{@path}\n"
      @client = Tuber.new
      assert_equal "unix:#{@path}", @client.connection.address
    ensure
      ENV.delete('TUBER_URL')
    end

    it "takes one in an array" do
      @client = Tuber.new(["unix:#{@path}"])
      assert_equal "unix:#{@path}", @client.connection.address
    end

    it "keeps a relative path's place when the process changes directory" do
      Dir.chdir(@dir) { @client = Tuber.new('unix:tuber.sock') }

      # The address is the one to connect again with, as schedules.sync does.
      assert_equal "unix:#{@path}", @client.connection.address
      @client.connection.reconnect!
      assert_equal 'OK', @client.connection.transmit('stats')[:status]
    end

    it "doesn't expand a ~, as the server doesn't" do
      err = assert_raises(Tuber::NotConnected) { Dir.chdir(@dir) { Tuber.new('unix:~/t.sock') } }
      assert_includes err.message, "'unix:#{@dir}/~/t.sock'"
    end

    it "leaves a .. to the system, which follows a symlink before it" do
      # As the server does: going up from current is going up from releases/5.
      FileUtils.mkdir_p(File.join(@dir, 'releases/5'))
      File.symlink('releases/5', File.join(@dir, 'current'))
      proxy = UnixOutageProxy.new(File.join(@dir, 'releases/up.sock'), tuber_host, tuber_port)

      client = Tuber.new("unix:#{@dir}/current/../up.sock")
      assert_equal 'OK', client.connection.transmit('stats')[:status]
      client.close

      client = Dir.chdir(@dir) { Tuber.new('unix:current/../up.sock') }
      assert_equal 'OK', client.connection.transmit('stats')[:status]
    ensure
      client.close if client
      proxy.stop if proxy
    end

    it "says so when the path is too long" do
      err = assert_raises(Tuber::NotConnected) { Tuber.new("unix:/#{'p' * 200}") }
      assert_match(/too long/, err.message)
    end

    it "says so when there's no path" do
      err = assert_raises(Tuber::NotConnected) { Tuber.new('unix:') }
      assert_match(/needs a path/, err.message)
    end

    it "names the path when it can't connect" do
      @proxy.stop

      err = assert_raises(Tuber::NotConnected) { Tuber.new("unix:#{@path}") }

      assert err.message.start_with?("Connection to beanstalk 'unix:#{@path}' is closed!"),
        "expected the path in the message, got #{err.message.inspect}"
      assert_kind_of Errno::ENOENT, err.cause
    end

    it "rides out a restart that takes the file away, and puts its tubes back" do
      @client = Tuber.new("unix:#{@path}")
      @client.tubes.watch!('unix-test')
      @proxy.stop
      wait_for_close(@client)

      tries = 0
      @client.connection.stubs(:sleep).with do
        tries += 1
        @proxy.start if tries == 2
        true
      end

      assert_equal ['unix-test'], @client.connection.transmit('list-tubes-watched')[:body]
      assert_equal 2, tries
    end

    it "rides out one that leaves the file behind" do
      @client = Tuber.new("unix:#{@path}")
      @client.connection.transmit('stats') # so the proxy has accepted it
      @proxy.crash
      wait_for_close(@client)

      tries = 0
      @client.connection.stubs(:sleep).with do
        tries += 1
        @proxy.start if tries == 2
        true
      end

      assert_equal 'OK', @client.connection.transmit('stats')[:status]
      assert_equal 2, tries
    end

    it "tries again when the server has no room for another connection yet" do
      # Linux's answer for a socket whose backlog is full. TCP's is to wait.
      socket = UNIXSocket.new(@path)
      UNIXSocket.stubs(:new).raises(Errno::EAGAIN.new).then.returns(socket)

      @client = Tuber.new("unix:#{@path}")

      assert_same socket, @client.connection.connection
    end
  end # unix: address

  describe 'for #close' do
    before do
      @host = tuber_address
      @bc = Tuber::Connection.new(@host)
    end

    it "should clear connection" do
      assert_kind_of TCPSocket, @bc.connection
      @bc.close
      assert_nil @bc.connection
      assert_raises(Tuber::NotConnected) { @bc.transmit 'stats' }
    end

    it "should stay closed: a command after it doesn't reconnect" do
      @bc.close
      $connects = []

      assert_raises(Tuber::NotConnected) { @bc.transmit 'stats' }

      assert_empty $connects
      assert_nil @bc.connection
    ensure
      $connects = nil
    end
  end # close

  describe 'for a server that stays down past the reconnect' do
    # The outage that left a client dead: the server goes, the command that
    # notices retries its connect and gives up while the server is still
    # down, and every command after that raised NotConnected, without a
    # cause, until the process restarted, even with the server back.
    before do
      @proxy = OutageProxy.new(tuber_host, tuber_port)
      @client = Tuber.new("127.0.0.1:#{@proxy.port}")
      @client.tubes.use('outage-used')
      @client.tubes.watch('outage-a')
      @client.tubes.watch('outage-b')
      @client.tubes.ignore('default')
    end

    after do
      $connects = nil
      $connect_stall = nil
      @client.close rescue nil
      @proxy.stop rescue nil
    end

    # Stops the server and sends a command, which retries its reconnect and
    # gives up, leaving the connection lost.
    def lose_connection
      @proxy.stop
      err = assert_raises(Tuber::NotConnected) do
        @client.connection.transmit('list-tube-used', retry_interval: 0.01)
      end
      assert_match(/ECONNREFUSED/, err.message)
      assert_nil @client.connection.connection
    end

    it "reconnects on the first command after the server is back, with its tubes" do
      lose_connection
      @proxy.start

      assert_equal 'outage-used', @client.tubes.used.name
      assert_equal %w[outage-a outage-b], @client.tubes.watched.map(&:name).sort
      id = @client.connection.transmit("put 0 0 60 6\r\noutage")[:id]
      assert_equal 'outage-used', @client.jobs.find(id).stats.tube
    ensure
      @client.jobs.find(id)&.delete if id
    end

    it "tries one connect per command while the server is still down, and says why it failed" do
      lose_connection
      $connects = []

      2.times do
        err = assert_raises(Tuber::NotConnected) { @client.tubes.used }
        assert_match(/ECONNREFUSED/, err.message)
        assert_kind_of Errno::ECONNREFUSED, err.cause
      end

      assert_equal [@proxy.port, @proxy.port], $connects
    end

    it "makes one connection however many threads find it lost" do
      lose_connection
      @proxy.start
      accepted = @proxy.accepted
      # A slow connect, so threads that check for a lost connection while
      # another is making one would each make their own.
      $connects = []
      $connect_stall = { @proxy.port => 0.2 }

      threads = Array.new(5) { Thread.new { @client.connection.transmit('list-tube-used')[:id] } }

      # Without the heal lock a thread can wait forever for a reply that went
      # to a socket another thread replaced.
      assert_equal ['outage-used'] * 5, threads.map { |t| t.join(5) ? t.value : :hung }
      assert_equal 1, $connects.count(@proxy.port)
      assert_equal accepted + 1, @proxy.accepted
    end

    # Runs +count+ threads that each send the block's command on the socket the
    # server just closed, and all fail on it before one of them reconnects.
    # Returns what each raised.
    def all_lose_one_socket(count)
      arrived = Queue.new
      go = Queue.new
      @client.connection.singleton_class.prepend(Module.new do
        define_method(:_replace_socket) do |socket, **options|
          arrived << socket
          go.pop
          super(socket, **options)
        end
        private :_replace_socket
      end)
      threads = Array.new(count) do
        Thread.new do
          yield
          nil
        rescue StandardError => e
          e
        end
      end
      sockets = Array.new(count) { Timeout.timeout(5) { arrived.pop } }
      assert_equal 1, sockets.uniq.size
      $connects = []
      count.times { go << true }
      threads.map { |t| Timeout.timeout(10) { t.value } }
    end

    it "spends the tries once however many threads lost the connection" do
      # Each made every try, one thread after another, so with a client shared
      # by a web process's threads the last of eight waited sixteen seconds.
      @proxy.stop

      errors = all_lose_one_socket(3) do
        @client.connection.transmit('list-tube-used', retry_interval: 0.01)
      end

      errors.each do |err|
        assert_kind_of Tuber::NotConnected, err
        assert_kind_of Errno::ECONNREFUSED, err.cause
      end
      # The first thread's, then one for each of the others, as for any
      # command once the tries have run out.
      assert_equal Tuber::Connection::MAX_RETRIES + 2, $connects.size
    end

    it "has the full set of tries again for the next connection it loses" do
      lose_connection
      @proxy.start
      @client.tubes.used
      $connects = []

      lose_connection

      assert_equal Tuber::Connection::MAX_RETRIES, $connects.size
    end

    it "stays closed when #close runs while a command retries its reconnect" do
      # A shutdown during an outage. The command waiting between connect
      # attempts used to reconnect once the server was back, replay the tube
      # state and send itself again, on a connection the app had closed.
      @proxy.stop
      $connects = []
      worker = Thread.new do
        Thread.current.report_on_exception = false
        @client.connection.transmit('list-tube-used', retry_interval: 0.3)
      end
      Timeout.timeout(5) { Thread.pass until $connects.any? }
      @client.close
      @proxy.start

      assert_raises(Tuber::NotConnected) { Timeout.timeout(5) { worker.value } }
      assert_nil @client.connection.connection
      assert_raises(Tuber::NotConnected) { @client.tubes.used }
    end

    it "stays closed when #close runs while a command is connecting" do
      @client.connection.send(:_drop_socket) # lost: the next command reconnects first
      $connects = []
      $connect_stall = { @proxy.port => 0.3 }
      worker = Thread.new do
        Thread.current.report_on_exception = false
        @client.connection.transmit('list-tube-used')
      end
      Timeout.timeout(5) { Thread.pass until $connects.any? }
      @client.close

      assert_raises(Tuber::NotConnected) { Timeout.timeout(5) { worker.value } }
      assert_nil @client.connection.connection
    end

    it "sends no other command on the new socket before its tube state is back" do
      # A put that went out between the connect and the replayed `use` would
      # land in the default tube.
      lose_connection
      @proxy.start
      @client.connection.singleton_class.prepend(Module.new do
        private def _replay(command)
          sleep 0.3 if command.start_with?('watch')
          super
        end
      end)

      healer = Thread.new { @client.connection.transmit('list-tube-used') }
      sleep 0.1 until @client.connection.connection || !healer.alive?
      id = @client.connection.transmit("put 0 0 60 6\r\noutage")[:id]

      assert_equal 'outage-used', healer.value[:id]
      assert_equal 'outage-used', @client.jobs.find(id).stats.tube
    ensure
      @client.jobs.find(id)&.delete if id
    end

    it "drops a socket whose replay failed partway, and replays it all on the next command" do
      # A socket with half its tube state would send a put to the wrong tube.
      lose_connection
      @proxy.start
      $replay_fail = true
      @client.connection.singleton_class.prepend(Module.new do
        private def _replay(command)
          if $replay_fail && command == 'watch outage-b'
            $replay_fail = false
            raise Errno::EPIPE
          end
          super
        end
      end)

      err = assert_raises(Tuber::NotConnected) { @client.tubes.used }
      assert_match(/EPIPE/, err.message)
      assert_nil @client.connection.connection

      assert_equal 'outage-used', @client.tubes.used.name
      assert_equal %w[outage-a outage-b], @client.tubes.watched.map(&:name).sort
    ensure
      $replay_fail = false
    end

    it "replays the used tube first, so a refused watch doesn't send puts to default" do
      # An error reply stops the replay and keeps the socket. A weighted
      # watch refused by a server without weights used to stop it before the
      # `use`, and every later put went to the default tube without a word.
      lose_connection
      @proxy.start
      @client.connection.singleton_class.prepend(Module.new do
        private def _round_trip(command, body = nil)
          return "BAD_FORMAT" if command == 'watch outage-b'
          super
        end
      end)

      assert_raises(Tuber::BadFormatError) { @client.tubes.used }
      refute_nil @client.connection.connection

      id = @client.tubes.find('outage-used').put('outage')[:id]
      assert_equal 'outage-used', @client.jobs.find(id).stats.tube
    ensure
      @client.jobs.find(id)&.delete if id
    end
  end # server that stays down past the reconnect

  describe 'for a connect that drops before its tube state is back' do
    # A Docker port forward while the container restarts, or a server that
    # accepts before it's ready: the connect goes through and the socket
    # closes while the tube state is replayed on it. Only refused connects
    # counted against the tries, so the first such drop raised NotConnected
    # with the rest of them unspent.
    before do
      @proxy = OutageProxy.new(tuber_host, tuber_port)
      @client = Tuber.new("127.0.0.1:#{@proxy.port}")
      @client.tubes.use('replay-used')
      @client.tubes.watch('replay-a')
      @client.tubes.watch('replay-b')
      @client.tubes.ignore('default')
    end

    after do
      @client.close rescue nil
      @proxy.stop rescue nil
    end

    # Cuts every connection, and drops the next +count+ made.
    def restart_dropping(count)
      @proxy.stop
      @proxy.drop_next(count)
      @proxy.start
    end

    def assert_tube_state
      assert_equal 'replay-used', @client.tubes.used.name
      assert_equal %w[replay-a replay-b], @client.tubes.watched.map(&:name).sort
    end

    it "spends a try of reconnect! on each, then replays it all" do
      restart_dropping(2)

      @client.reconnect!(tries: 3, retry_interval: 0.01)

      assert_equal 2, @proxy.dropped
      assert_tube_state
    end

    it "raises NotConnected, saying why, once reconnect!'s tries are spent" do
      restart_dropping(10)

      err = assert_raises(Tuber::NotConnected) { @client.reconnect!(tries: 3, retry_interval: 0.01) }

      assert_equal 3, @proxy.dropped
      assert_match(/EOFError|ECONNRESET|EPIPE/, err.message)
      refute_nil err.cause
      assert_nil @client.connection.connection
    end

    it "counts refused and dropped connects against the same tries" do
      restart_dropping(10)
      refusals = 1
      @client.connection.singleton_class.prepend(Module.new do
        define_method(:establish_connection) do
          refusals -= 1
          raise Errno::ECONNREFUSED if refusals >= 0
          super()
        end
        protected :establish_connection
      end)

      assert_raises(Tuber::NotConnected) { @client.reconnect!(tries: 3, retry_interval: 0.01) }

      assert_equal 2, @proxy.dropped
    end

    it "waits the retry interval after each" do
      restart_dropping(2)
      waits = []
      @client.connection.stubs(:sleep).with { |secs| waits << secs }

      @client.reconnect!(tries: 3, retry_interval: 0.25)

      assert_equal [0.25, 0.25], waits
    end

    it "spends the tries of the reconnect a command makes, then sends it again" do
      restart_dropping(2)

      res = @client.connection.transmit('list-tube-used', retry_interval: 0.01)

      assert_equal 'replay-used', res[:id]
      assert_equal 2, @proxy.dropped
      assert_tube_state
    end

    it "makes one try for a command on a connection already given up on" do
      # Fail fast while the server is down: the next command tries again.
      @client.connection.send(:_drop_socket)
      @proxy.drop_next(10)

      assert_raises(Tuber::NotConnected) { @client.tubes.used }

      assert_equal 1, @proxy.dropped
    end

    it "doesn't try again when the server refuses part of the tube state" do
      # It's up and answering, and would refuse it every time.
      accepted = @proxy.accepted
      @client.connection.singleton_class.prepend(Module.new do
        private def _round_trip(command, body = nil)
          return "BAD_FORMAT" if command == 'watch replay-b'
          super
        end
      end)

      assert_raises(Tuber::BadFormatError) { @client.reconnect!(tries: 3, retry_interval: 0.01) }

      assert_equal accepted + 1, @proxy.accepted
      refute_nil @client.connection.connection
    end

    it "doesn't try again when the server doesn't answer the replay" do
      # It's up but hung, and each try would wait out read_timeout, with
      # every other thread waiting for the lock.
      replays = 0
      @client.connection.singleton_class.prepend(Module.new do
        define_method(:_round_trip) do |command, body = nil|
          raise Errno::ETIMEDOUT if command == 'watch replay-b' && (replays += 1)
          super(command, body)
        end
        private :_round_trip
      end)

      err = assert_raises(Tuber::NotConnected) { @client.reconnect!(tries: 3, retry_interval: 0.01) }

      assert_equal 1, replays
      assert_match(/ETIMEDOUT/, err.message)
      assert_nil @client.connection.connection
    end

    it "stops trying when #close runs meanwhile" do
      restart_dropping(1000)
      worker = Thread.new do
        Thread.current.report_on_exception = false
        @client.reconnect!(tries: 1000, retry_interval: 0.1)
      end
      Timeout.timeout(5) { Thread.pass until @proxy.dropped > 0 }
      @client.close

      assert_raises(Tuber::NotConnected) { Timeout.timeout(5) { worker.value } }
      assert_nil @client.connection.connection
    end
  end # connect that drops before its tube state is back

  describe 'for a connect that drops once the command is sent again' do
    # The same outage for a client with no tube state: nothing is replayed,
    # so the reconnect looked good, and the command sent again was the first
    # to find it wasn't. It reconnected and sent it again, at once and for as
    # long as the outage lasted: thousands of connects a second.
    before do
      @proxy = OutageProxy.new(tuber_host, tuber_port)
      @client = Tuber.new("127.0.0.1:#{@proxy.port}")
      @conn = @client.connection
      @conn.transmit('list-tube-used')
    end

    after do
      @client.close rescue nil
      @proxy.stop rescue nil
    end

    # Cuts every connection, and drops the next +count+ made.
    def restart_dropping(count)
      @proxy.stop
      @proxy.drop_next(count)
      @proxy.start
    end

    # Sends a command that's safe to send again. Not for long: should it
    # reconnect without end, the test fails rather than hangs.
    def send_command(**options)
      Timeout.timeout(10) { @conn.transmit('list-tube-used', retry_interval: 0.01, **options) }
    end

    it "spends a try on each, then answers once one holds" do
      restart_dropping(2)

      assert_equal 'default', send_command[:id]

      assert_equal 2, @proxy.dropped
    end

    it "raises NotConnected, saying why, once the tries are spent" do
      restart_dropping(20)

      err = assert_raises(Tuber::NotConnected) { send_command }

      assert_equal Tuber::Connection::MAX_RETRIES, @proxy.dropped
      assert_match(/EOFError|ECONNRESET|EPIPE/, err.message)
      refute_nil err.cause
      assert_nil @conn.connection
    end

    it "picks up again on the first command after the outage" do
      restart_dropping(20)
      assert_raises(Tuber::NotConnected) { send_command }
      @proxy.drop_next(0)

      assert_equal 'default', send_command[:id]
    end

    it "waits the retry interval after each" do
      restart_dropping(2)
      waits = []
      @conn.stubs(:sleep).with { |secs| waits << secs }

      send_command(retry_interval: 0.25)

      assert_equal [0.25, 0.25], waits
    end

    it "counts refused and dropped connects against the same tries" do
      restart_dropping(20)
      refusals = 1
      @conn.singleton_class.prepend(Module.new do
        define_method(:establish_connection) do
          refusals -= 1
          raise Errno::ECONNREFUSED if refusals >= 0
          super()
        end
        protected :establish_connection
      end)

      assert_raises(Tuber::NotConnected) { send_command }

      assert_equal Tuber::Connection::MAX_RETRIES - 1, @proxy.dropped
    end

    it "counts them on a connection whose tube state went back on first" do
      # Each new connection answers the replay, then drops the command.
      @client.tubes.watch('drops-after-replay')
      connects = drops = 0
      @conn.singleton_class.prepend(Module.new do
        define_method(:establish_connection) do
          connects += 1
          super()
        end
        protected :establish_connection
        define_method(:_write) do |data, read_timeout: nil|
          raise EOFError, 'dropped' if data.start_with?('list-tube-used') && (drops += 1) <= 20
          super(data, read_timeout: read_timeout)
        end
        private :_write
      end)

      assert_raises(Tuber::NotConnected) { send_command }

      assert_equal Tuber::Connection::MAX_RETRIES, connects
    end

    it "has the full set of tries on a connection that was lost before" do
      # As when a draining server was given up on, and then restarts: the
      # next command gets through to it just before it goes.
      @conn.send(:_drop_socket)
      @proxy.drop_next(2)
      assert_equal 'default', send_command[:id]
      assert_equal 2, @proxy.dropped

      @conn.send(:_drop_socket)
      @proxy.drop_next(20)
      assert_raises(Tuber::NotConnected) { send_command }
      assert_equal 2 + Tuber::Connection::MAX_RETRIES, @proxy.dropped
    end

    it "keeps other threads' commands off the dropped connection while it waits" do
      # A put sent on it would fail, and not be sent again.
      restart_dropping(1)
      waiting = Queue.new
      @conn.singleton_class.prepend(Module.new do
        define_method(:sleep) do |secs|
          waiting << secs
          super(secs)
        end
        private :sleep
      end)
      retrier = Thread.new { send_command(retry_interval: 0.5) }
      Timeout.timeout(5) { waiting.pop }

      id = @conn.transmit("put 0 0 60 1\r\nx")[:id]

      assert_equal 'default', retrier.value[:id]
      assert id
    ensure
      @client.jobs.find(id)&.delete if id
    end

    it "spends nothing on a connection another thread has replaced" do
      attempts = 0
      @conn.expects(:sleep).never

      result = @conn.send(:_with_retry, retry_interval: 0.01) do
        attempts += 1
        if attempts <= Tuber::Connection::MAX_RETRIES + 2
          @conn.reconnect! # stands in for the other thread
          raise EOFError
        end
        :answered
      end

      assert_equal :answered, result
      refute_nil @conn.connection
    end

    it "goes on for as long as it takes when each held a while first" do
      # A proxy that cuts idle connections: a worker's reserve has to
      # outlast any number of those.
      restart_dropping(10)
      clock = 0
      @conn.singleton_class.prepend(Module.new { define_method(:_now) { clock += Tuber::Connection::QUICK_DROP } })

      assert_equal 'default', send_command[:id]

      assert_equal 10, @proxy.dropped
    end

    it "starts the count again after one that held a while" do
      ages = [0, 0, 60, 0, 0].flat_map { |age| [0, age] } # each connection's start, and its end
      restart_dropping(5)
      @conn.singleton_class.prepend(Module.new { define_method(:_now) { ages.shift || 0 } })

      assert_equal 'default', send_command[:id]

      assert_equal 5, @proxy.dropped
    end

    it "still raises a put's own error, after one reconnect" do
      restart_dropping(20)

      assert_raises(EOFError, Errno::ECONNRESET, Errno::EPIPE) do
        Timeout.timeout(10) { @conn.transmit("put 0 0 60 1\r\nx") }
      end

      # The new connection looked good, and nothing was sent on it.
      assert_operator @proxy.dropped, :<=, 1
    end
  end # connect that drops once the command is sent again

  describe 'for drain and undrain commands' do
    it "should return DRAINING status for drain command" do
      @bc = Tuber::Connection.new(tuber_address)
      TCPSocket.any_instance.stubs(:write)
      TCPSocket.any_instance.expects(:readline).returns("DRAINING\r\n")
      res = @bc.transmit("drain")
      assert_equal 'DRAINING', res[:status]
    end

    it "should return NOT_DRAINING status for undrain command" do
      @bc = Tuber::Connection.new(tuber_address)
      TCPSocket.any_instance.stubs(:write)
      TCPSocket.any_instance.expects(:readline).returns("NOT_DRAINING\r\n")
      res = @bc.transmit("undrain")
      assert_equal 'NOT_DRAINING', res[:status]
    end

    it "should still raise DrainingError for non-drain commands" do
      @bc = Tuber::Connection.new(tuber_address)
      TCPSocket.any_instance.stubs(:write)
      TCPSocket.any_instance.expects(:readline).times(3).returns("DRAINING\r\n")
      assert_raises(Tuber::DrainingError) { @bc.transmit("put 0 0 100 4\r\ntest") }
    end
  end # drain and undrain

  describe 'for a put refused with OUT_OF_STORAGE' do
    # Tuber answers OUT_OF_STORAGE once a persistent server's disk budget
    # (--max-storage-bytes) is spent. It must raise like OUT_OF_MEMORY does,
    # not come back as a hash a caller would read as a successful put.
    it "should raise" do
      @bc = Tuber::Connection.new(tuber_address)
      TCPSocket.any_instance.stubs(:write)
      TCPSocket.any_instance.expects(:readline).returns("OUT_OF_STORAGE\r\n")
      err = begin
        @bc.transmit("put 0 0 100 4\r\ntest")
        nil
      rescue Tuber::UnexpectedResponse => e
        e
      end
      refute_nil err, "OUT_OF_STORAGE came back as a result instead of raising"
      assert_equal 'OUT_OF_STORAGE', err.status
      assert_equal 'OutOfStorageError', err.class.name.split('::').last
    end
  end # OUT_OF_STORAGE

  # tuber puts each job's stats on its RESERVED line once the connection has
  # sent `reserve-meta on` (tuberq/tuber#11), and the connection sends it
  # before a socket's first reserve.
  describe 'for reserve-meta' do
    before do
      require_reserve_meta!
      @beanstalk = Tuber.new(tuber_address) # cleared by the suite's teardown
      @bc = @beanstalk.connection
      @tube = @beanstalk.tubes["gemtest.meta.#{rand(1 << 30)}"]
      @beanstalk.tubes.use(@tube.name)
      @beanstalk.tubes.watch!(@tube.name)
    end

    after do
      @beanstalk.close if @beanstalk # nil when the server hasn't reserve-meta
    end

    # Records each reserve-meta the connection sends by itself, from now on.
    def record_probes
      probes = []
      @bc.singleton_class.prepend(Module.new do
        define_method(:_round_trip) do |command, body = nil|
          probes << command if command.start_with?('reserve-meta')
          super(command, body)
        end
        private :_round_trip
      end)
      probes
    end

    it "puts the job's stats on a reserved job, and reads its body whole" do
      id = @tube.put("hello", pri: 100, ttr: 120, grp: 'import')[:id]

      res = @bc.transmit('reserve-with-timeout 0')

      assert_equal id, res[:id]
      assert_equal 'hello', res[:body]
      stats = res[:reserve_stats]
      assert_equal @tube.name, stats['tube']
      assert_equal 100, stats['pri']
      assert_equal 120, stats['ttr']
      assert_equal 1, stats['reserves']
      assert_equal 'import', stats['group']
      assert_equal({ status: 'USING', id: @tube.name }, @bc.transmit('list-tube-used'))
    end

    it "puts them on every job of a reserve-batch" do
      ids = %w[one two three].map { |body| @tube.put(body)[:id] }

      jobs = @bc.reserve_batch(3)

      assert_equal ids, jobs.map { |job| job[:id] }
      assert_equal %w[one two three], jobs.map { |job| job[:body] }
      assert_equal [@tube.name] * 3, jobs.map { |job| job[:reserve_stats]['tube'] }
    end

    it "puts them on a job reserved by id" do
      id = @tube.put('by id')[:id]

      assert_equal @tube.name, @bc.transmit("reserve-job #{id}")[:reserve_stats]['tube']
    end

    it "asks once per socket, before its first reserve" do
      3.times { |i| @tube.put("job #{i}") }
      probes = record_probes

      2.times { @bc.transmit('reserve-with-timeout 0') }
      assert_equal ['reserve-meta on'], probes

      @bc.reconnect! # the server releases the jobs the old socket held
      refute_nil @bc.transmit('reserve-with-timeout 0')[:reserve_stats]
      assert_equal ['reserve-meta on'] * 2, probes
    end

    it "never asks on a connection that only puts" do
      probes = record_probes
      @tube.put('only put')
      assert_equal [], probes
    end

    it "leaves them off, across a reconnect, once the caller turned them off" do
      @bc.transmit('reserve-meta off')
      probes = record_probes
      2.times { |i| @tube.put("plain #{i}") }

      res = @bc.transmit('reserve-with-timeout 0')
      assert_equal 'plain 0', res[:body]
      assert_nil res[:reserve_stats]

      @bc.reconnect!
      assert_nil @bc.transmit('reserve-with-timeout 0')[:reserve_stats]
      assert_equal [], probes
    end

    it "asks again once the caller turned them back on" do
      @bc.transmit('reserve-meta off')
      @bc.transmit('reserve-meta on')
      probes = record_probes
      @tube.put('again')

      @bc.reconnect!
      refute_nil @bc.transmit('reserve-with-timeout 0')[:reserve_stats]
      assert_equal ['reserve-meta on'], probes
    end

    it "doesn't take a reserve-meta the server refused as the caller's choice" do
      assert_raises(Tuber::BadFormatError) { @bc.transmit('reserve-meta yes') }
      @tube.put('still asked')

      refute_nil @bc.transmit('reserve-with-timeout 0')[:reserve_stats]
    end
  end # reserve-meta

  describe 'for a server without reserve-meta' do
    before do
      @beanstalk = Tuber.new(tuber_address, session: false) # cleared by the suite's teardown
      @tube = @beanstalk.tubes["gemtest.nometa.#{rand(1 << 30)}"]
    end

    after do
      @beanstalk.close
    end

    it "takes any reply but RESERVE_META on to mean jobs come without their stats" do
      # beanstalkd answers BAD_FORMAT: it reads the line as a reserve with
      # something after it. An older tuber answers UNKNOWN_COMMAND.
      @beanstalk.connection.expects(:_round_trip).with('reserve-meta on').once.returns('BAD_FORMAT')
      @tube.put('plain')

      job = @tube.reserve(0)

      assert_equal 'plain', job.body
      assert_nil job.reserve_stats
      assert_equal @tube.name, job.tube # from stats-job
    end
  end # server without reserve-meta

  describe 'for a job_parser that raises' do
    # A parser that raised partway through a reply left the rest of it on the
    # socket: the CRLF after the body, and for reserve-batch every job after
    # it. Each later command then read the one before's leftovers as its
    # reply, and `list-tube-used` came back as {status: nil}.
    before do
      @client = Tuber.new(tuber_address)
      @tube = @client.tubes["gemtest.parser.#{rand(1 << 30)}"]
      @client.tubes.use(@tube.name)
      @ids = []
    end

    after do
      Tuber.configure.job_parser = lambda { |b| b }
      @ids.each { |id| @client.connection.transmit("delete #{id}") rescue nil }
      @client.close
    end

    def strict_json!
      Tuber.configure.job_parser = lambda { |b| JSON.parse(b) }
    end

    it "leaves nothing of a peeked job on the socket" do
      @ids << @tube.put("not json")[:id]
      strict_json!

      assert_raises(JSON::ParserError) { @tube.peek(:ready) }

      assert_equal({ status: 'USING', id: @tube.name }, @client.connection.transmit('list-tube-used'))
    end

    it "reads every job of a reserve-batch off the socket" do
      require_tuber!
      @ids.concat(['"first"', 'not json', '"third"'].map { |body| @tube.put(body)[:id] })
      @client.tubes.watch!(@tube.name)
      strict_json!

      assert_raises(JSON::ParserError) { @client.tubes.reserve_batch(3) }

      assert_equal({ status: 'USING', id: @tube.name }, @client.connection.transmit('list-tube-used'))
      assert_equal 3, @client.jobs.touch_all # all three reserved, none left unread
    end
  end # job_parser that raises
end # Tuber::Connection
