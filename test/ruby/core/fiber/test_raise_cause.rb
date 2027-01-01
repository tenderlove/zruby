require_relative "../../helper"

# ruby/spec covers the basics.
class TestRaiseCause < ZRuby::TestCase
  CAUSE = StandardError.new("cause")

  class Options < StandardError
    def initialize(options) = super(options.inspect)
  end

  # Something to call `raise` on that returns the exception it got.
  def in_fiber
    fiber = Fiber.new do
      Fiber.yield
    rescue StandardError => e
      e
    end
    fiber.resume
    yield fiber
  end

  def in_thread
    ready = Queue.new
    thread = Thread.new do
      ready << true
      sleep
    rescue StandardError => e
      e
    end
    ready.pop
    Thread.pass until thread.stop?
    yield thread
    thread.value
  ensure
    thread.kill
  end

  def both
    %i[in_fiber in_thread].each { |where| yield method(where) }
  end

  def with_cause
    raise "error", cause: RuntimeError.new("old")
  rescue => e
    e
  end

  def test_cause
    both do |where|
      error = where.call { |target| target.raise(ArgumentError, "message", ["a:1"], cause: CAUSE) }
      assert_equal [ArgumentError, "message", ["a:1"]], [error.class, error.message, error.backtrace]
      assert_same CAUSE, error.cause
    end
  end

  def test_defaults_to_the_callers_exception
    both do |where|
      raise "outer"
    rescue => outer
      assert_same outer, where.call { |target| target.raise("message") }.cause
      assert_nil where.call { |target| target.raise("message", cause: nil) }.cause
      assert_nil where.call { |target| target.raise(outer) }.cause
    end
  end

  def test_replaces_an_existing_cause
    both do |where|
      assert_same CAUSE, where.call { |target| target.raise(with_cause, cause: CAUSE) }.cause
      assert_nil where.call { |target| target.raise(with_cause, cause: nil) }.cause
      assert_nil where.call { |target| target.raise(with_cause) }.cause
    end
  end

  def test_copies_a_frozen_exception
    frozen = StandardError.new("frozen").freeze
    both do |where|
      error = where.call { |target| target.raise(frozen, cause: CAUSE) }
      assert_equal "frozen", error.message
      assert_same CAUSE, error.cause
      assert_nil frozen.cause
    end
  end

  # As with Kernel#raise, the backtrace is set on the exception itself, before the copy.
  def test_backtrace_for_a_frozen_exception
    frozen = StandardError.new("frozen").freeze
    in_fiber do |fiber|
      assert_raise(FrozenError) { fiber.raise(frozen, frozen, ["a:1"]) }
    end
  end

  # CRuby makes the two cause each other here.
  def test_never_makes_a_cycle
    raise "first"
  rescue => first
    begin
      raise "second"
    rescue
      assert_nil in_fiber { |fiber| fiber.raise(first) }.cause
      error = assert_raise(ArgumentError) { in_fiber { |fiber| fiber.raise(first, cause: $!) } }
      assert_equal "circular causes", error.message
    end
  end

  def test_other_keywords_go_to_the_exception
    both do |where|
      error = where.call { |target| target.raise(Options, a: 1, cause: CAUSE) }
      assert_equal "{a: 1}", error.message
      assert_same CAUSE, error.cause
    end
  end

  def test_bad_arguments
    in_fiber do |fiber|
      assert_raise(TypeError) { fiber.raise("message", cause: 1) }
      assert_raise(ArgumentError) { fiber.raise(cause: CAUSE) }
    end
  end

  def test_dead_thread_ignores_everything
    thread = Thread.new {}
    thread.join
    assert_nil thread.raise("message", cause: 1)
  end
end
