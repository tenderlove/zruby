# frozen_string_literal: true

require_relative "../../helper"
require "logger"
require "stringio"
require "tmpdir"

class TestLogger < ZRuby::TestCase
  def with_tmpdir
    Dir.mktmpdir("zruby-logger-test") { |dir| yield dir }
  end

  def test_constants_and_severity_coercion
    assert_equal "1.7.0", Logger::VERSION
    assert_equal 0, Logger::DEBUG
    assert_equal 1, Logger::INFO
    assert_equal 2, Logger::WARN
    assert_equal 3, Logger::ERROR
    assert_equal 4, Logger::FATAL
    assert_equal 5, Logger::UNKNOWN
    assert_equal 0, Logger::Severity.coerce(:debug)
    assert_equal 1, Logger::Severity.coerce("INFO")
    assert_equal 2, Logger::Severity.coerce("warn")
    assert_equal 3, Logger::Severity.coerce(:ERROR)
    assert_equal 4, Logger::Severity.coerce(4)
    assert_equal 5, Logger::Severity.coerce(:unknown)
    assert_raise(ArgumentError) { Logger::Severity.coerce :bogus }
  end

  def test_basic_logging_levels_and_predicates
    io = StringIO.new
    logger = Logger.new(io, progname: "App")
    assert_equal Logger::DEBUG, logger.level
    assert_equal Logger::DEBUG, logger.sev_threshold
    assert_predicate logger, :debug?
    assert_predicate logger, :info?
    assert_predicate logger, :warn?
    assert_predicate logger, :error?
    assert_predicate logger, :fatal?

    logger.warn!
    assert_equal Logger::WARN, logger.level
    refute_predicate logger, :debug?
    refute_predicate logger, :info?
    assert_predicate logger, :warn?
    assert_predicate logger, :error?
    assert_predicate logger, :fatal?

    block_ran = false
    logger.debug {
      block_ran = true
      "ignored"
    }
    refute block_ran

    logger.warn "be careful"
    logger.error("Sub") { "broken" }
    logger.fatal "crash"
    logger.unknown "always"

    lines = io.string.lines
    assert_equal 4, lines.size
    assert_match(/\AW, \[.*#\d+\]  WARN -- App: be careful\n\z/, lines[0])
    assert_match(/\AE, \[.*#\d+\] ERROR -- Sub: broken\n\z/, lines[1])
    assert_match(/\AF, \[.*#\d+\] FATAL -- App: crash\n\z/, lines[2])
    assert_match(/\AA, \[.*#\d+\]   ANY -- App: always\n\z/, lines[3])
  end

  def test_level_shorthand_setters_and_with_level
    io = StringIO.new
    logger = Logger.new(io)
    assert_equal Logger::INFO, logger.info!
    assert_equal Logger::ERROR, logger.error!
    assert_equal Logger::FATAL, logger.fatal!
    assert_equal Logger::DEBUG, logger.debug!

    logger.level = :error
    assert_equal Logger::ERROR, logger.level
    result = logger.with_level(:debug) do
      assert_equal Logger::DEBUG, logger.level
      logger.debug "inside"
      :done
    end
    assert_equal :done, result
    assert_equal Logger::ERROR, logger.level
    assert_match(/DEBUG -- : inside/, io.string)
  end

  def test_formatter_exception_and_custom_formatter
    io = StringIO.new
    logger = Logger.new(io)
    err = RuntimeError.new("boom")
    err.set_backtrace(["a.rb:1", "b.rb:2"])
    logger.error err
    logger.info({k: 1})

    out = io.string
    assert_match(/boom \(RuntimeError\)\na\.rb:1\nb\.rb:2\n/, out)
    assert_match(/INFO -- : \{k: 1\}\n/, out)

    io2 = StringIO.new
    logger2 = Logger.new(io2, formatter: proc { |sev, _time, prog, msg| "#{sev}|#{prog}|#{msg}\n" })
    logger2.progname = "P"
    logger2.info "hi"
    assert_equal "INFO|P|hi\n", io2.string
  end

  def test_null_and_nil_logdev_and_shovel
    logger = Logger.new(nil)
    assert_equal true, logger.info("ignored")
    assert_nil logger << "raw"
    assert_nil logger.close

    null_logger = Logger.new(File::NULL)
    assert_equal true, null_logger.error("ignored")
    assert_nil null_logger << "raw"

    io = StringIO.new
    raw_logger = Logger.new(io)
    assert_equal 5, (raw_logger << "hello")
    assert_equal "hello", io.string
  end

  def test_file_rotation_skip_header_and_reopen
    with_tmpdir do |dir|
      path = File.join(dir, "app.log")
      logger = Logger.new(path, 3, 20, skip_header: true)
      logger.info "first line of text"
      logger.info "second line triggers shift"
      logger.info "third line shifts again"
      logger.close

      assert File.exist?(path)
      assert File.exist?("#{path}.0")
      assert File.exist?("#{path}.1")
      refute File.read("#{path}.1").start_with?("# Logfile created")

      # Reopen after close
      logger.reopen
      logger.info "after reopen"
      logger.close
      assert_match(/after reopen/, File.read(path))
    end
  end

  def test_reraise_write_errors
    bad_dev = Class.new do
      def write(_) = raise IOError, "disk full"
      def close = nil
    end.new

    logger = Logger.new(bad_dev, reraise_write_errors: [IOError])
    err = assert_raise(IOError) { logger.info "msg" }
    assert_equal "disk full", err.message
  end

  def test_period_helpers
    t = Time.mktime(2026, 3, 15, 14, 30, 0)
    assert_equal Time.mktime(2026, 3, 16, 0, 0, 0), Logger::Period.next_rotate_time(t, "daily")
    assert_equal Time.mktime(2026, 3, 22, 0, 0, 0), Logger::Period.next_rotate_time(t, :weekly)
    assert_equal Time.mktime(2026, 4, 1, 0, 0, 0), Logger::Period.next_rotate_time(t, "monthly")
    assert_equal t, Logger::Period.next_rotate_time(t, :now)
    assert_equal Time.mktime(2026, 3, 14, 23, 59, 59), Logger::Period.previous_period_end(t, "daily")
    assert_raise(ArgumentError) { Logger::Period.next_rotate_time t, "hourly" }
  end

  def test_file_flock_chmod_and_chown
    with_tmpdir do |dir|
      path = File.join(dir, "lock.txt")
      File.write path, "data"
      File.open path, "r+" do |f1|
        assert_equal 0, f1.flock(File::LOCK_EX)
        File.open path, "r+" do |f2|
          assert_equal false, f2.flock(File::LOCK_EX | File::LOCK_NB)
        end
        assert_equal 0, f1.flock(File::LOCK_UN)
        File.open path, "r+" do |f2|
          assert_equal 0, f2.flock(File::LOCK_SH | File::LOCK_NB)
          assert_equal 0, f2.flock(File::LOCK_UN)
        end

        assert_equal 0, f1.chmod(0o640)
        assert_equal 0o640, File.stat(path).mode & 0o777
        assert_equal 0, f1.chown(nil, nil)

        # Unsigned u32 UID >= 2^31 (e.g. macOS nobody) is passed through to fchown(2)
        if Process.euid != 0
          assert_raise(Errno::EPERM) { f1.chown 4_294_967_294, nil }
        end

        # #to_int coercion and flush-before-LOCK_UN
        op_obj = Object.new
        def op_obj.to_int = File::LOCK_EX
        assert_equal 0, f1.flock(op_obj)
        f1.sync = false
        f1.write "flushed"
        assert_equal 0, f1.flock(File::LOCK_UN)
        assert_equal "flushed", File.read(path)
      end

      # Closed stream errors
      closed = File.open(path, "r")
      closed.close
      assert_raise(IOError) { closed.flock File::LOCK_EX }
      assert_raise(IOError) { closed.chmod 0o644 }
      assert_raise(IOError) { closed.chown nil, nil }

      # File.rename happy path, #to_path, NUL byte, and ENOENT message
      dst = File.join(dir, "renamed.txt")
      path_obj = Object.new
      path_obj.define_singleton_method(:to_path) { path }
      assert_equal 0, File.rename(path_obj, dst)
      refute File.exist?(path)
      assert_equal "flushed", File.read(dst)

      assert_raise(ArgumentError) { File.rename "a\0b", dst }
      err = assert_raise(Errno::ENOENT) { File.rename File.join(dir, "missing"), dst }
      assert_match(/missing.*renamed\.txt/, err.message)

      # File.identical? uses fstat on open IO (detects post-rename inode change)
      f = File.open(dst, "r")
      begin
        assert File.identical?(dst, f)
        moved = File.join(dir, "moved.txt")
        File.rename dst, moved
        File.write dst, "new file"
        refute File.identical?(dst, f)
        assert File.identical?(moved, f)
      ensure
        f.close
      end
    end
  end

  def test_with_level_nested_exception_fiber_and_level_assignment
    io = StringIO.new
    logger = Logger.new(io, level: :error)

    # Nested with_level and exception unwinding restore properly
    assert_raise RuntimeError do
      logger.with_level :warn do
        assert_equal Logger::WARN, logger.level
        logger.with_level :debug do
          assert_equal Logger::DEBUG, logger.level
          raise "oops"
        end
      end
    end
    assert_equal Logger::ERROR, logger.level

    # Changing level= after with_level takes effect (no stale override)
    logger.level = :info
    assert_equal Logger::INFO, logger.level

    # Fiber isolation
    other = Fiber.new do
      logger.with_level :debug do
        Fiber.yield logger.level
      end
      logger.level
    end
    assert_equal Logger::DEBUG, other.resume
    assert_equal Logger::INFO, logger.level
    assert_equal Logger::INFO, other.resume
  end

  def test_subclasses_add_override_and_uninitialized_super
    # Subclass overriding #add to return non-bool must not fail strict checks
    sub_add = Class.new(Logger) do
      def add _severity, _message = nil, _progname = nil
        nil
      end
    end.new(nil)
    assert_nil sub_add.debug("hi")
    assert_nil sub_add.info("hi")
    assert_nil sub_add.warn("hi")
    assert_nil sub_add.error("hi")
    assert_nil sub_add.fatal("hi")
    assert_nil sub_add.unknown("hi")

    # Subclass skipping super in initialize warns and returns nil for #level
    sub_no_super = Class.new(Logger) do
      def initialize
        @level = nil
      end
    end.new
    saved_err = $stderr
    buf = StringIO.new
    begin
      $stderr = buf
      assert_nil sub_no_super.level
    ensure
      $stderr = saved_err
    end
    assert_match(/Logger not initialized properly/, buf.string)
  end

  def test_formatter_nil_backtrace_datetime_format_and_default_header
    io = StringIO.new
    logger = Logger.new(io)
    assert_nil logger.datetime_format
    logger.datetime_format = "%Y"
    assert_equal "%Y", logger.datetime_format

    err = StandardError.new("no trace")
    logger.log nil, err
    assert_match(/\AA, \[\d{4} #\d+\]   ANY -- : no trace \(StandardError\)\n\n\z/, io.string)

    logger.sev_threshold = :fatal
    assert_equal Logger::FATAL, logger.level

    # Default log header (skip_header: false) and periodic rotation (:everytime)
    with_tmpdir do |dir|
      path = File.join(dir, "period.log")
      plog = Logger.new(path, "everytime", shift_period_suffix: "%Y%m%d")
      plog.info "first"
      plog.info "second"
      plog.close
      assert_match(/\A# Logfile created on /, File.read(path))
      rotated = Dir.children(dir).select { |n| n.start_with? "period.log." }
      refute rotated.empty?
    end
  end

  def test_subclass_custom_non_integer_level
    silent_cls = Class.new(Logger) do
      def initialize io
        super
        @level = Float::INFINITY
      end
    end
    io = StringIO.new
    logger = silent_cls.new(io)
    assert_equal Float::INFINITY, logger.level
    assert_equal true, logger.fatal("silenced")
    assert_equal "", io.string
  end
end
