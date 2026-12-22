# frozen_string_literal: true

# The tuber-client-conformance suite, run against this gem: each case in its
# cases/ as a test, against a fake server on a real socket, and its
# vectors/http-addresses.json. The suite is ../tuber-client-conformance from
# this checkout, or $TUBER_CLIENT_CONFORMANCE; without it these skip. Its
# README has the rules this follows.
#
#   ruby -Ilib test/conformance_test.rb
#
# conformance-rules: 2

require 'minitest/autorun'
require 'json'
require 'socket'
require 'digest'
require 'timeout'
require 'time'
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'tuber'

module Conformance
  REPO = File.expand_path('..', __dir__)
  SUITE = ENV['TUBER_CLIENT_CONFORMANCE'] || File.expand_path('../tuber-client-conformance', REPO)
  PRESENT = File.exist?(File.join(SUITE, 'suite.json'))

  # This client's row in clients.json, and its column in clients.md.
  NAME = 'tuber-ruby'
  COLUMN = 'Ruby'

  # Rule 8.
  BOUND = 10

  STARTED = Time.now.utc
  RESULTS = {}

  def self.read(*path)
    JSON.parse(File.read(File.join(SUITE, *path)))
  end

  def self.suite
    @suite ||= read('suite.json')
  end

  # Each case file's id, the case, and its bytes' sha256.
  def self.cases
    Dir.glob(File.join(SUITE, 'cases', '*.json')).sort.map do |path|
      bytes = File.binread(path)
      [JSON.parse(bytes), Digest::SHA256.hexdigest(bytes)]
    end
  end

  # What each requirement needs, by id.
  def self.needs
    @needs ||= Dir.glob(File.join(SUITE, 'manifests', '*.json')).flat_map do |path|
      JSON.parse(File.read(path)).fetch('requirements')
    end.to_h { |req| [req['id'], req['needs']] }
  end

  # This client's cell for each row of clients.md's tables (rule 10).
  def self.features
    @features ||= begin
      text = File.read(File.join(SUITE, 'clients.md'))
      %w[commands features].each_with_object({}) do |table, cells|
        body = text[/<!-- #{table}:begin -->(.*?)<!-- #{table}:end -->/m, 1] or next
        lines = body.lines.map(&:strip).select { |l| l.start_with?('|') }
        split = ->(l) { l.sub(/\A\|/, '').sub(/\|\z/, '').split('|').map(&:strip) }
        column = split.(lines.shift).index(COLUMN) or next
        lines.drop(1).each { |l| row = split.(l); cells[row[0].delete('`')] = row[column].to_s.split.first }
      end
    end
  end

  # Why this client can't be held to +kase+, or nil.
  def self.skip_reason(kase)
    missing = kase['calls'].map { |call| call['op'] } - Harness::OPS
    return "no call for #{missing.join(', ')}" unless missing.empty?

    gate = needs[kase['requirement']] or return nil
    wanted = Array(gate['feature'])
    return nil if wanted.any? { |f| features[f] == 'in' }

    "needs #{wanted.join(' or ')}, which clients.md doesn't have as in for #{COLUMN}"
  end

  # Rule 11.
  def self.write_results
    return if RESULTS.empty?

    path = ENV['TUBER_CLIENT_RESULTS'] || File.join(SUITE, 'results', "#{NAME}.json")
    head = `git -C #{REPO} rev-parse --short HEAD 2>/dev/null`.strip
    dirty = !`git -C #{REPO} status --porcelain --untracked-files=no 2>/dev/null`.strip.empty?
    File.dirname(path).then { |dir| Dir.mkdir(dir) unless Dir.exist?(dir) }
    File.write(path, JSON.pretty_generate(
      'rules' => suite['rules'], 'commit' => "#{head}#{'+' if dirty}", 'at' => STARTED.iso8601,
      'results' => RESULTS.sort.to_h
    ) + "\n")
  end

  # The fake server: a real socket on localhost that plays a case's exchanges
  # (rules 1 and 3 to 6).
  class Fake
    attr_reader :port

    def initialize(kase, profile)
      @exchanges = kase['exchanges']
      # Which connection each exchange is on: the next one after a close.
      on = 0
      @conn_of = @exchanges.map { |e| on.tap { on += 1 if e['close'] } }
      named = @exchanges.filter_map { |e| e['send']&.[](/\A[^ \r]*/) }
      @probes = Conformance.suite['probes'] - named
      @bodies = Conformance.suite['bodies']
      @profile = profile
      @next = 0
      @session_ids = {} # by the name the case gives each
      @failures = []
      @judging = true
      @lock = Mutex.new
      @sockets = []
      @server = TCPServer.new('127.0.0.1', 0)
      @port = @server.addr[1]
      @acceptor = Thread.new { accept }
    end

    # Rule 7: what the client sends once the last call has returned isn't
    # judged. A command it sent before then may not have been read yet, so
    # this waits for the exchanges to be used, briefly.
    def stop_judging
      deadline = Time.now + 1
      sleep 0.01 until @lock.synchronize { @next == @exchanges.size } || Time.now > deadline
      sleep 0.05
      @lock.synchronize do
        @judging = false
        @failures + @exchanges.drop(@next).each_with_index.map do |e, i|
          "exchange #{@next + i} was never used: #{(e['send'] || e['upgrade']).inspect}"
        end
      end
    end

    def close
      @server.close rescue nil
      @lock.synchronize { @sockets.each { |s| s.close rescue nil } }
      @acceptor.kill
    end

    private

    def accept
      conn = 0
      loop do
        socket = @server.accept
        @lock.synchronize { @sockets << socket }
        Thread.new(socket, conn) { |s, c| serve(s, c) }
        conn += 1
      end
    rescue IOError, SystemCallError
      nil
    end

    # The next exchange, if it is on connection +conn+.
    def exchange_for(conn)
      @lock.synchronize { @exchanges[@next] if @next < @exchanges.size && @conn_of[@next] == conn }
    end

    def serve(socket, conn)
      used = 'default'
      loop do
        ex = exchange_for(conn)
        if ex && ex['upgrade']
          why = read_upgrade(socket, ex)
          return refuse(socket, "connection #{conn}: #{why}") if why
        else
          line = socket.gets("\n", 65_536)
          if line.nil?
            fail("connection #{conn} was closed with exchange #{@next} left on it") if ex
            return
          end
          line = line.b
          return refuse(socket, "connection #{conn}: a line without its CRLF: #{line.inspect}") unless line.end_with?("\r\n")

          line = line.chomp("\r\n")
          verb = line[/\A[^ ]*/]
          body = read_body(socket, verb, line)
          return refuse(socket, "connection #{conn}: #{line.inspect} has no body of the length it says") if body == :bad

          if @probes.include?(verb)
            socket.write(@profile['replies'].fetch(verb))
            next
          end
          return refuse(socket, "connection #{conn}: #{line.inspect} was sent where no exchange is left for it") unless ex

          want_line, want_rest = ex['send'].b.split("\r\n", 2)
          got = canonical(verb, line, body, used)
          want_line = name_session(want_line, line)
          if got.nil? || want_line.nil? || got != canonical(want_line[/\A[^ ]*/], want_line, want_rest, used)
            return refuse(socket, "connection #{conn}: sent #{(line + "\r\n" + body.to_s).inspect}, " \
                                  "where exchange #{@next} sends #{ex['send'].inspect}")
          end
          used = line.split(' ', 2)[1] if verb == 'use'
        end
        @lock.synchronize { @next += 1 }
        socket.write(ex['reply']) if ex['reply']
        if ex['close']
          socket.close
          return
        end
      end
    rescue IOError, SystemCallError => e
      fail("connection #{conn}: #{e.class}: #{e.message}") if exchange_for(conn)
    end

    # Rule 5: a command that doesn't match fails the case, and the connection
    # is closed without an answer.
    def refuse(socket, why)
      fail(why)
      socket.close rescue nil
    end

    def fail(why)
      @lock.synchronize { @failures << why if @judging }
    end

    # The head of an upgrade request, matched against +ex+: nil if it matches,
    # else why not.
    def read_upgrade(socket, ex)
      line = socket.gets("\n", 8192) or return 'closed before its request'
      line = line.b.chomp("\r\n")
      return "asked #{line.inspect}, where the upgrade is #{ex['upgrade'].inspect}" unless line == ex['upgrade']

      headers = {}
      loop do
        header = socket.gets("\n", 8192) or return 'closed in the middle of its request'
        header = header.b.chomp("\r\n")
        break if header.empty?

        name, value = header.split(':', 2)
        headers[name.strip.downcase] = value.to_s.strip
      end
      (ex['headers'] || {}).each do |name, value|
        got = headers[name.downcase]
        return "sent #{name}: #{got.inspect}, where the upgrade has #{value.inspect}" unless got == value
      end
      nil
    end

    # A command's body, as suite.json's bodies says: nil when it has none,
    # :bad when it isn't there.
    def read_body(socket, verb, line)
      spec = @bodies[verb] or return nil
      n = Integer(line.split(' ')[spec['bytes']].to_s, 10, exception: false)
      return :bad unless n && n >= 0

      want = n + (spec['crlf'] ? 2 : 0)
      data = want.zero? ? +'' : socket.read(want)
      return :bad unless data && data.bytesize == want
      return :bad if spec['crlf'] && !data.end_with?("\r\n")

      data.b
    end

    # +want+, a case's line, with any session it names in braces as the ID that
    # +line+ sends. nil when that can't be the one, which is the ID the name
    # had before, or for a new name one that no other has.
    def name_session(want, line)
      name = want[/\Asession \{(\w+)\}\z/, 1] or return want
      id = line[%r{\Asession ([A-Za-z0-9\-+/;.$_()]{1,36})\z}, 1] or return nil
      @lock.synchronize do
        @session_ids[name] ||= id unless @session_ids.value?(id)
        line if @session_ids[name] == id
      end
    end

    # The README's Matching: nil when it can't be read.
    def canonical(verb, line, rest, used)
      case verb
      when 'put'
        words = line.split(/ /, -1)
        tags = words.drop(5)
        tags -= ["tube:#{used}"] if @profile['put_tube']
        "#{(words.first(5) + tags.sort).join(' ')}\r\n#{rest}"
      when 'put-batch'
        count = Integer(line.split(' ')[1].to_s, 10, exception: false) or return nil
        jobs = frame(rest.to_s, count) or return nil
        "put-batch #{count}\r\n" + jobs.map do |job, body|
          canonical('put', "put #{job}", body, used).delete_prefix('put ')
        end.join
      else
        "#{line}\r\n#{rest}"
      end
    end

    # A put-batch's frame as its jobs, each its line and its body with the
    # body's CRLF: nil when it isn't +count+ of them exactly.
    def frame(data, count)
      at = 0
      jobs = Array.new(count) do
        eol = data.index("\r\n", at) or return nil
        job = data[at...eol]
        at = eol + 2
        n = Integer(job.split(' ')[3].to_s, 10, exception: false) or return nil
        body = data.byteslice(at, n + 2)
        return nil unless body && body.bytesize == n + 2 && body.end_with?("\r\n")

        at += n + 2
        [job, body]
      end
      at == data.bytesize ? jobs : nil
    end
  end

  # The calls (README § Operations), and what this gem's errors are (§ A case).
  module Harness
    OPS = %w[use watch ignore put put_batch peek_ready reserve_with_timeout
             delete release bury touch close].freeze

    module_function

    def perform(client, call, state)
      tube = -> { client.tubes[state[:tube]] }
      job = ->(c) { { pri: Integer(c['pri']), delay: Integer(c['delay']), ttr: Integer(c['ttr']) } }
      case call['op']
      when 'use'
        client.tubes.use(call['tube'])
        state[:tube] = call['tube']
      when 'watch' then client.tubes.watch(call['tube'])
      when 'ignore' then client.tubes.ignore(call['tube'])
      when 'put' then tube.().put(call['body'], job.(call))
      when 'put_batch' then tube.().put_batch(call['bodies'].split(',').map { |body| [body, job.(call)] })
      # The gem's peek answers NOT_FOUND with nil.
      when 'peek_ready' then tube.().peek(:ready) || raise(Tuber::NotFoundError.new('NOT_FOUND', 'peek-ready'))
      when 'reserve_with_timeout'
        reserved = client.tubes.reserve(Integer(call['timeout']))
        state[:jobs][reserved.id] = reserved
      when 'delete', 'touch' then state[:jobs].fetch(call['id']).public_send(call['op'])
      when 'release'
        state[:jobs].fetch(call['id']).release(pri: Integer(call['pri']), delay: Integer(call['delay']))
      when 'bury'
        state[:jobs].fetch(call['id']).bury({ pri: Integer(call['pri']), reason: call['reason'] }.compact)
      when 'close' then client.close
      else raise ArgumentError, "no call for #{call['op']}"
      end
    end

    # The error kind, and the reply's first word or the status where there is one.
    def classify(error)
      case error
      when Tuber::NotConnected
        case (cause = error.cause)
        when Tuber::NotUpgraded then cause.status ? ['not-upgraded', cause.status] : ['wrong-port']
        # A queue address answered in HTTP (Connection#_read_line).
        when Tuber::UnexpectedResponse then cause.status.to_s.start_with?('HTTP/') ? ['wrong-port'] : ['reply', cause.status]
        else ['connection-lost']
        end
      when Tuber::UnexpectedResponse then ['reply', error.status.to_s.split.first]
      when Tuber::MalformedReply then ['malformed']
      when ArgumentError, Tuber::InvalidTubeName then ['refused-locally']
      when EOFError, IOError, SystemCallError then ['connection-lost']
      else ["#{error.class}: #{error.message}"]
      end
    end
  end
end

# The gem is tested with minitest 4, and this runs under 5 too.
if Minitest.respond_to?(:after_run)
  Minitest.after_run { Conformance.write_results }
else
  MiniTest::Unit.after_tests { Conformance.write_results }
end

class ConformanceTest < (defined?(Minitest::Test) ? Minitest::Test : MiniTest::Unit::TestCase)
  def setup
    skip "no tuber-client-conformance at #{Conformance::SUITE}: set TUBER_CLIENT_CONFORMANCE" unless Conformance::PRESENT

    # Rule 2: waits shortened, the rest as an application leaves it.
    @interval = Tuber.configuration.connect_retry_interval
    Tuber.configuration.connect_retry_interval = 0.05
  end

  def teardown
    Tuber.configuration.connect_retry_interval = @interval if Conformance::PRESENT
  end

  # conformance: http-address-read-as-the-vectors-say
  def test_http_addresses_are_read_as_the_vectors_say
    vectors = Conformance.read('vectors', 'http-addresses.json')
    wrong = vectors['valid'].filter_map do |v|
      want = v.slice('tls', 'host', 'port', 'path')
      begin
        address = Tuber::HttpAddress.new(v['address'])
        got = { 'tls' => address.tls?, 'host' => address.host, 'port' => address.port, 'path' => address.path }
        "#{v['address'].inspect} read as #{got}, not #{want}" unless got == want
      rescue ArgumentError => e
        "#{v['address'].inspect} refused (#{e.message}), not read as #{want}"
      end
    end
    wrong += vectors['invalid'].filter_map do |v|
      Tuber::HttpAddress.new(v['address'])
      "#{v['address'].inspect} read, not refused: #{v['note']}"
    rescue ArgumentError
      nil
    end
    assert wrong.empty?, wrong.join("\n")
  end

  def run_case(kase, sha)
    if (why = Conformance.skip_reason(kase))
      Conformance::RESULTS[kase['id']] = { 'outcome' => 'skip', 'sha256' => sha }
      skip why
    end

    failures = judge(kase)
    Conformance::RESULTS[kase['id']] = { 'outcome' => failures.empty? ? 'pass' : 'fail', 'sha256' => sha }
    assert failures.empty?, "#{kase['id']}: #{kase['summary']}\n  #{failures.join("\n  ")}"
  end

  # Runs +kase+ (rules 2, 7 to 9), and says what went wrong.
  def judge(kase)
    profile = Conformance.read('servers', "#{kase['server']}.json")
    fake = Conformance::Fake.new(kase, profile)
    address = (kase['address'] || '{host}:{port}').gsub('{host}', '127.0.0.1').gsub('{port}', fake.port.to_s)
    failures = []
    outcome = nil
    timed_out = false
    client = nil
    state = { tube: 'default', jobs: {} }
    begin
      Timeout.timeout(Conformance::BOUND) do
        kase['calls'].each_with_index do |call, i|
          result = begin
            client ||= Tuber.new(address)
            Conformance::Harness.perform(client, call, state)
            ['ok']
          rescue StandardError => e
            ['error', *Conformance::Harness.classify(e)]
          end
          outcome = result
          next if i == kase['calls'].size - 1 || result == ['ok']

          failures << "call #{i} (#{call['op']}) reported #{result.drop(1).join(' ')}, where every call but the last must be ok"
          break
        end
      end
    rescue Timeout::Error
      timed_out = true
      failures << "ran out the #{Conformance::BOUND}-second bound"
    end
    failures.concat(fake.stop_judging)
    client&.close rescue nil
    fake.close
    failures.concat(expect(kase['expect'], outcome)) if outcome && !timed_out
    failures
  end

  # Rule 9.
  def expect(want, outcome)
    got = outcome.first
    return ["reported #{outcome.drop(1).join(' ')}, where the case expects ok"] if want['outcome'] == 'ok' && got != 'ok'
    return ["reported ok, where the case expects #{want['error'] || 'an error'}"] if want['outcome'] == 'error' && got == 'ok'
    return [] unless want['error']

    kind, detail = outcome.drop(1)
    wanted = [want['error'], want['reply'] || want['status']].compact
    return [] if kind == want['error'] && (wanted.size == 1 || detail == wanted[1])

    ["reported #{[kind, detail].compact.join(' ')}, where the case expects #{wanted.join(' ')}"]
  end

  if Conformance::PRESENT
    Conformance.cases.each do |kase, sha|
      define_method("test_case_#{kase['id'].tr('-', '_')}") { run_case(kase, sha) }
    end
  end
end
