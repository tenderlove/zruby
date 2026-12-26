# frozen_string_literal: true

require_relative "../helper"
require "rbconfig"
require "tmpdir"

class TestRubyopt < ZRuby::TestCase
  def run_ruby rubyopt, *args
    out = IO.popen({ "RUBYOPT" => rubyopt }, [RbConfig.ruby, *args], err: [:child, :out], &:read)
    [out, $?.success?]
  end

  def assert_prints expected, rubyopt, *args
    out, ok = run_ruby(rubyopt, *args)
    assert ok, "subprocess failed: #{out.inspect}"
    assert_equal expected, out
  end

  def with_libs
    Dir.mktmpdir("zruby-rubyopt") do |dir|
      File.write(File.join(dir, "env_lib.rb"), "puts :env_lib\n")
      File.write(File.join(dir, "cli_lib.rb"), "puts :cli_lib\n")
      yield dir
    end
  end

  def test_requires_after_the_command_lines
    with_libs do |dir|
      assert_prints "cli_lib\nenv_lib\nmain\n", "-I#{dir} -renv_lib", "-I#{dir}", "-rcli_lib", "-e", "puts :main"
      assert_prints "env_lib\nmain\n", "  -I #{dir}   -r env_lib  ", "-e", "puts :main"
    end
  end

  def test_include_dirs_after_the_command_lines
    assert_prints %(["/cli_dir", "/env_dir"]\n), "-I/env_dir", "-I/cli_dir", "-e", "p $LOAD_PATH.first(2)"
  end

  def test_a_word_without_a_dash_is_switches
    with_libs do |dir|
      assert_prints "env_lib\n", "I#{dir} renv_lib", "-e", ""
    end
  end

  def test_warning_level
    assert_prints "true\n", "-w", "-e", "p $VERBOSE"
    assert_prints "nil\n", "-W0", "-e", "p $VERBOSE"
    assert_prints "false\n", "-W1", "-e", "p $VERBOSE"
    assert_prints "true\n", "-W", "-e", "p $VERBOSE"
    assert_prints "false\n", "-W:no-deprecated", "-e", "p $VERBOSE"
  end

  def test_the_command_lines_warning_level_wins
    assert_prints "true\n", "-W0", "-w", "-e", "p $VERBOSE"
    assert_prints "nil\n", "-w", "-W0", "-e", "p $VERBOSE"
    assert_prints "false\n", "-W2", "-W1", "-e", "p $VERBOSE"
  end

  def test_v_prints_the_banner
    out, ok = run_ruby("-v", "-e", "p $VERBOSE")
    assert ok, out
    assert_match(/\Azruby .*\ntrue\n\z/, out)
  end

  def test_features
    assert_prints "nil\n", "--disable-gems", "-e", "p defined?(Gem)"
    assert_prints "nil\n", "--disable gems", "-e", "p defined?(Gem)"
    assert_prints "nil\n", "--disable=gems", "-e", "p defined?(Gem)"
    assert_prints "false\n", "--enable=frozen-string-literal", "--disable-frozen-string-literal", "-e", "p 'x'.frozen?"
  end

  def test_disable_rubyopt
    assert_prints "ok\n", "-rno_such_lib", "--disable-rubyopt", "-e", "puts :ok"
    assert_prints "ok\n", "-rno_such_lib", "--disable=rubyopt", "-e", "puts :ok"
  end

  def test_ignored_switches
    assert_prints "ok\n", "--yjit -r", "-e", "puts :ok"
    assert_prints "ok\n", "--yjit-call-threshold=1 --jit", "-e", "puts :ok"
  end

  def test_verbose_sets_verbose_without_the_banner
    assert_prints "true\n", "--verbose", "-e", "p $VERBOSE"
  end

  def test_checked_when_only_printing_the_version
    [["-v"], ["--version"], ["run", "-v"]].each do |args|
      out, ok = run_ruby("-e1", *args)
      refute ok, "#{args}: #{out}"
      assert_equal "zruby: invalid switch in RUBYOPT: -e (RuntimeError)\n", out
    end
  end

  def test_invalid_switches
    { "-e1" => "invalid switch in RUBYOPT: -e", "-x" => "invalid switch in RUBYOPT: -x",
      "--version" => "invalid switch in RUBYOPT: --version", "-W3" => "invalid switch in RUBYOPT: -W3",
      "--jitter" => "invalid switch in RUBYOPT: --jitter",
      "-Eutf-8" => "unsupported switch in RUBYOPT: -E" }.each do |rubyopt, message|
      out, ok = run_ruby(rubyopt, "-e", "puts :ran")
      refute ok, "#{rubyopt}: #{out}"
      assert_equal "zruby: #{message} (RuntimeError)\n", out
    end
  end

  def test_w_on_the_command_line
    assert_prints "true\n", "", "-w", "-e", "p $VERBOSE"
  end
end
