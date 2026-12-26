# frozen_string_literal: true

# Counts how often each line and branch of the files loaded after `setup` runs. The
# counting itself is compiled into those files: see `src/coverage.zig`.
module Coverage
  @state = :idle
  @legacy = false
  @lines = false
  @branches = false

  # `methods` and `oneshot_lines` are accepted but measure nothing yet.
  #: (Symbol) -> bool
  def self.supported? mode
    raise TypeError, "wrong argument type #{mode.class} (expected Symbol)" unless Symbol === mode
    mode == :lines || mode == :branches || mode == :eval
  end

  #: (?untyped) -> nil
  def self.setup opt = (omitted = true)
    raise "coverage measurement is already setup" unless @state == :idle

    lines = branches = evals = false
    # With nothing asked for, `result` has just the lines of each file.
    legacy = omitted
    if opt == :all
      lines = branches = evals = true
    elsif !omitted
      opt = Primitive.coerce_to(opt, :hash)
      lines = opt[:lines]
      branches = opt[:branches]
      evals = opt[:eval]
      raise "cannot enable lines and oneshot_lines simultaneously" if lines && opt[:oneshot_lines]
      legacy = !(lines || branches || evals || opt[:methods] || opt[:oneshot_lines])
    end
    lines = true if legacy

    @legacy = legacy
    @lines = lines
    @branches = branches
    Primitive.rb_coverage_setup(lines, branches, evals)
    @state = :suspended
    nil
  end

  #: (*untyped) -> nil
  def self.start(*opt)
    setup(*opt)
    resume
  end

  #: () -> nil
  def self.resume
    raise "coverage measurement is not set up yet" if @state == :idle
    raise "coverage measurement is already running" if @state == :running
    Primitive.rb_coverage_count(true)
    @state = :running
    nil
  end

  #: () -> nil
  def self.suspend
    raise "coverage measurement is not running" unless @state == :running
    Primitive.rb_coverage_count(false)
    @state = :suspended
    nil
  end

  #: () -> Hash
  def self.peek_result
    raise "coverage measurement is not enabled" if @state == :idle
    result = Primitive.rb_coverage_lines
    unless @legacy
      # Read last, so that it has every file that `result` does.
      branches = Primitive.rb_coverage_branches if @branches
      result.each do |path, lines|
        counts = {}
        counts[:lines] = lines if @lines
        counts[:branches] = branches[path] if branches
        result[path] = counts
      end
    end
    result.freeze
  end

  #: (?untyped) -> Hash
  def self.result opt = (omitted = true)
    raise "coverage measurement is not enabled" if @state == :idle

    if omitted
      stop = clear = true
    else
      opt = Primitive.coerce_to(opt, :hash)
      stop = opt[:stop]
      clear = opt[:clear]
    end

    result = peek_result
    warn "stop implies clear", uplevel: 0 if stop && !clear
    if stop
      Primitive.rb_coverage_teardown
      @state = :idle
    elsif clear
      Primitive.rb_coverage_clear
    end
    result
  end

  #: () -> Symbol
  def self.state
    @state
  end

  #: () -> bool
  def self.running?
    @state == :running
  end

  # The line coverage of a file that hasn't been run.
  #: (untyped) -> Array[Integer?]
  def self.line_stub file
    source = File.read(file)
    lines = Array.new(source.lines.size)
    Primitive.rb_coverage_stub(source, File.path(file)).each { |line| lines[line - 1] = 0 }
    lines
  end
end
