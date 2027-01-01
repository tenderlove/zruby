# frozen_string_literal: true

require_relative "../../helper"

# Each test runs its own process, since loading did_you_mean can't be undone.
class TestDidYouMean < ZRuby::TestCase
  def run_ruby code, *flags, env: {}
    IO.popen([env, RbConfig.ruby, *flags, "-e", code], err: [:child, :out], &:read)
  end

  def test_loads_on_the_first_error_display
    out = run_ruby(<<~RUBY)
      loaded = -> { $LOADED_FEATURES.any? { |f| f.end_with?("/did_you_mean.rb") } }
      error = begin; "x".starts_with?("y"); rescue => e; e; end
      error.message
      p loaded.call
      begin
        raise "outer"
      rescue
        puts error.detailed_message(highlight: false)
        p $!.message, loaded.call
      end
      puts error.detailed_message(highlight: false, did_you_mean: false)
    RUBY
    plain = "undefined method 'starts_with?' for an instance of String (NoMethodError)\n"
    assert_equal "false\n#{plain}Did you mean?  start_with?\n\"outer\"\ntrue\n#{plain}", out
  end

  def test_first_display_passes_the_same_options
    out = run_ruby(<<~RUBY)
      error = begin; OBject; rescue NameError => e; e; end
      p error.detailed_message == error.detailed_message
    RUBY
    assert_equal "true\n", out
  end

  def test_first_display_keeps_an_overridden_detailed_message
    out = run_ruby(<<~RUBY)
      class Own < NameError
        def detailed_message(**) = "own: " + super
      end
      puts Own.new("x").detailed_message(highlight: false)
    RUBY
    assert_equal "own: x (Own)\n", out
  end

  def test_uncaught_errors_have_suggestions
    message = "-e:1:in '<main>': uninitialized constant OBject (NameError)\n"
    assert_equal "#{message}Did you mean?  Object\n", run_ruby("OBject")
    assert_equal "#{message}Did you mean?  Object\n", run_ruby("OBject", env: {"BUNDLER_SETUP" => "set"})
    assert_equal message, run_ruby("OBject", "--disable-did_you_mean")
    assert_equal message, run_ruby("OBject", "--disable-gems")
  end

  def test_thread_reports_have_suggestions
    out = run_ruby("Thread.new { OBject }.join rescue nil")
    assert out.end_with?("uninitialized constant OBject (NameError)\nDid you mean?  Object\n"), out
  end

  def test_works_in_a_ractor
    out = run_ruby(<<~RUBY, "-W0")
      puts Ractor.new {
        begin
          OBject
        rescue NameError => e
          e.detailed_message(highlight: false)
        end
      }.value
    RUBY
    assert_equal "uninitialized constant OBject (NameError)\nDid you mean?  Object\n", out
  end

  def test_uncaught_multiline_message_has_the_class_on_the_first_line
    assert_equal "-e:1:in '<main>': a (RuntimeError)\nb\n", run_ruby('raise "a\nb"')
  end
end
