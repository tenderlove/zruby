# frozen_string_literal: true

require_relative "../../helper"
require "rbconfig"

# A child started by `fork { }` ends the way a program does.
class TestProcessForkExit < ZRuby::TestCase
  # What the child wrote, and its status.
  def run_child
    r, w = IO.pipe
    pid = fork do
      r.close
      $stdout = $stderr = w
      w.sync = true
      yield w
    end
    w.close
    out = r.read
    r.close
    Process.wait(pid)
    [out, $?]
  end

  def assert_child(out, status, &block)
    actual, st = run_child(&block)
    assert_equal [out, status], [actual, st.exitstatus]
  end

  def test_handlers_run
    assert_child("body\nsecond\nfirst\n", 0) do |w|
      at_exit { w.puts "first" }
      at_exit { w.puts "second" }
      w.puts "body"
    end
    assert_child("handler\n", 3) do |w|
      at_exit { w.puts "handler" }
      exit 3
    end
  end

  def test_inherited_handlers_run
    out, = run_child do |w|
      at_exit { w.puts "inherited" }
      Process.wait fork { w.puts "body" }
      w.puts "parent"
    end
    assert_equal "body\ninherited\nparent\ninherited\n", out
  end

  def test_the_parents_buffered_output_is_written_once
    code = '$stdout.sync = false; print "a"; Process.wait fork { print "b" }; print "c"'
    assert_equal "abc", IO.popen([RbConfig.ruby, "-e", code], &:read)
  end

  def test_exit_bang_skips_handlers
    assert_child("", 4) do |w|
      at_exit { w.puts "handler" }
      exit! 4
    end
  end

  def test_trap_exit
    assert_child("trap\nhandler\n", 0) do |w|
      at_exit { w.puts "handler" }
      trap(:EXIT) { w.puts "trap" }
    end
  end

  def test_handler_changes_status
    assert_child("", 7) { at_exit { exit 7 } }
    assert_child("", 7) { at_exit { exit 7 }; exit 2 }
  end

  def test_handlers_see_the_error
    assert_child("[SystemExit, 5]\n", 5) do |w|
      at_exit { w.puts [$!.class, $!.status].inspect }
      exit 5
    end
    assert_child("nil\n", 0) { |w| at_exit { w.puts $!.inspect } }
  end

  def test_uncaught_exception
    out, status = run_child do |w|
      at_exit { w.puts "handler #{$!.inspect}" }
      raise ArgumentError, "oops"
    end
    lines = out.lines
    assert_equal "handler #<ArgumentError: oops>\n", lines[0]
    assert lines[1].start_with?("#{__FILE__}:"), out
    assert lines[1].end_with?(": oops (ArgumentError)\n"), out
    assert lines[2].start_with?("\tfrom "), out
    assert_equal 1, status.exitstatus
  end

  def test_handler_raises
    out, status = run_child do |w|
      at_exit { w.puts "last" }
      at_exit { raise "in handler" }
    end
    assert out.include?("in handler (RuntimeError)\n"), out
    assert out.end_with?("last\n"), out
    assert_equal 1, status.exitstatus
  end

  def test_dies_by_signal
    out, status = run_child do |w|
      at_exit { w.puts "handler" }
      raise SignalException, "TERM"
    end
    assert_equal ["handler\n", Signal.list["TERM"]], [out, status.termsig]
  end

  def return_from_block(w)
    fork do
      at_exit { w.puts "handler" }
      return 3
    end
  end

  # Otherwise the child would go on to run the rest of the parent's code.
  def test_jumping_out_of_the_block
    unexpected = "#{$0}: unexpected break, return or throw\n"
    out, = run_child do |w|
      Process.wait(return_from_block(w))
      w.puts $?.exitstatus
    end
    assert_equal "handler\n#{unexpected}1\n", out

    out, = run_child do |w|
      Process.wait(fork { break })
      w.puts $?.exitstatus
    end
    assert_equal "#{unexpected}1\n", out

    out, = run_child do |w|
      pid = nil
      catch(:done) { pid = fork { throw :done } }
      Process.wait(pid)
      w.puts $?.exitstatus
    end
    assert_equal "#{unexpected}1\n", out
  end

  def return_from_handler w
    fork do
      at_exit { w.puts "last" }
      at_exit { return 3 }
      exit 2
    end
  end

  def test_jumping_out_of_a_handler
    unexpected = "#{$0}: unexpected break, return or throw\n"
    out, = run_child do |w|
      Process.wait(return_from_handler(w))
      w.puts $?.exitstatus
    end
    assert_equal "#{unexpected}last\n1\n", out

    [-> { at_exit { throw :done } }, -> { trap(:EXIT) { throw :done } }].each do |install|
      [-> {}, -> { exit 2 }].each do |finish|
        out, = run_child do |w|
          pid = nil
          catch(:done) do
            pid = fork do
              install.call
              finish.call
            end
          end
          Process.wait(pid)
          w.puts $?.exitstatus
        end
        assert_equal "#{unexpected}1\n", out
      end
    end
  end

  def test_next_and_error_being_rescued
    assert_child("", 0) { next 3 }
    out, = run_child do |w|
      raise "outer"
    rescue RuntimeError
      Process.wait(fork { at_exit { w.puts $!.message } })
      w.puts $?.exitstatus
    end
    assert_equal "outer\n0\n", out
  end

  def test_backtrace_includes_the_caller
    out, = run_child do |w|
      raise "x"
    rescue RuntimeError => e
      w.puts e.backtrace.any? { |line| line.end_with?("#test_backtrace_includes_the_caller'") }
    end
    assert_equal "true\n", out
  end

  def test_message_that_is_not_a_string
    { [1, 2] => "[1, 2]", 2**70 => (2**70).to_s, nil => "RuntimeError" }.each do |message, text|
      out, status = run_child { raise RuntimeError.new(message) }
      assert out.lines.first.end_with?(": #{text} (RuntimeError)\n"), out
      assert_equal 1, status.exitstatus
    end
    out, = run_child { raise Class.new(StandardError) { def message = "over" } }
    assert out.include?(": over\n"), out
    out, = run_child { raise Class.new(StandardError) { def message = raise("no") } }
    assert out.include?("#<Class:"), out
  end

  def test_fork_without_a_block_in_a_thread
    out, = run_child do |w|
      child = Thread.new do
        pid = fork
        next pid if pid
        at_exit { w.puts "handler" }
        raise "in thread"
      end.value
      Process.wait(child)
      w.puts $?.exitstatus
    end
    assert out.start_with?("handler\n"), out
    assert out.include?("in thread (RuntimeError)\n"), out
    assert out.end_with?("\n1\n"), out
  end
end
