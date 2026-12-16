# frozen_string_literal: true

require_relative "../../helper"
require "tmpdir"

class TestARGF < ZRuby::TestCase
  def with_temp_files contents
    Dir.mktmpdir "zruby-argf" do |dir|
      paths = contents.each_with_index.map do |body, i|
        path = File.join(dir, "f#{i}.txt")
        File.write path, body
        path
      end
      yield paths, dir
    end
  end

  def with_argf paths
    argf = ARGF.class.new(*paths)
    yield argf
  ensure
    argf.close if argf && !argf.closed?
  end

  def test_class_identity_and_aliases
    assert_kind_of Enumerable, ARGF
    assert_instance_of ARGF.class, ARGF
    assert_same ARGF, $<
    assert_same ARGV, ARGF.argv
    assert_equal "ARGF", ARGF.to_s
    assert_equal "ARGF", ARGF.inspect
    assert_equal "ARGF.class", ARGF.class.to_s
    assert_equal "ARGF.class", ARGF.class.inspect
    assert_equal ARGF.method(:to_s), ARGF.method(:inspect)
    assert_equal ARGF.method(:filename), ARGF.method(:path)
    assert_equal ARGF.method(:eof?), ARGF.method(:eof)
    assert_equal ARGF.method(:pos), ARGF.method(:tell)
    assert_equal ARGF.method(:readlines), ARGF.method(:to_a)
    assert_equal ARGF.method(:fileno), ARGF.method(:to_i)
    assert_equal ARGF.method(:each_line), ARGF.method(:each)
  end

  def test_gets_readline_readlines_and_lineno
    with_temp_files ["a1\na2\n", "b1\nb2\n"] do |paths, _dir|
      with_argf paths do |a|
        assert_equal "a1\n", a.gets
        assert_equal "a1\n", $_
        assert_equal 1, a.lineno
        assert_equal 1, $.
        assert_equal paths[0], a.filename
        assert_equal "a2\n", a.readline
        assert_equal 2, a.lineno
        assert_equal "b1\n", a.gets
        assert_equal 3, a.lineno
        assert_equal paths[1], a.filename
        assert_equal "b2\n", a.gets
        assert_equal 4, a.lineno
        assert_nil a.gets
        assert_nil $_
        assert_raise(EOFError) { a.readline }
        assert_equal [], a.readlines
      end

      # lineno= before first read is preserved (not reset to 0)
      with_argf paths do |a|
        a.lineno = 10
        assert_equal "a1\n", a.gets
        assert_equal 11, a.lineno
      end

      # Pathname / #to_path objects work in ARGV
      path_obj = Object.new
      p0 = paths[0]
      path_obj.define_singleton_method(:to_path) { p0 }
      with_argf [path_obj] do |a|
        assert_equal "a1\n", a.gets
      end

      with_argf paths do |a|
        assert_equal ["a1\n", "a2\n", "b1\n", "b2\n"], a.readlines
      end
    end
  end

  def test_read_readpartial_read_nonblock
    with_temp_files ["hello", "world!"] do |paths, _dir|
      with_argf paths do |a|
        r0 = a.read(0)
        assert_equal "", r0
        assert_equal Encoding::BINARY, r0.encoding
        rp0 = a.readpartial(0)
        assert_equal "", rp0
        assert_equal Encoding::BINARY, rp0.encoding
        rnb0 = a.read_nonblock(0)
        assert_equal "", rnb0
        assert_equal Encoding::BINARY, rnb0.encoding
        assert_equal "hel", a.read(3)
        assert_equal "lowor", a.read(5)
        assert_equal "ld!", a.read
        assert_nil a.read(0)
        assert_nil a.read(4)
        assert_nil a.read
        assert_raise(EOFError) { a.readpartial 0 }
        assert_raise(EOFError) { a.read_nonblock 0 }
        buf = +"stale"
        assert_same buf, a.read(4, buf)
        assert_equal "", buf
      end

      with_argf paths do |a|
        assert_equal "hello", a.readpartial(20)
        assert_equal "", a.readpartial(20)
        assert_equal "world!", a.readpartial(20)
        buf = +"clear_me"
        assert_raise(EOFError) { a.readpartial 4, buf }
        assert_equal "", buf
      end

      with_argf paths do |a|
        assert_equal "hello", a.read_nonblock(20)
        assert_equal "", a.read_nonblock(20)
        assert_equal "world!", a.read_nonblock(20)
        assert_nil a.read_nonblock(4, nil, exception: false)
        assert_raise(EOFError) { a.read_nonblock 4 }
        assert_raise(ArgumentError) { a.read_nonblock 4, exception: nil }
      end
    end
  end

  def test_iterators_and_char_byte_reads
    with_temp_files ["ab", "é!"] do |paths, _dir|
      with_argf paths do |a|
        assert_equal "a", a.getc
        assert_equal "b", a.readchar
        assert_equal "é", a.getc
        assert_equal "!", a.readchar
        assert_nil a.getc
        assert_raise(EOFError) { a.readchar }
      end

      with_argf paths do |a|
        assert_equal [97, 98, 195, 169, 33], a.each_byte.to_a
      end

      with_argf paths do |a|
        assert_equal ["a", "b", "é", "!"], a.each_char.to_a
      end

      with_argf paths do |a|
        assert_equal [97, 98, 233, 33], a.each_codepoint.to_a
      end
    end
  end

  def test_pos_seek_rewind_skip_close_and_binmode
    with_temp_files ["line1\nline2\n", "line3\nline4\n"] do |paths, _dir|
      with_argf paths do |a|
        assert_equal "line1\n", a.gets
        assert_equal 6, a.pos
        a.rewind
        assert_equal 0, a.pos
        assert_equal 0, a.lineno
        assert_equal "line1\n", a.gets
        a.skip
        a.skip # idempotent
        assert_equal "line3\n", a.gets
        a.seek 0, IO::SEEK_SET
        assert_equal "line3\n", a.gets
        assert_kind_of Integer, a.fileno
        a.close
        assert a.closed?
        assert_raise(ArgumentError) { a.fileno }
        assert_raise(ArgumentError) { a.pos }
        assert_raise(ArgumentError) { a.rewind }
      end

      # skip before first read is a no-op
      with_argf paths do |a|
        a.skip
        assert_equal "line1\n", a.gets
      end

      # binmode persists across files and survives set_encoding
      with_argf paths do |a|
        assert_same a, a.binmode
        assert a.binmode?
        assert_equal Encoding::BINARY, a.gets.encoding
        a.skip
        assert_equal Encoding::BINARY, a.read.encoding
      end

      # Pre-open set_encoding validates arity and updates external/internal encoding
      with_argf paths do |a|
        assert_raise(ArgumentError) { a.set_encoding }
        assert_raise(TypeError) { a.set_encoding nil, Encoding::UTF_8 }
        a.binmode
        a.set_encoding Encoding::US_ASCII
        assert a.binmode?
        assert_equal Encoding::US_ASCII, a.external_encoding
        assert_nil a.internal_encoding
        a.set_encoding "utf-8:utf-8"
        assert_equal Encoding::UTF_8, a.external_encoding
        assert_nil a.internal_encoding
      end

      # Multi-file close/skip transitions for closed? and eof?
      with_argf paths do |a|
        assert_equal "line1\n", a.gets
        a.close
        assert_equal false, a.closed?
        assert_equal false, a.eof?
        assert_equal "line3\n", a.gets
      end
    end
  end

  def test_inplace_edit_with_and_without_backup
    orig_stdout = $stdout
    begin
      with_temp_files ["a1\na2\n", "b1\nb2\n"] do |paths, _dir|
        with_argf paths do |a|
          a.inplace_mode = ".bak"
          assert_equal ".bak", a.inplace_mode
          assert_nil $-i
          while a.gets
            a.puts "replaced"
          end
          a.inplace_mode = false
          assert_nil a.inplace_mode
        end
        assert_equal "replaced\nreplaced\n", File.read(paths[0])
        assert_equal "replaced\nreplaced\n", File.read(paths[1])
        assert_equal "a1\na2\n", File.read("#{paths[0]}.bak")
        assert_equal "b1\nb2\n", File.read("#{paths[1]}.bak")
      end

      # Closing mid-stream never leaves $stdout pointing at a closed stream
      with_temp_files ["x1\n", "y1\n"] do |paths, _dir|
        with_argf paths do |a|
          a.inplace_mode = ""
          assert_equal "x1\n", a.gets
          a.close
          refute $stdout.closed?
        end
      end

      with_temp_files ["c1\n"] do |paths, _dir|
        with_argf paths do |a|
          a.inplace_mode = ""
          while a.gets
            a.puts "in_place"
          end
        end
        assert_equal "in_place\n", File.read(paths[0])
      end
    ensure
      $stdout = orig_stdout
    end
  end

  def test_file_rename
    with_temp_files ["payload"] do |paths, dir|
      dst = File.join(dir, "renamed.txt")
      assert_equal 0, File.rename(paths[0], dst)
      refute File.exist?(paths[0])
      assert_equal "payload", File.read(dst)
      assert_raise(Errno::ENOENT) { File.rename File.join(dir, "missing"), dst }
    end
  end
end
