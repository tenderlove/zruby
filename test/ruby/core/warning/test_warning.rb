# frozen_string_literal: true

require_relative "../../helper"

class TestWarning < ZRuby::TestCase
  def kw_helper a: 1, b: 2
    [a, b]
  end

  def test_categories_and_strict_mode_checks
    assert_equal %i[deprecated experimental performance strict_unused_block], Warning.categories
    assert_raise(ArgumentError) { Warning[:noop] }
    assert_raise(ArgumentError) { Warning[:noop] = true }
    assert_raise(TypeError) { Warning[42] }
    assert_raise(TypeError) { Warning["deprecated"] }
    assert_raise(TypeError) { Warning[42] = false }
    assert_raise(ArgumentError) { Warning.warn "foo", category: :noop }
    assert_raise(TypeError) { Warning.warn "foo", category: "deprecated" }
  end

  def test_inline_eval_keyword_arguments
    assert_equal [10, 20], eval("kw_helper(a: 10, b: 20)")
    assert_equal [1, 99], eval("kw_helper(b: 99)")
  end

  def test_parser_warning_and_deprecated_gvar
    captured = []
    capturing = true
    raise_on_warn = false
    mod = Module.new do
      define_method :warn do |msg, category: nil|
        if raise_on_warn
          raise "warn failed"
        elsif capturing
          captured << [msg, category]
          :non_nil_from_override
        else
          super msg, category: category
        end
      end
    end
    Warning.singleton_class.prepend mod

    orig_verbose = $VERBOSE
    orig_dep = Warning[:deprecated]
    orig_exp = Warning[:experimental]
    orig_fs = $;
    begin
      $VERBOSE = false
      eval "{ key: :a, key: :b }"
      assert_equal 1, captured.size
      assert captured[0][0].include?("duplicated")
      assert_nil captured[0][1]

      # Duplicate parser warnings on the same line are not deduplicated.
      captured.clear
      eval "{ a: 1, a: 2, a: 3 }"
      assert_equal 2, captured.size

      # Verbose-only parser warnings (e.g. unused local) only fire when $VERBOSE == true.
      captured.clear
      $VERBOSE = false
      eval "def _zruby_warn_unused_test; unused_var = 1; end"
      assert_equal [], captured
      $VERBOSE = true
      eval "def _zruby_warn_unused_test2; unused_var = 1; end"
      assert_equal 1, captured.size

      captured.clear
      $VERBOSE = nil
      eval "{ key: :a, key: :b }"
      assert_equal [], captured

      $VERBOSE = false
      Warning[:deprecated] = false
      $; = ","
      assert_equal [], captured

      Warning[:deprecated] = true
      $; = nil
      assert_equal [], captured

      # Invalid type raises TypeError without emitting deprecation warning.
      assert_raise(TypeError) { $; = 123 }
      assert_equal [], captured

      fs_line = __LINE__ + 1
      $; = ","
      assert_equal 1, captured.size
      assert captured[0][0].include?(":#{fs_line}: warning: non-nil '$;' is deprecated")
      assert_equal :deprecated, captured[0][1]

      captured.clear
      dash_f_line = __LINE__ + 1
      $-F = ","
      assert_equal 1, captured.size
      assert captured[0][0].include?(":#{dash_f_line}: warning: non-nil '$-F' is deprecated")
      assert_equal :deprecated, captured[0][1]

      captured.clear
      alias $zruby_test_fs $;
      alias_fs_line = __LINE__ + 1
      $zruby_test_fs = ";"
      assert_equal 1, captured.size
      assert captured[0][0].include?(":#{alias_fs_line}: warning: non-nil '$zruby_test_fs' is deprecated")
      assert_equal :deprecated, captured[0][1]

      $; = nil
      raise_on_warn = true
      begin
        assert_raise(RuntimeError) { $; = "," }
        assert_nil $;
      ensure
        raise_on_warn = false
      end

      captured.clear
      Warning[:experimental] = true
      assert_nil eval('warn "exp msg", category: :experimental')
      assert_equal 1, captured.size
      assert_equal "exp msg\n", captured[0][0]
      assert_equal :experimental, captured[0][1]

      captured.clear
      assert_nil Kernel.warn("str cat", category: "deprecated")
      assert_equal 1, captured.size
      assert_equal :deprecated, captured[0][1]
    ensure
      capturing = false
      $; = orig_fs
      Warning[:deprecated] = orig_dep
      Warning[:experimental] = orig_exp
      $VERBOSE = orig_verbose
    end
  end
end
