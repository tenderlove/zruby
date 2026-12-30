require_relative "../../helper"
require "socket"
require "stringio"
require "tempfile"

# A small scheduler: one thread, `IO.select` and a list of what's ready.
class EventLoop
  attr_reader :calls

  def initialize
    @fiber = Fiber.current
    @reading = {}
    @writing = {}
    @timers = {}
    @blocked = {}.compare_by_identity
    @ready = []
    @lock = Mutex.new
    @wake = IO.pipe
    @calls = []
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def run
    until @reading.empty? && @writing.empty? && @timers.empty? && @blocked.empty? && @ready.empty?
      timeout = @timers.values.min
      timeout = [timeout - now, 0].max if timeout
      timeout = 0 unless @ready.empty?
      readable, writable = begin
        IO.select(@reading.keys + [@wake[0]], @writing.keys, nil, timeout)
      rescue IOError
        # One was closed. Its fiber is about to hear of it.
      end
      events = {}.compare_by_identity
      (readable || []).each do |io|
        next io.read_nonblock(100) if io.equal?(@wake[0])
        fiber = @reading[io]
        events[fiber] = (events[fiber] || 0) | IO::READABLE if fiber
      end
      (writable || []).each { |io| (fiber = @writing[io]) && events[fiber] = (events[fiber] || 0) | IO::WRITABLE }
      due = @timers.select { |_, at| at <= now }.keys
      ready = @lock.synchronize { @ready.slice!(0..) }
      events.each { |fiber, mask| fiber.transfer(mask) if fiber.alive? }
      due.each { |fiber| fiber.transfer(false) if @timers.key?(fiber) && fiber.alive? }
      ready.each { |fiber| fiber.transfer if fiber.alive? }
    end
  end

  def scheduler_close
    @calls << :close
    run
  ensure
    @wake.each(&:close)
  end

  def fiber(&block)
    fiber = Fiber.new(blocking: false, &block)
    fiber.transfer
    fiber
  end

  def io_wait(io, events, timeout)
    @calls << [:io_wait, events]
    fiber = Fiber.current
    @reading[io] = fiber if events & IO::READABLE != 0
    @writing[io] = fiber if events & IO::WRITABLE != 0
    @timers[fiber] = now + timeout if timeout
    @fiber.transfer
  ensure
    @reading.delete(io)
    @writing.delete(io)
    @timers.delete(fiber)
  end

  def kernel_sleep(duration = nil)
    @calls << [:kernel_sleep, duration]
    block(:sleep, duration)
    true
  end

  def block(blocker, timeout = nil)
    @calls << [:block, blocker.class]
    fiber = Fiber.current
    timeout ? @timers[fiber] = now + timeout : @blocked[fiber] = true
    @fiber.transfer
  ensure
    @timers.delete(fiber)
    @blocked.delete(fiber)
  end

  def unblock(blocker, fiber)
    @lock.synchronize { @ready << fiber }
    @wake[1].write_nonblock(".")
  end

  def fiber_interrupt(target, exception)
    unblock(nil, target)
  end
end

class TestFiberScheduler < ZRuby::TestCase
  # Runs the block on a thread with a scheduler, and waits for its fibers.
  def scheduled scheduler_class = EventLoop
    scheduler = nil
    Thread.new do
      scheduler = scheduler_class.new
      Fiber.set_scheduler(scheduler)
      yield scheduler
    end.join
    scheduler
  end

  def test_schedule_without_a_scheduler
    error = assert_raise(RuntimeError) { Fiber.schedule {} }
    assert_equal "No scheduler is available!", error.message
  end

  def test_the_interface_is_checked
    [:block, :unblock, :kernel_sleep, :io_wait, :fiber_interrupt].each do |name|
      incomplete = Class.new(EventLoop) { undef_method name }.new
      error = assert_raise(ArgumentError) { Fiber.set_scheduler(incomplete) }
      assert_equal "Scheduler must implement ##{name}", error.message
    end
    assert_nil Fiber.scheduler
  end

  def test_a_scheduled_fiber
    seen = []
    scheduler = scheduled do |s|
      seen << [Fiber.scheduler.equal?(s), Fiber.current_scheduler]
      fiber = Fiber.schedule do
        seen << [Fiber.scheduler.equal?(s), Fiber.current_scheduler.equal?(s), Fiber.current.blocking?]
        Fiber.blocking { seen << Fiber.current_scheduler }
      end
      seen << fiber.class
    end
    assert_equal [[true, nil], [true, true, false], nil, Fiber], seen
    assert_equal [:close], scheduler.calls
  end

  def test_fibers_take_turns_while_they_sleep
    order = []
    scheduled do
      Fiber.schedule { order << 1; sleep 0.001 until order.include?(3); order << 4 }
      Fiber.schedule { order << 2; sleep 0.001; order << 3 }
    end
    assert_equal [1, 2, 3, 4], order
  end

  def test_replacing_a_scheduler_closes_it
    order = []
    first = nil
    scheduled do |s|
      first = s
      Fiber.schedule { sleep 0.001; order << :first }
      assert_equal :second, Fiber.set_scheduler(EventLoop.new) && :second
      order << :replaced
      Fiber.schedule { sleep 0.001; order << :second }
    end
    assert_equal [:first, :replaced, :second], order
    assert_equal :close, first.calls.find { |call| call == :close }
  end

  def test_an_error_in_closing_is_the_threads_error
    failing = Class.new(EventLoop) do
      def scheduler_close
        super
        raise IndexError, "closing"
      end
    end
    thread = Thread.new do
      Thread.current.report_on_exception = false
      Fiber.set_scheduler(failing.new)
      :value
    end
    assert_equal "closing", assert_raise(IndexError) { thread.value }.message
  end

  def test_reading_and_writing_wait_in_the_scheduler
    got = nil
    order = []
    scheduler = scheduled do
      reader, writer = IO.pipe
      Fiber.schedule { got = [reader.gets, reader.read(3), reader.read]; order << :read }
      Fiber.schedule do
        order << :write
        writer.write "one\ntw"
        sleep 0.001
        writer << "o" << "x" * 200_000
        writer.close
      end
    end
    assert_equal ["one\n", "two", "x" * 200_000], got
    assert_equal [:write, :read], order
    assert_equal true, scheduler.calls.include?([:io_wait, IO::READABLE])
    assert_equal true, scheduler.calls.include?([:io_wait, IO::WRITABLE])
  end

  def test_wait_methods
    results = []
    scheduled do
      reader, writer = IO.pipe
      Fiber.schedule do
        results << reader.wait_readable(0.001) << writer.wait_writable.equal?(writer)
        results << reader.wait(IO::READABLE, 0.001)
        writer << "x"
        results << reader.wait_readable.equal?(reader) << reader.wait(IO::READABLE, nil)
      end
    end
    assert_equal [nil, true], results[0, 2]
    assert_equal false, results[2] ? true : false
    assert_equal [true, IO::READABLE], results[3, 2]
  end

  # Ruby 4.1 doesn't tell the scheduler, so there this never ends.
  def test_a_timeout_of_the_io
    error = nil
    scheduled do
      reader, writer = IO.pipe
      reader.timeout = 0.001
      Fiber.schedule { reader.read(1) rescue error = $!; writer.close }
    end
    assert_equal IO::TimeoutError, error.class
    assert_equal "Timed out waiting for IO to become readable!", error.message
  end

  def test_sockets
    got = nil
    scheduled do
      server = TCPServer.new("127.0.0.1", 0)
      Fiber.schedule do
        client = server.accept
        client.write client.gets.upcase
        client.close
      end
      Fiber.schedule do
        socket = TCPSocket.new("127.0.0.1", server.addr[1])
        socket.puts "hello"
        got = socket.read
        socket.close
      end
    end
    assert_equal "HELLO\n", got
  end

  def test_closing_an_io_that_a_fiber_waits_for
    error = nil
    scheduled do
      reader, writer = IO.pipe
      Fiber.schedule { reader.read(1) rescue error = $!; writer.close }
      Fiber.schedule { reader.close }
    end
    assert_equal [IOError, "stream closed in another thread"], [error.class, error.message]
  end

  def test_closing_it_from_another_thread
    error = nil
    scheduled do
      reader, writer = IO.pipe
      Fiber.schedule { reader.read(1) rescue error = $!; writer.close }
      Thread.new { reader.close }
    end
    assert_equal [IOError, "stream closed in another thread"], [error.class, error.message]
  end

  def test_a_mutex_between_fibers
    order = []
    scheduled do
      mutex = Mutex.new
      Fiber.schedule { mutex.synchronize { order << 1; sleep 0.001; order << 2 } }
      Fiber.schedule { mutex.synchronize { order << 3 } }
      Fiber.schedule { mutex.synchronize { order << 4 } }
    end
    assert_equal [1, 2, 3, 4], order
  end

  def test_a_mutex_between_a_fiber_and_a_thread
    mutex = Mutex.new
    locked = Queue.new
    order = []
    holder = Thread.new { mutex.synchronize { locked << 1; sleep 0.001 until order.include?(:other); order << :thread } }
    locked.pop
    scheduled do
      Fiber.schedule { mutex.synchronize { order << :fiber } }
      order << :other
    end
    holder.join
    assert_equal [:other, :thread, :fiber], order
  end

  def test_a_condition_variable
    order = []
    scheduled do
      mutex = Mutex.new
      ready = ConditionVariable.new
      2.times { |i| Fiber.schedule { mutex.synchronize { ready.wait(mutex); order << i } } }
      Fiber.schedule do
        mutex.synchronize { order << :signal; ready.signal }
        sleep 0.001 until order.include?(0)
        mutex.synchronize { order << :broadcast; ready.broadcast }
      end
    end
    assert_equal [:signal, 0, :broadcast, 1], order
  end

  def test_queues
    got = []
    scheduled do
      queue = Queue.new
      sized = SizedQueue.new(1)
      Fiber.schedule { got << queue.pop << queue.pop(timeout: 0.001) << queue.pop }
      Fiber.schedule { queue << 1; sleep 0.005; queue.close }
      Fiber.schedule { 3.times { |i| sized << i }; sized.close }
      Fiber.schedule { while (item = sized.pop); got << [item]; end }
    end
    assert_equal [1, nil, nil], got.reject { |item| Array === item }
    assert_equal [[0], [1], [2]], got.select { |item| Array === item }
  end

  def test_a_queue_filled_by_a_thread
    got = nil
    queue = Queue.new
    scheduled do
      Fiber.schedule { got = queue.pop }
      assert_equal 1, queue.num_waiting
      Thread.new { queue << :item }
    end
    assert_equal :item, got
  end

  def test_joining_a_thread
    order = []
    scheduled do
      go = Queue.new
      thread = Thread.new { go.pop }
      Fiber.schedule { order << thread.join(0.001); order << thread.value }
      Fiber.schedule { sleep 0.005; order << :go; go << :value }
    end
    assert_equal [nil, :go, :value], order
  end

  def test_an_error_raised_in_a_blocked_fiber
    order = []
    scheduled do
      mutex = Mutex.new
      waiting = nil
      Fiber.schedule { mutex.synchronize { sleep 0.005 } }
      waiting = Fiber.schedule { mutex.lock rescue order << $!.message }
      Fiber.schedule { mutex.synchronize { order << :locked } }
      Fiber.schedule { waiting.raise "stop" }
    end
    assert_equal ["stop", :locked], order
  end

  def test_waiting_for_a_process
    hooked = Class.new(EventLoop) do
      attr_reader :waited

      def process_wait(pid, flags)
        @waited = [pid, flags]
        Thread.new { Process.wait(pid, flags); $? }.value
      end
    end
    results = []
    scheduler = scheduled(hooked) do
      Fiber.schedule do
        pid = spawn("exit 3")
        results << (Process.wait(pid) == pid) << $?.exitstatus
        results << system("exit 0")
      end
      Fiber.schedule { results << :meanwhile }
    end
    assert_equal [:meanwhile, true, 3, true], results
    assert_equal 0, scheduler.waited[1]
  end

  def test_a_process_wait_that_returns_something_else
    broken = Class.new(EventLoop) do
      def process_wait(pid, flags)
        Fiber.blocking { Process.wait(pid, flags) }
        false
      end
    end
    message = nil
    scheduled(broken) { Fiber.schedule { Process.wait(spawn("exit 0")) rescue message = $!.message } }
    assert_equal "wrong argument type false (expected Process::Status)", message
  end

  def test_the_other_optional_hooks
    hooked = Class.new(EventLoop) do
      def io_select(*args)
        @calls << [:io_select, args.size]
        Thread.new { IO.select(*args) }.value
      end

      def address_resolve(name)
        @calls << [:address_resolve, name]
        name == "nowhere.test" ? [] : ["127.0.0.1", "::1"]
      end

      def io_close(fd)
        @calls << [:io_close, fd.class]
        Fiber.blocking { IO.for_fd(fd).close }
        true
      end
    end
    results = []
    scheduler = scheduled(hooked) do
      Fiber.schedule do
        reader, writer = IO.pipe
        writer << "x"
        results << (IO.select([reader], nil, nil, 1) == [[reader], [], []])
        results << Addrinfo.getaddrinfo("somewhere.test", 80, :INET, :STREAM).map(&:ip_address)
        results << Addrinfo.getaddrinfo("127.0.0.2", 80, :INET, :STREAM).map(&:ip_address)
        results << (Addrinfo.getaddrinfo("nowhere.test", 80) rescue $!.is_a?(SocketError))
        reader.close
        results << reader.closed?
      end
    end
    assert_equal [true, ["127.0.0.1"], ["127.0.0.2"], true, true], results
    assert_equal [[:address_resolve, "somewhere.test"], [:address_resolve, "nowhere.test"]],
      scheduler.calls.select { |name,| name == :address_resolve }
    assert_equal true, scheduler.calls.include?([:io_select, 4])
    assert_equal true, scheduler.calls.include?([:io_close, Integer])
  end

  # The hooks get a buffer that is only good until they return.
  def test_reading_and_writing_through_buffers
    buffered = Class.new(EventLoop) do
      attr_reader :buffers

      def note(name, buffer)
        @calls << name
        (@buffers ||= []) << buffer
      end

      def io_read(io, buffer, offset, length)
        note(:io_read, buffer)
        io.nonblock = true if io.respond_to?(:nonblock=)
        Fiber.blocking { buffer.read(io, offset, length) }
      end

      def io_write(io, buffer, offset, length)
        note(:io_write, buffer)
        Fiber.blocking { buffer.write(io, offset, [length, 5].min) }
      end

      def io_pread(io, buffer, from, offset, length)
        note(:io_pread, buffer)
        Fiber.blocking { buffer.pread(io, from, offset, length) }
      end

      def io_pwrite(io, buffer, from, offset, length)
        note(:io_pwrite, buffer)
        Fiber.blocking { buffer.pwrite(io, from, offset, length) }
      end
    end
    results = []
    scheduler = scheduled(buffered) do
      reader, writer = IO.pipe
      Fiber.schedule { results << reader.gets << reader.read }
      Fiber.schedule do
        writer.write "first line\nand "
        writer.write "the rest"
        writer.close
      end
      Fiber.schedule do
        Tempfile.create("scheduler") do |file|
          file.write "0123456789"
          file.flush
          results << file.pread(3, 2) << file.pwrite("ab", 4)
          file.rewind
          results << file.read
        end
      end
    end
    assert_equal ["234", 2, "0123ab6789"], results.values_at(*results.each_index.select { |i| results[i] == "234" || results[i] == 2 || results[i] == "0123ab6789" })
    assert_equal ["first line\n", "and the rest"], results.grep(/line|rest/)
    assert_equal [:io_pread, :io_pwrite, :io_read, :io_write], scheduler.calls.grep(Symbol).uniq.sort - [:close]
    assert_equal true, scheduler.buffers.all?(&:null?)
  end

  def test_an_errno_from_a_hook
    failing = Class.new(EventLoop) do
      def io_read(*) = -Errno::EBADF::Errno
      def io_write(*) = -Errno::EINVAL::Errno
    end
    errors = []
    scheduled(failing) do
      reader, writer = IO.pipe
      Fiber.schedule { reader.read(1) rescue errors << $!.class }
      Fiber.schedule { writer.syswrite("x") rescue errors << $!.class }
    end
    assert_equal [Errno::EBADF, Errno::EINVAL], errors
  end

  # Ruby 4.1 leaves it to the scheduler what to make of that.
  def test_a_timeout_that_is_not_a_number
    results = []
    scheduled do
      Fiber.schedule { results << Queue.new.pop(timeout: Float::NAN) }
      Fiber.schedule { results << SizedQueue.new(1).push(1).push(2, timeout: Float::NAN) }
    end
    assert_equal [nil, nil], results
  end

  class ThreadWithFinish < Thread
    def finish = raise("not for you")
  end

  def test_joining_a_thread_whose_class_has_a_finish_method
    value = nil
    scheduled do
      thread = ThreadWithFinish.new { sleep 0.001; 5 }
      Fiber.schedule { value = thread.value }
    end
    assert_equal 5, value
  end

  # The thread that ends is the one that calls `unblock`, so the error is its own.
  def test_an_error_when_a_thread_wakes_its_joining_fiber
    failing = Class.new(EventLoop) do
      def unblock(*) = raise("cannot unblock")
      # The fiber stays blocked, so running to the end would take forever.
      def scheduler_close = nil
    end
    ending = nil
    waiting = Queue.new
    stderr, $stderr = $stderr, StringIO.new
    ending = Thread.new { waiting.pop }
    joining = Thread.new do
      Fiber.set_scheduler(failing.new)
      Fiber.schedule { ending.join }
      waiting << 1
      sleep
    end
    error = assert_raise(RuntimeError) { ending.value }
    assert_equal "cannot unblock", error.message
    assert_match(/terminated with exception.*cannot unblock/m, $stderr.string)
    joining.report_on_exception = false
    joining.kill
  ensure
    $stderr = stderr
  end

  def test_an_integer_as_the_host
    with_resolver = Class.new(EventLoop) { def address_resolve(name) = raise("not a name") }
    addresses = nil
    scheduled(with_resolver) do
      Fiber.schedule { addresses = Addrinfo.getaddrinfo(0x7f000001, 80, nil, :STREAM).map(&:ip_address) }
    end
    assert_equal ["127.0.0.1"], addresses
  end

  def test_closing_an_io_whose_hook_fails
    failing = Class.new(EventLoop) { def io_close(fd) = raise("hook") }
    message = closed = nil
    scheduled(failing) do
      Fiber.schedule do
        reader, writer = IO.pipe
        begin
          reader.close
        rescue RuntimeError => e
          message = e.message
        end
        closed = reader.closed?
        writer.close rescue nil
      end
    end
    assert_equal ["hook", true], [message, closed]
  end

  # The pipe is too small for the first flush, which only ends once the last fiber reads.
  def flush_twice first
    reader, writer = IO.pipe
    writer.sync = false
    output = +""
    seen = []
    scheduled do
      first.call do
        writer.write "a" * 200_000
        writer.flush
        seen << :first
      end
      sleep 0.05
      Fiber.schedule do
        writer.write "b"
        writer.flush
        seen << :second
      end
      Fiber.schedule { output << reader.readpartial(4096) while output.size < 200_001 }
    end
    [seen, output == "a" * 200_000 + "b"]
  ensure
    reader.close
    writer.close
  end

  def test_flushing_while_another_fiber_does
    assert_equal [%i[first second], true], flush_twice(Fiber.method(:schedule))
  end

  def test_flushing_while_another_thread_does
    assert_equal [%i[first second], true], flush_twice(Thread.method(:new))
  end

  # Nothing reads, so waiting for the rest to be written would take forever.
  def test_closing_while_another_fiber_flushes
    reader, writer = IO.pipe
    writer.sync = false
    seen = []
    scheduled do
      Fiber.schedule do
        writer.write "a" * 200_000
        writer.flush
      rescue IOError => e
        seen << e.message
      end
      Fiber.schedule do
        writer.close
        seen << writer.closed?
      end
    end
    assert_equal [true, "stream closed in another thread"], seen.sort_by(&:to_s).reverse
  ensure
    reader.close
  end

  def test_a_forked_child_has_no_scheduler
    reader, writer = IO.pipe
    scheduled do
      Fiber.schedule do
        pid = fork do
          writer << [Fiber.scheduler, Fiber.current.blocking?].inspect
          writer.close
          exit!(0)
        end
        Process.wait(pid)
      end
    end
    writer.close
    assert_equal "[nil, true]", reader.read
  end

  # The main program's scheduler runs before its `at_exit` handlers.
  def test_the_main_thread
    Tempfile.create(["scheduler", ".rb"]) do |file|
      source = File.read(__FILE__)[/^class EventLoop.*?^end\n/m]
      file.write "#{source}at_exit { puts :at_exit }\nFiber.set_scheduler(EventLoop.new)\n" \
        "Fiber.schedule { sleep 0.001; puts :fiber }\nputs :main\n"
      file.close
      assert_equal "main\nfiber\nat_exit\n", IO.popen([RbConfig.ruby, file.path], &:read)
    end
  end
end
