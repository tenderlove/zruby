# frozen_string_literal: true

require_relative "../../helper"
require "expect"

class TestExpect < ZRuby::TestCase
  class MyString < String; end
  class MyRegexp < Regexp; end

  class SubclassWithLoopAndEof < IO
    attr_accessor :force_eof

    def loop
      raise "IO#expect should not call self.loop"
    end

    def eof?
      return true if @force_eof
      super
    end
  end

  def with_pipe
    r, w = IO.pipe
    yield r, w
  ensure
    r.close if r && !r.closed?
    w.close if w && !w.closed?
  end

  def capture_stdout
    with_pipe do |cap_r, cap_w|
      saved = STDOUT.dup
      begin
        STDOUT.reopen cap_w
        cap_w.close
        yield
      ensure
        STDOUT.reopen saved
        saved.close
      end
      cap_r.read
    end
  end

  def test_defaults_and_signature
    assert_equal false, $expect_verbose
    m = IO.instance_method(:expect)
    assert_equal(-2, m.arity)
    assert_equal [[:req, :pat], [:opt, :timeout]], m.parameters
  end

  def test_string_match_and_remaining_data
    with_pipe do |r, w|
      w << "hello prompt> world"
      assert_equal ["hello prompt>"], r.expect("prompt>")
      assert_equal " world", r.read_nonblock(100)
    end
  end

  def test_string_metacharacters_are_escaped
    with_pipe do |r, w|
      w << "a(b).c"
      assert_nil r.expect("a.b", 0.02)
      assert_equal ["a(b)."], r.expect("(b).")
      assert_equal ["c"], r.expect("c")
    end

    with_pipe do |r, w|
      w << "a(b).c"
      assert_equal ["a(b)."], r.expect("(b).")
      assert_equal "c", r.read_nonblock(100)
    end
  end

  def test_regexp_captures_and_subclasses
    with_pipe do |r, w|
      w << "hello prompt> key=42;fooAB"
      assert_equal ["hello prompt>", "pro", ">"], r.expect(/(pro)mpt(>)/)
      assert_equal [" key=42;", "key", "42", nil], r.expect(/(?<k>\w+)=(?<v>\d+)(?<bang>!)?;/i)
      assert_equal ["foo", "foo", nil], r.expect(/(foo)(bar)?/)
      assert_equal ["A"], r.expect(MyString.new("A"))
      assert_equal ["B"], r.expect(MyRegexp.new("B"))
    end
  end

  def test_block_form_and_break
    with_pipe do |r, w|
      w << "prompt> rest"
      seen = :unset
      ret = r.expect("prompt>") { |res|
        seen = res
        :ignored
      }
      assert_equal ["prompt>"], seen
      assert_nil ret
      assert_equal " rest", r.read_nonblock(100)
    end

    with_pipe do |r, w|
      w << "abc"
      ret = r.expect("b") { break :broke }
      assert_equal :broke, ret
    end

    with_pipe do |r, w|
      w << "pro"
      w.close
      seen = :unset
      ret = r.expect("prompt") { |res|
        seen = res
        :ignored
      }
      assert_nil seen
      assert_nil ret
      assert_equal ["pro"], r.expect("pro")
    end

    with_pipe do |r, w|
      seen = :unset
      ret = r.expect("prompt", 0.02) { |res|
        seen = res
        :ignored
      }
      assert_nil seen
      assert_nil ret
    end
  end

  def test_unused_buf_replay_and_boundaries
    with_pipe do |r, w|
      w << "pro"
      assert_nil r.expect("prompt>", 0.02)
      w << "mpt> tail"
      assert_equal ["prompt>"], r.expect("prompt>")
      assert_equal " tail", r.read_nonblock(100)
    end

    with_pipe do |r, w|
      w << "abcdef"
      assert_nil r.expect("xyz", 0.02)
      assert_equal ["abcd"], r.expect("cd")
      assert_equal ["ef"], r.expect("ef")
    end

    with_pipe do |r, w|
      w << "abc"
      r.instance_variable_set :@unusedBuf, false
      assert_equal ["abc"], r.expect("abc")
    end
  end

  def test_closed_io_and_unused_buf
    with_pipe do |r, w|
      w << "abc"
      assert_nil r.expect("xyz", 0.02)
      r.close
      assert_equal ["abc"], r.expect("abc")
      assert_raise(IOError) { r.expect "a" }
    end
  end

  def test_utf8_binary_nul_and_ungetc
    with_pipe do |r, w|
      w << "héllo> rest"
      assert_nil r.expect("xyz", 0.02)
      assert_equal ["héllo>"], r.expect("héllo>")
    end

    with_pipe do |r, w|
      r.binmode
      w.binmode
      w << "\xFF\xFE>".b
      assert_nil r.expect("xyz", 0.02)
      res = r.expect("\xFE>".b)
      assert_equal ["\xFF\xFE>".b], res
      assert_equal Encoding::BINARY, res[0].encoding
    end

    with_pipe do |r, w|
      w << "a\x00b"
      assert_equal ["a\x00b"], r.expect("a\x00b")
    end

    with_pipe do |r, w|
      w << "a"
      c = r.getc
      r.ungetc c
      assert_equal ["a"], r.expect("a")
    end
  end

  def test_invalid_pattern_and_timeouts
    to_str_obj = Object.new
    def to_str_obj.to_str = "a"

    with_pipe do |r, _w|
      r.close
      [123, :abc, nil, Object.new, to_str_obj].each do |bad|
        err = assert_raise(TypeError) { r.expect bad }
        assert_equal "unsupported pattern class: #{bad.class}", err.message
      end
    end

    with_pipe do |r, w|
      w << "ok!?"
      assert_equal ["o"], r.expect("o", 0)
      assert_equal ["k"], r.expect("k", Float::INFINITY)
      assert_equal ["!"], r.expect("!", Rational(1, 2))
      assert_equal ["?"], r.expect("?", nil)
      assert_raise(ArgumentError) { r.expect "x", -1 }
      assert_raise(TypeError) { r.expect "x", "1" }
    end
  end

  def test_empty_pattern_and_frozen_io
    with_pipe do |r, w|
      w << "abc"
      assert_equal ["a"], r.expect("")
      assert_equal ["b"], r.expect(//)
      assert_equal "c", r.read_nonblock(100)
    end

    with_pipe do |r, w|
      w.close
      assert_nil r.expect("")
      assert_nil r.expect(//)
    end

    with_pipe do |r, w|
      w << "abc"
      r.freeze
      assert_raise(FrozenError) { r.expect "abc" }
    end
  end

  def test_expect_verbose
    with_pipe do |r, w|
      with_pipe do |sink_r, sink_w|
        w << "hi!"
        out = capture_stdout do
          old_stdout = $stdout
          begin
            $stdout = sink_w
            $expect_verbose = 1
            assert_equal ["hi!"], r.expect("!")
          ensure
            $expect_verbose = false
            $stdout = old_stdout
          end
        end
        sink_w.close
        assert_equal "", sink_r.read
        assert_equal "hi!", out
      end
    end

    # Encoding::CompatibilityError on buf << c must raise before printing c to STDOUT
    with_pipe do |r, w|
      w << "é"
      assert_nil r.expect("xyz", 0.02)
      r.binmode
      w.binmode
      w << "\xFF".b
      out = capture_stdout do
        begin
          $expect_verbose = true
          assert_raise(Encoding::CompatibilityError) { r.expect "xyz" }
        ensure
          $expect_verbose = false
        end
      end
      assert_equal "é".b, out.b
    end
  end

  def test_io_subclass_with_loop_and_eof
    with_pipe do |r, w|
      sub = SubclassWithLoopAndEof.for_fd(r.fileno, autoclose: false)
      begin
        w << "ab"
        assert_equal ["ab"], sub.expect("b")

        w << "cd"
        sub.force_eof = true
        assert_nil sub.expect("c")
        sub.force_eof = false
        assert_equal ["c"], sub.expect("c")
      ensure
        sub.close unless sub.closed?
      end
    end
  end
end
