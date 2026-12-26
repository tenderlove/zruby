require_relative "../helper"
require "coverage"
require "tempfile"

class TestCoverage < ZRuby::TestCase
  def setup
    @file = Tempfile.create(["coverage", ".rb"])
    @file.close
    @path = File.realpath(@file.path)
  end

  def teardown
    Coverage.result(stop: true, clear: true) unless Coverage.state == :idle
    File.unlink(@path)
  end

  def run_source(source)
    File.write(@path, source)
    load @path
  end

  def lines(source, **options)
    Coverage.start(lines: true, **options)
    run_source(source)
    Coverage.result.fetch(@path).fetch(:lines)
  end

  # A literal in a predicate warns.
  def silently
    verbose, $VERBOSE = $VERBOSE, nil
    yield
  ensure
    $VERBOSE = verbose
  end

  # What branches in `source`, without the ids: each is numbered before its arms, in the
  # order they are listed.
  def branches(source, **options)
    Coverage.start(branches: true, **options)
    run_source(source)
    without_ids(Coverage.result.fetch(@path).fetch(:branches))
  end

  def without_ids(result)
    ids = result.flat_map { |key, arms| [key, *arms.keys] }.map { |key| key[1] }
    assert_equal [*0...ids.size], ids
    place = ->(key) { [key[0], *key[2..]] }
    result.to_h { |key, arms| [place[key], arms.transform_keys(&place)] }
  end

  def test_counts_each_time_a_line_runs
    assert_equal [1, 1, 3, nil, 1, 0, nil, 1], lines(<<~RUBY)
      i = 0
      while i < 3
        i += 1
      end
      if i > 5
        i = 5
      end
      p i if i > 5
    RUBY
  end

  def test_methods_and_blocks
    assert_equal [1, 2, nil, 3, 3, nil, 1, 3, nil], lines(<<~RUBY)
      def self.twice(x)
        yield(x) + yield(x)
      end
      twice(1) do |n| n; end
      twice(1) { |n| n }

      3.times do
        String.new
      end
    RUBY
  end

  def test_code_after_a_jump_never_ran
    assert_equal [1, 1, 0, 0, nil, 1, 1, 1, 0, nil], lines(<<~RUBY)
      def self.leaves
        return 1
        String.new
        String.new
      end
      leaves
      loop do
        break
        String.new
      end
    RUBY
  end

  def test_rescue_and_ensure
    assert_equal [nil, 1, 0, nil, 0, nil, 1, nil, 1, nil], lines(<<~RUBY)
      begin
        raise "x"
        String.new
      rescue ArgumentError
        String.new
      rescue
        String.new
      ensure
        String.new
      end
    RUBY
  end

  def test_a_line_counts_where_its_first_value_is_made
    assert_equal [nil, 1, 1, nil, 1, nil, nil, nil, nil], lines(<<~'RUBY')
      x =
        Object.new
      x
        .to_s
      y = {
        a: 1,
        "b" => <<~TEXT }
          #{x}
        TEXT
    RUBY
  end

  def test_unused_values_and_code_that_cannot_run_are_not_counted
    assert_equal [nil, 1, nil, nil, nil, nil, nil, 1], lines(<<~RUBY)
      :symbol
      x = 1
      x
      x = x
      if false
        String.new
      end
      String.new
    RUBY
  end

  def test_constant_predicates_are_not_counted
    ["1", "1r", "1i", ":a", "'a'", "__LINE__", "__ENCODING__", "-> { x }", "(1r)", "1 && 1r", "nil || 1", "1 || x"].each do |predicate|
      assert_equal [nil, 1, nil, nil, nil], lines(<<~RUBY), predicate
        if #{predicate}
          String.new
        else
          String.new
        end
      RUBY
      assert_equal [nil, nil, nil, 1, nil], lines(<<~RUBY), predicate
        unless #{predicate}
          String.new
        else
          String.new
        end
      RUBY
    end
    assert_equal [nil, nil, nil, 1, nil], lines("if nil && x\n  String.new\nelse\n  String.new\nend\n")
    assert_equal [1, 0, nil, 1, nil], lines("if (nil)\n  String.new\nelse\n  String.new\nend\n")
    assert_equal [1, 1, nil], lines("while (1r)\n  break\nend\n")
    assert_equal [1, nil, 1, 1, nil], lines("x = 1\nif 1r &&\n    x\n  String.new\nend\n")
    assert_equal [nil, 1], lines("x = nil ||\n  String.new\n")
  end

  # CRuby leaves out the body of a lambda that is tested directly.
  def test_a_lambda_tested_directly_is_left_out
    ["if", "unless"].each do |keyword|
      assert_equal [nil, nil, nil, nil, 1], lines("#{keyword} -> {\n  foo\n}\nend\nString.new\n"), keyword
    end
    assert_equal [1, 1, nil, nil, 1, nil], lines("x = 1\nif x && -> {\n  foo\n}\n  String.new\nend\n")
    assert_equal [1, nil, nil, 1, 1, nil], lines("x = 1\nif -> {\n  foo\n} && x\n  String.new\nend\n")
  end

  def test_other_lambdas_in_a_predicate_are_counted
    assert_equal [1, 0, nil, 1, nil, 0, nil], lines("if (-> {\n  foo\n})\n  String.new\nelse\n  String.new\nend\n")
    assert_equal [1, 1, 0, nil, 1, nil], lines("x = 1\nif x && (-> {\n  foo\n})\n  String.new\nend\n")
    assert_equal [nil, 0, nil, 1, nil, nil, nil], lines("if 1 || (-> {\n  foo\n})\n  String.new\nelse\n  String.new\nend\n")
    assert_equal [nil, 0, nil, 1, nil, nil, nil], lines("if 1 || foo {\n  bar\n}\n  String.new\nelse\n  String.new\nend\n")
  end

  # CRuby compiles the right side anyway, then removes what it can tell is unreachable.
  def test_the_side_of_a_condition_that_never_runs
    ["x && nil &&", "x && false &&", "x && nil && y &&", "x || 1 ||"].each do |left|
      assert_equal [1, 1, nil, nil, nil], lines("x = y = nil\nif #{left}\n  (foo;\n  bar)\nend\n"), left
    end
    assert_equal [1, 1, 0, 0, nil], lines("x = nil\nif (x && nil) &&\n  (foo;\n  bar)\nend\n")
    assert_equal [1, nil, nil, nil, 0, nil, 1, nil], lines("x = 1\nif false &&\n  (foo;\n  bar) && foo {\n    bar\n  }\n  x.foo\nend\n")
  end

  # In a loop, it can only tell where to stop if what comes before can leave the loop.
  def test_the_side_of_a_loop_condition_that_never_runs
    source = "def self.foo(x)\n  %s\n    (foo;\n    bar)\n    baz\n  end\nend\n"
    ["while x && nil &&", "until x || 1 ||", "while x || nil &&", "until x || nil &&"].each do |left|
      assert_equal [1, 0, nil, nil, 0, nil, nil], lines(source % left), left
    end
    ["until x && nil &&", "while x || 1 ||", "while nil &&", "until nil &&", "while 1 ||", "until 1 ||", "while nil && x &&"].each do |left|
      assert_equal [1, 0, 0, 0, 0, nil, nil], lines(source % left), left
    end
  end

  # An `if` that makes a nil counts the line that CRuby compiled last.
  def test_a_missing_branch
    assert_equal [1, nil, nil, 1, nil], lines("x = 1\nif nil &&\n  foo(1)\n  bar\nend\n")
    assert_equal [1, nil, nil, 1, nil], lines("x = 1\nif false && (foo;\n  foo\n  bar)\nend\n")
    assert_equal [1, nil, 1, nil, nil], lines("x = 1\nunless 1 || (foo;\n  bar)\n  baz\nend\n")
    assert_equal [1, nil, nil, nil, 1], lines("x = 1\nif false\n  bar\nend\nx.to_s\n")
  end

  # In parentheses, only what CRuby makes ahead of time is constant.
  def test_constants_in_parentheses
    ["('a')", "(-> { x })", "(1 && 1)", "(nil || 1)"].each do |predicate|
      assert_equal [1, 1, nil, 0, nil], lines("if #{predicate}\n  String.new\nelse\n  String.new\nend\n"), predicate
    end
    ["(:a)", "((1))", "(begin; 1; end)"].each do |predicate|
      assert_equal [nil, 1, nil, nil, nil], lines("if #{predicate}\n  String.new\nelse\n  String.new\nend\n"), predicate
    end
    assert_equal [nil, nil, nil, 1, nil], lines("if (false)\n  String.new\nelse\n  String.new\nend\n")
    assert_equal [nil, nil, 1, nil, nil, nil], lines("# frozen_string_literal: true\nif ('a')\n  String.new\nelse\n  String.new\nend\n")
  end

  def test_a_call_without_a_receiver_counts_where_it_starts
    assert_equal [1, 1, nil, nil], lines("def self.foo(x) = x\nfoo(\n  String.new\n)\n")
  end

  # CRuby counts line endings, not lines.
  def test_a_last_line_without_a_newline_is_left_out
    assert_equal [], lines("x = 1")
    assert_equal [1], lines("x = 1\ny = 2")
  end

  def test_an_exception_keeps_what_ran
    Coverage.start
    assert_raise(RuntimeError) { run_source("x = 1\nraise 'x'\nx = 2\nx = 3\n") }
    assert_equal [1, 1, 0, 0], Coverage.result[@path]
  end

  def test_only_files_loaded_after_setup
    run_source("def self.before\n  1\nend\n")
    Coverage.start
    assert_equal({}, Coverage.result)
  end

  def test_loading_again_starts_over
    Coverage.start
    run_source("String.new\n")
    2.times { load @path }
    assert_equal [1], Coverage.result[@path]
  end

  def test_code_that_outlives_its_result
    Coverage.start
    run_source("$coverage_proc = -> {\n  String.new }\n")
    assert_equal [1, 0], Coverage.result[@path]
    $coverage_proc.call
    Coverage.start
    $coverage_proc.call
    assert_equal({}, Coverage.result)
  ensure
    $coverage_proc = nil
  end

  def test_threads
    Coverage.start
    run_source("4.times.map do\n  Thread.new do\n    1000.times do\n      String.new\n    end\n  end\nend.each(&:join)\n")
    assert_equal [1, 4, 4, 4000, nil, nil, nil], Coverage.result[@path]
  end

  def test_an_array_or_string_in_a_predicate_is_not_tested
    source = "x = 1\nif %s\n  x + 1\nelse\n  x + 2\nend\n"
    assert_equal [1, nil, 1, nil, nil, nil], lines(format(source, "[x]"))
    assert_equal [1, nil, 1, nil, nil, nil], lines(format(source, "[] || x"))
    assert_equal [1, 1, 1, nil, nil, nil], silently { lines(format(source, '"#{x}"')) }
    assert_equal [1, 1, 1, nil, 0, nil], lines(format(source, "[*x]"))
  end

  def test_if_and_unless_branches
    expected = {
      [:if, 2, 0, 6, 3] => { [:then, 3, 2, 3, 7] => 1, [:else, 5, 2, 5, 7] => 2 },
      [:unless, 7, 0, 7, 10] => { [:else, 7, 0, 7, 10] => 3, [:then, 7, 0, 7, 1] => 0 },
      [:if, 8, 0, 8, 9] => { [:then, 8, 4, 8, 5] => 3, [:else, 8, 8, 8, 9] => 0 },
    }
    assert_equal expected, branches(<<~RUBY)
      [1, 2, 3].each do |n|
      if n > 2
        n + 1
      else
        n + 2
      end
      n unless n
      n ? 1 : 2
      end
    RUBY
  end

  def test_elsif_and_empty_branches
    expected = {
      [:if, 2, 0, 5, 3] => { [:then, 2, 4, 2, 4] => 0, [:else, 3, 0, 5, 3] => 1 },
      [:if, 3, 0, 5, 3] => { [:then, 3, 8, 3, 8] => 1, [:else, 4, 0, 5, 3] => 0 },
      [:unless, 6, 0, 8, 3] => { [:else, 6, 0, 8, 3] => 1, [:then, 6, 0, 8, 3] => 0 },
    }
    assert_equal expected, branches("x = nil\nif x\nelsif !x\nelse\nend\nunless !x\nelse\nend\n")
  end

  def test_loop_branches
    expected = {
      [:while, 2, 0, 4, 3] => { [:body, 3, 2, 3, 8] => 3 },
      [:until, 5, 0, 5, 19] => { [:body, 5, 0, 5, 6] => 3 },
      [:while, 6, 0, 8, 15] => { [:body, 6, 0, 8, 3] => 1 },
      [:until, 9, 0, 10, 3] => { [:body, 9, 0, 10, 3] => 0 },
    }
    assert_equal expected, branches(<<~RUBY)
      i = 0
      while i < 3
        i += 1
      end
      i -= 1 until i == 0
      begin
        i += 1
      end while i < 0
      until i
      end
    RUBY
  end

  def test_case_branches
    expected = {
      [:case, 2, 0, 5, 3] => { [:when, 3, 12, 3, 13] => 0, [:when, 4, 0, 4, 6] => 1, [:else, 2, 0, 5, 3] => 0 },
      [:case, 6, 0, 9, 3] => { [:when, 7, 13, 7, 14] => 0, [:else, 8, 5, 8, 6] => 1 },
      [:case, 10, 0, 14, 3] => { [:in, 11, 10, 11, 11] => 0, [:in, 12, 0, 12, 13] => 1, [:else, 13, 0, 14, 3] => 0 },
    }
    assert_equal expected, branches(<<~RUBY)
      x = 2
      case x
      when 1 then 3
      when 2
      end
      case
      when !x then 3
      else 4
      end
      case x
      in 1 then 3
      in n if n > 1
      else
      end
    RUBY
  end

  def test_a_pattern_that_does_not_match
    Coverage.start(branches: true)
    assert_raise(NoMatchingPatternError) { run_source("case 1\nin 2 then 3\nend\n") }
    expected = { [:case, 1, 0, 3, 3] => { [:in, 2, 10, 2, 11] => 0, [:else, 1, 0, 3, 3] => 1 } }
    assert_equal expected, without_ids(Coverage.result[@path][:branches])
  end

  def test_safe_navigation_branches
    expected = {
      [:"&.", 2, 0, 2, 6] => { [:then, 2, 0, 2, 6] => 0, [:else, 2, 0, 2, 6] => 1 },
      [:"&.", 2, 0, 2, 14] => { [:then, 2, 0, 2, 14] => 0, [:else, 2, 0, 2, 14] => 1 },
      [:"&.", 3, 0, 3, 18] => { [:then, 3, 0, 3, 18] => 1, [:else, 3, 0, 3, 18] => 0 },
      [:"&.", 5, 0, 5, 12] => { [:then, 5, 0, 5, 12] => 0, [:else, 5, 0, 5, 12] => 1 },
    }
    # The block isn't part of the call, and an operator assignment isn't a branch.
    assert_equal expected, branches(<<~RUBY)
      x = nil
      x&.foo&.bar(1)
      [3]&.each_slice(1) { |n|
        n }
      x&.value = 1
      x&.value ||= 1
    RUBY
  end

  def test_columns_are_in_bytes
    expected = { [:if, 1, 6, 1, 17] => { [:then, 1, 6, 1, 7] => 1, [:else, 1, 6, 1, 17] => 0 } }
    assert_equal expected, branches("'é'; 1 if String\n")
  end

  def test_branches_are_in_the_order_they_are_compiled
    source = <<~RUBY
      begin
        1 if String
      rescue
        2 if String
      else
        3 if String
      ensure
        4 if String
      end
      class (5 if String)::CoverageOrder < (6 if String; Object)
        7 if String
      end if false == String
      while (8 if String)
        break if String
      end
      Array((16 if false == String),
        &(17 if false == String))
    RUBY
    assert_equal [8, 4, 2, 6, 10, 11, 10, 10, 13, 14, 13, 17, 16], branches(source).keys.map { |key| key[1] }
  end

  def test_the_order_of_branches_in_a_case
    # What the conditions are compared with comes after every `when`.
    assert_equal [2, 3, 4, 5, 6, 2, 7], branches(<<~RUBY).keys.map { |key| key[1] }
      x = 2
      case (x if String)
      when (1 if String)
        2 if String
      when (3 if String)
        4 if String
      else 5 if String
      end
    RUBY
    # Without it, each body comes before its conditions.
    assert_equal [2, 4, 3, 6, 5], branches(<<~RUBY).keys.map { |key| key[1] }
      x = nil
      case
      when (x if String)
        2 if String
      when (x if String)
        4 if String
      end
    RUBY
    # A pattern is compiled after the code it leads to.
    assert_equal [2, 2, 4, 3, 5], branches(<<~RUBY).keys.map { |key| key[1] }
      x = 2
      case (x if String)
      in ^((1 if String))
        2 if String
      else 3 if String
      end
    RUBY
  end

  def test_a_side_that_never_runs_still_branches
    expected = { [:if, 2, 0, 2, 15] => { [:then, 2, 0, 2, 1] => 0, [:else, 2, 0, 2, 15] => 1 } }
    assert_equal expected, branches("x = 1\n1 if false && x\n")
  end

  def test_constant_predicates_do_not_branch
    assert_equal({}, silently { branches("x = 1\n1 if true\n1 unless (false)\n1 if [x]\n1 if \"\#{x}\"\n1 ? 2 : 3\n") })
    # Nor is there anything in code that is left out.
    assert_equal({}, branches("if false\n  1 if String\nend\n"))
    assert_equal({}, branches("1 if String || true\n"))
  end

  def test_branches_in_defined
    assert_equal 1, branches("x = nil\ny = defined?(x&.foo.bar)\n").size
    assert_equal 0, branches("x = nil\ny = defined?(x&.foo)\n").size
    assert_equal 0, branches("x = nil\ndefined?(x&.foo.bar)\ny = 1\n").size
  end

  def test_branches_keep_what_ran_before_an_exception
    Coverage.start(branches: true)
    assert_raise(RuntimeError) { run_source("raise if String\n") }
    expected = { [:if, 1, 0, 1, 15] => { [:then, 1, 0, 1, 5] => 1, [:else, 1, 0, 1, 15] => 0 } }
    assert_equal expected, without_ids(Coverage.result[@path][:branches])
  end

  def test_branches_in_eval
    Coverage.start(branches: true, eval: true)
    2.times { eval("1 if String\n", nil, "coverage_eval.rb", 1) }
    eval("2 if String\n", nil, "coverage_eval.rb", 1)
    eval("\n1 if String\n1 if String\n", nil, "coverage_early.rb", -1)
    source = "1 if String\n"
    eval(source)
    result = Coverage.result
    expected = {
      [:if, 0, 1, 0, 1, 11] => { [:then, 1, 1, 0, 1, 1] => 2, [:else, 2, 1, 0, 1, 11] => 0 },
      [:if, 3, 1, 0, 1, 11] => { [:then, 4, 1, 0, 1, 1] => 1, [:else, 5, 1, 0, 1, 11] => 0 },
    }
    assert_equal expected, result["coverage_eval.rb"][:branches]
    assert_equal [1], result["coverage_early.rb"][:branches].keys.map { |key| key[2] }
    assert_equal({}, result.find { |path, _| path.start_with?("(eval") }.last[:branches])
  end

  def test_clear_branches
    Coverage.start(branches: true)
    run_source("$coverage_proc = ->(x) { 1 if x }\n")
    counts = -> { Coverage.result(stop: false, clear: true)[@path][:branches].values.first.values }
    $coverage_proc.call(true)
    assert_equal [1, 0], counts.call
    $coverage_proc.call(nil)
    assert_equal [0, 1], counts.call
  ensure
    $coverage_proc = nil
  end

  def test_branch_result_shape
    Coverage.start(branches: true, lines: true)
    run_source("1 if String\n")
    counts = Coverage.result[@path]
    assert_equal [:lines, :branches], counts.keys
    key, arms = counts[:branches].first
    assert_equal [:if, 0, 1, 0, 1, 11], key
    assert key.frozen?
    assert arms.keys.all?(&:frozen?)

    Coverage.start(branches: true)
    run_source("String.new\n")
    assert_equal({ @path => { branches: {} } }, Coverage.result)
  end

  # How often each method in `source` was called, without the end of its location.
  def methods_in(source, **options)
    Coverage.start(methods: true, **options)
    run_source(source)
    calls(Coverage.result)
  end

  def calls(result, path = @path)
    result.fetch(path).fetch(:methods).to_h do |(owner, name, line, column), count|
      [[owner.inspect, name, line, column], count]
    end
  end

  def test_methods
    Coverage.start(methods: true)
    run_source(<<~RUBY)
      class CovMethods
        def a; end
          def b
            1
        end
        def self.c(x) = x
        def é; end
      end
      2.times { CovMethods.new.a }
      CovMethods.c(1)
    RUBY
    klass = Object.const_get(:CovMethods)
    assert_equal({
      [klass, :a, 2, 2, 2, 12] => 2,
      [klass, :b, 3, 4, 5, 5] => 0,
      [klass.singleton_class, :c, 6, 2, 6, 19] => 1,
      [klass, :é, 7, 2, 7, 13] => 0
    }, Coverage.result[@path][:methods])
  end

  def test_methods_from_blocks
    source = <<~RUBY
      class CovBlocks
        define_method(:a) { }
        body = proc { |x| x }
        define_method(:b, &body)
        define_method(:c, &body)
        define_method(:d, ->(x) { x })
        body.call(1)
        attr_reader :e
      end
      o = CovBlocks.new
      o.a; o.a; o.b(1); o.d(1); o.e
    RUBY
    assert_equal({
      ["CovBlocks", :a, 2, 20] => 2,
      ["CovBlocks", :b, 3, 14] => 1,
      ["CovBlocks", :c, 3, 14] => 0,
      ["CovBlocks", :d, 6, 20] => 1
    }, methods_in(source))
  end

  # A block given to a builtin can be compiled into the method that calls it.
  def test_blocks_that_are_not_methods
    source = <<~RUBY
      class CovInline
        def a = [1, 2].each { |x| x }
        define_method(:b) { [1, 2].map { |x| x } }
      end
      CovInline.new.a
      CovInline.new.b
    RUBY
    assert_equal({ ["CovInline", :a, 2, 2] => 1, ["CovInline", :b, 3, 20] => 1 }, methods_in(source))
  end

  def test_aliases_count_as_the_original
    source = <<~RUBY
      module CovAliased
        def m; end
        alias n m
      end
      class CovAliases
        include CovAliased
        def a; end
        alias b a
        alias_method :c, :b
        alias o m
        private :b
      end
      class CovAliasesBelow < CovAliases
        alias d a
        private :c
      end
      x = CovAliases.new
      x.a; x.send(:b); x.c; x.m; x.n; x.o
      CovAliasesBelow.new.d
      CovAliasesBelow.new.send(:c)
    RUBY
    assert_equal({
      ["CovAliased", :m, 2, 2] => 3,
      ["CovAliases", :a, 7, 2] => 4,
      # An alias in another class is a method of that class.
      ["CovAliasesBelow", :a, 7, 2] => 1
    }, methods_in(source))
  end

  def test_copied_methods_have_their_own_count
    source = <<~RUBY
      class CovCopied
        def a; end
      end
      CovCopy = CovCopied.dup
      CovCopy.new.a
      module CovFunction
        module_function
        def b; end
      end
      CovFunction.b
      class CovCopied
        define_method(:c, instance_method(:a))
      end
      CovCopied.new.c
    RUBY
    assert_equal({
      ["CovCopied", :a, 2, 2] => 1,
      ["CovCopy", :a, 2, 2] => 1,
      ["CovFunction", :b, 8, 2] => 0,
      ["#<Class:CovFunction>", :b, 8, 2] => 1
    }, methods_in(source))
  end

  def test_refined_methods
    source = <<~RUBY
      module CovRefined
        refine(String) { def cov_a; end }
      end
      using CovRefined
      "".cov_a
    RUBY
    assert_equal({ ["#<refinement:String@CovRefined>", :cov_a, 2, 19] => 1 }, methods_in(source))
  end

  def test_redefined_and_removed_methods
    source = <<~RUBY
      class CovRedefined
        def a; end
        new.a
        def a; end
        def b; end
        remove_method :b
        2.times { def c; end; new.c }
      end
      GC.start
      CovRedefined.new.a
    RUBY
    assert_equal({
      ["CovRedefined", :a, 2, 2] => 1,
      ["CovRedefined", :a, 4, 2] => 1,
      ["CovRedefined", :b, 5, 2] => 0,
      # Both are at the same place, so they are counted together.
      ["CovRedefined", :c, 7, 12] => 2
    }, silently { methods_in(source) })
  end

  # Only once its parameters are set has a method been called.
  def test_calls_that_never_start
    source = <<~RUBY
      class CovCalls
        def a(x); end
        def b(x = raise); end
        def c = raise
        define_method(:d) { |x| }
      end
      %i[a b c d].each { |name| CovCalls.new.send(name) rescue nil }
    RUBY
    assert_equal({
      ["CovCalls", :a, 2, 2] => 0,
      ["CovCalls", :b, 3, 2] => 0,
      ["CovCalls", :c, 4, 2] => 1,
      ["CovCalls", :d, 5, 20] => 0
    }, methods_in(source))
  end

  def test_ways_to_call_a_method
    source = <<~RUBY
      class CovWays
        def a(*) = nil
        def method_missing(name) = name
        def respond_to_missing?(*) = true
      end
      class CovWaysBelow < CovWays
        def a = super
      end
      o = CovWaysBelow.new
      o.a
      o.send(:a)
      o.method(:a).call
      [o].each(&:a)
      CovWays.instance_method(:a).bind_call(o)
      Fiber.new { o.a }.resume
      Thread.new { o.a }.join
      o.unknown
    RUBY
    assert_equal({
      ["CovWays", :a, 2, 2] => 7,
      ["CovWays", :method_missing, 3, 2] => 1,
      ["CovWays", :respond_to_missing?, 4, 2] => 0,
      ["CovWaysBelow", :a, 7, 2] => 6
    }, methods_in(source))
  end

  # A result keeps the classes it lists, wherever the collector moves them.
  def test_methods_of_collected_classes
    Coverage.start(methods: true)
    run_source(<<~RUBY)
      200.times do |i|
        Class.new { define_singleton_method(:number) { i }; def a; end }.new.a
      end
      GC.start
    RUBY
    called = Coverage.result[@path][:methods].select { |key, _| key[1] == :a }
    assert_equal [1], called.values.uniq
    assert_equal [*0...200], called.keys.map { |key| key[0].number }
  end

  def test_methods_in_eval
    source = <<~RUBY
      class CovEval
        class_eval "def a; end", __FILE__, 10
        class_eval "def b; end", __FILE__, -1
        class_eval "def c; end", "cov_eval.rb"
      end
      CovEval.new.a
    RUBY
    # Where it says it is counts, even if `eval` isn't covered.
    assert_equal({ ["CovEval", :a, 10, 0] => 1 }, methods_in(source))

    Coverage.start(methods: true, eval: true)
    silently { run_source(source) }
    result = Coverage.result
    assert_equal({ ["CovEval", :a, 10, 0] => 1 }, calls(result))
    assert_equal({ ["CovEval", :c, 1, 0] => 0 }, calls(result, "cov_eval.rb"))
  end

  def test_clear_methods
    Coverage.start(methods: true)
    run_source("class CovClear; def a; end; def b; end; end\nCovClear.new.a\n")
    a, b = ["CovClear", :a, 1, 16], ["CovClear", :b, 1, 28]
    assert_equal({ a => 1, b => 0 }, calls(Coverage.result(stop: false, clear: true)))
    Object.const_get(:CovClear).new.b
    assert_equal({ a => 0, b => 1 }, calls(Coverage.peek_result))
    Coverage.suspend
    Object.const_get(:CovClear).new.b
    assert_equal({ a => 0, b => 1 }, calls(Coverage.result))
  end

  def test_loading_again_adds_to_methods
    source = "class CovAgain; def a; end; end\nCovAgain.new.a\n"
    a = ["CovAgain", :a, 1, 16]
    Coverage.start(methods: true)
    silently { 2.times { run_source(source) } }
    assert_equal({ a => 2 }, calls(Coverage.result))
    # A method from before is counted too, but only once its file is loaded again.
    before = Object.const_get(:CovAgain).instance_method(:a)
    Coverage.start(methods: true)
    before.bind_call(Object.const_get(:CovAgain).new)
    refute Coverage.peek_result.key?(@path)
    silently { run_source(source) }
    assert_equal({ a => 2 }, calls(Coverage.result))
  end

  def test_method_result_shape
    source = "def self.cov_shape; end\n"
    Coverage.start(:all)
    run_source(source)
    counts = Coverage.result[@path]
    assert_equal %i[lines branches methods], counts.keys
    refute counts[:methods].frozen?
    assert counts[:methods].keys[0].frozen?

    Coverage.start(methods: true)
    run_source("1\n")
    assert_equal({ methods: {} }, Coverage.result[@path])
  end

  def test_result_shape
    Coverage.start
    run_source("String.new\n")
    result = Coverage.peek_result
    assert_equal({ @path => [1] }, result)
    assert result.frozen?
    assert result[@path].frozen?
    Coverage.result

    Coverage.start(lines: true)
    run_source("String.new\n")
    assert_equal({ @path => { lines: [1] } }, Coverage.result)

    Coverage.start(lines: false)
    run_source("String.new\n")
    assert_equal({ @path => [1] }, Coverage.result)
  end

  def test_clear_and_stop
    Coverage.start
    run_source("$coverage_proc = -> {\n  String.new }\n")
    2.times { $coverage_proc.call }
    assert_equal [1, 2], Coverage.result(stop: false, clear: true)[@path]
    $coverage_proc.call
    assert_equal [0, 1], Coverage.result(stop: false, clear: false)[@path]
    assert_equal [0, 1], Coverage.result[@path]
    assert_equal :idle, Coverage.state
  ensure
    $coverage_proc = nil
  end

  def test_suspend_and_resume
    Coverage.setup
    assert_equal :suspended, Coverage.state
    run_source("$coverage_proc = -> {\n  String.new }\n")
    $coverage_proc.call
    Coverage.resume
    assert Coverage.running?
    3.times { $coverage_proc.call }
    Coverage.suspend
    refute Coverage.running?
    $coverage_proc.call
    assert_equal [0, 3], Coverage.result[@path]
  ensure
    $coverage_proc = nil
  end

  def test_errors
    assert_error("coverage measurement is not set up yet") { Coverage.resume }
    assert_error("coverage measurement is not running") { Coverage.suspend }
    assert_error("coverage measurement is not enabled") { Coverage.result }
    assert_error("coverage measurement is not enabled") { Coverage.peek_result }
    assert_error("cannot enable lines and oneshot_lines simultaneously") do
      Coverage.start(lines: true, oneshot_lines: true)
    end
    Coverage.start
    assert_error("coverage measurement is already setup") { Coverage.setup }
    assert_error("coverage measurement is already running") { Coverage.resume }
  end

  def assert_error(message, &)
    assert_equal message, assert_raise(RuntimeError, &).message
  end

  def test_eval
    source = "eval <<~R, nil, __FILE__, 2\n  String.new\n  String.new\nR\neval 'String.new\n'\n"
    assert_equal [1, nil, nil, nil, 1, nil], lines(source)

    Coverage.start(lines: true, eval: true)
    run_source(source)
    result = Coverage.result
    assert_equal [1, 1, 1, nil, 1, nil], result[@path][:lines]
    # Listed, but not counted without a file of its own.
    assert_equal [nil], result["(eval at #{@path}:5)"][:lines]
  end

  def test_eval_on_an_object
    Coverage.start(lines: true, eval: true)
    instance_eval("String.new\nString.new\n", "coverage_instance.rb")
    Class.new.class_eval("def a\n  1\nend\n", "coverage_class.rb")
    result = Coverage.result
    assert_equal [1, 1], result["coverage_instance.rb"][:lines]
    assert_equal [1, 0, nil], result["coverage_class.rb"][:lines]
  end

  def test_eval_line_numbers
    Coverage.start(lines: true, eval: true)
    eval("String.new\nString.new\n", binding, "coverage_later.rb", 3)
    eval("String.new\nString.new\nString.new\n", binding, "coverage_negative.rb", -1)
    eval("String.new\n", binding, "coverage_before.rb", -5)
    result = Coverage.result
    assert_equal [nil, nil, 1, 1], result["coverage_later.rb"][:lines]
    assert_equal [1], result["coverage_negative.rb"][:lines]
    refute result.key?("coverage_before.rb")
  end

  def test_line_stub
    File.write(@path, "x = 1\nif x\n  String.new\nend\n")
    assert_equal [0, 0, 0, nil], Coverage.line_stub(@path)
    assert_equal :idle, Coverage.state
    File.write(@path, "x = (")
    assert_raise(SyntaxError) { Coverage.line_stub(@path) }
  end

  def test_supported
    assert Coverage.supported?(:lines)
    assert Coverage.supported?(:branches)
    assert Coverage.supported?(:methods)
    assert Coverage.supported?(:eval)
    refute Coverage.supported?(:nonsense)
    assert_raise(TypeError) { Coverage.supported?("lines") }
  end
end
