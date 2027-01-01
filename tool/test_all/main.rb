# Run CRuby's own tests (test/cruby/test/ruby, part of its `test-all`) against zruby.
#
# CRuby's test runner does the work, inside zruby. This starts one zruby per test file,
# so a crash or a hang only takes its own file down, and passes along the tests that are
# known to fail through the runner's `--excludes-dir`.
#
#   ruby tool/test_all/main.rb [options] [test files]
#
#   --record        Run everything and rewrite the exclude files from what fails.
#   --all           Run the excluded tests too, and list the ones that pass now.
#   --zruby=PATH    The zruby to test, zig-out/bin/zruby by default.
#   --timeout=SECS  How long one test file may take, 120 by default.
#   -jN             How many files to run at once.
#
# test/test_all/excludes has a file per test class, like JRuby's copy of these tests.
# test/test_all/unsupported_files.txt has the files that zruby can't load at all.

require "etc"
require "fileutils"
require "tmpdir"

ROOT = File.expand_path("../..", __dir__)
CRUBY = File.join(ROOT, "test/cruby")
TESTS = File.join(CRUBY, "test/ruby")
EXCLUDES = File.join(ROOT, "test/test_all/excludes")
UNSUPPORTED = File.join(ROOT, "test/test_all/unsupported_files.txt")

# Files that test CRuby's implementation rather than Ruby.
SKIPPED_FILES = {
  "test_ast.rb" => "RubyVM::AbstractSyntaxTree",
  "test_box.rb" => "no Ruby::Box yet",
  "test_compile_prism.rb" => "YARV instruction sequences",
  "test_gc_compact.rb" => "CRuby's compactor",
  "test_insns_leaf.rb" => "YARV instructions",
  "test_iseq.rb" => "YARV instruction sequences",
  "test_optimization.rb" => "YARV instructions",
  "test_ractor.rb" => "no Ractors yet",
  "test_rubyvm.rb" => "YARV",
  "test_shapes.rb" => "CRuby's object shapes",
  "test_vm_dump.rb" => "CRuby's crash report",
  "test_yjit.rb" => "YJIT",
  "test_yjit_exit_locations.rb" => "YJIT",
  "test_zjit_cli.rb" => "ZJIT",
}

# What one run of a test file came to. `failures` maps "Class#test" to a reason, and
# `stuck` is the test that was running when zruby crashed or ran out of time.
Result = Struct.new(:status, :failures, :ran, :stuck, :output)

class Harness
  def initialize(zruby, timeout)
    @zruby = zruby
    @timeout = timeout
  end

  def run(file, excludes_dir)
    output, finished = Dir.mktmpdir("zruby-test-all") { |dir| capture(file, excludes_dir, dir) }
    # The ` = ` comes once a test is over, so the one that's still running lacks it.
    tests = output.scan(/^\[ *\d+\/\d+\] (\S+#.+?)( = .*)?$/)
    ran = tests.map(&:first)
    stuck = ran.last if tests.any? && tests.last[1].nil?
    failures = output.scan(/^ +\d+\) (?:Failure|Error|Timeout):\n(\S+#.+?)(?: \[.*\])?:\n(.*)$/).to_h
    status =
      if !finished then :timed_out
      elsif output.match?(/^\d+ tests, \d+ assertions, /) then :finished
      else :crashed
      end
    Result.new(status, failures, ran, status == :finished ? nil : stuck, output)
  end

  private

  def capture(file, excludes_dir, dir)
    # Apart, so that a panic doesn't run on from the name of the test that caused it.
    logs = %w[stdout stderr].map { |name| File.join(dir, name) }
    work = File.join(dir, "work")
    Dir.mkdir(work)
    command = [
      @zruby, "-r", File.join(__dir__, "prelude.rb"),
      "-I", File.join(CRUBY, "tool/lib"), "-I", File.join(CRUBY, "test/lib"),
      File.join(CRUBY, "tool/test/runner.rb"), "-v", "--test-order=sorted",
      "--excludes-dir=#{excludes_dir}", file
    ]
    env = { "ZRUBY_RELAXED" => "1", "RUBYOPT" => nil, "RUBYLIB" => nil }
    pid = Process.spawn(env, *command, chdir: work, in: File::NULL, out: logs[0], err: logs[1], pgroup: true)
    finished = wait(pid)
    [logs.map { |log| File.binread(log).force_encoding("UTF-8").scrub }.join("\n"), finished]
  end

  def wait(pid)
    deadline = now + @timeout
    until Process.wait(pid, Process::WNOHANG)
      if now > deadline
        kill(pid)
        Process.wait(pid)
        return false
      end
      sleep 0.05
    end
    # A test can leave children of its own behind.
    kill(pid)
    true
  end

  def kill(pid)
    Process.kill(:KILL, -pid)
  rescue Errno::ESRCH, Errno::EPERM
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

# The exclude files: { "TestArray" => { "test_pack" => "reason" } }
module Excludes
  Reader = Struct.new(:tests) do
    def exclude(name, reason) = tests[name.to_s] = reason
  end

  module_function

  def load(dir)
    Dir.glob("**/*.rb", base: dir).sort.to_h do |path|
      reader = Reader.new({})
      reader.instance_eval(File.read(File.join(dir, path)), path)
      [path.delete_suffix(".rb").gsub("/", "::"), reader.tests]
    end
  end

  def write(dir, excludes)
    FileUtils.rm_rf(dir)
    excludes.each do |klass, tests|
      next if tests.empty?
      path = File.join(dir, "#{klass.gsub("::", "/")}.rb")
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, tests.sort.map { |name, reason| "exclude #{name.to_sym.inspect}, #{reason.inspect}\n" }.join)
    end
  end

  def add(excludes, test, reason)
    klass, name = test.split("#", 2)
    (excludes[klass] ||= {})[name] = tidy(reason)
  end

  # Addresses and temporary names would change on every recording, and the paths belong
  # to whoever made it.
  def tidy(reason)
    { ROOT => ".", File.realpath(Dir.tmpdir) => "/tmp", Dir.tmpdir => "/tmp" }.each do |path, short|
      # A Regexp in a message has its slashes, and the rest of the path, escaped.
      escaped = Regexp.escape(path)
      reason = reason.gsub(Regexp.union(escaped.gsub("/", "\\/"), escaped, path), short)
    end
    reason = reason.gsub(/0x\h+/, "0x").gsub(/\d{8}\\?-\d+\\?-\w+/, "*").gsub(/\bpid \d+|\b\d+(?=, #<Process::Status)/, "pid")
    reason = reason.gsub(/\d{4}-\d\d-\d\d \d\d:\d\d:\d\d[.\d]*( [-+]\d{4})?/, "TIME").gsub(/\d{5,}/, "N").strip
    reason.length > 100 ? "#{reason[0, 97]}..." : reason
  end
end

def load_unsupported
  return {} unless File.exist?(UNSUPPORTED)
  File.readlines(UNSUPPORTED, chomp: true).grep_v(/\A#|\A\z/).to_h { |line| line.split(" ", 2) }
end

def write_unsupported(files)
  File.write(UNSUPPORTED, <<~HEADER + files.sort.map { |file, reason| "#{file} #{reason}\n" }.join)
    # Test files that zruby can't load. Regenerate with `zig build test-all -- --record`,
    # see tool/test_all/main.rb.
  HEADER
end

# Runs `files` on `jobs` threads. The block's results come back in the order of `files`.
def in_parallel(files, jobs)
  queue = Queue.new
  files.each_with_index { |file, i| queue << [file, i] }
  queue.close
  results = Array.new(files.size)
  Array.new(jobs) do
    Thread.new do
      while (file, i = queue.pop)
        results[i] = yield file
      end
    end
  end.each(&:join)
  results
end

# Excludes what fails until the file passes. A crash or a hang hides the tests after it,
# so that takes a run for each. Returns the excludes, or why the file can't be loaded.
def record(harness, file)
  excludes = {}
  Dir.mktmpdir("zruby-excludes") do |dir|
    loop do
      before = excludes.sum { |_, tests| tests.size }
      Excludes.write(dir, excludes)
      result = harness.run(file, dir)
      result.failures.each { |test, reason| Excludes.add(excludes, test, reason) }
      if result.status == :finished
        return excludes, nil if result.failures.empty?
      elsif result.stuck
        Excludes.add(excludes, result.stuck, result.status == :crashed ? "crashes" : "hangs")
      else
        why = result.output[/^.*\(\w*(?:Error|Exception)\)$/] || result.output[/^.*panic: .*$/] || result.status.to_s
        return {}, Excludes.tidy(why.sub(/\A.*?:in '.*?': /, ""))
      end
      if excludes.sum { |_, tests| tests.size } == before
        abort "#{file}: excluding #{result.stuck || result.failures.keys.join(", ")} didn't help"
      end
    end
  end
end

# Runs everything in the file. The runner reports failures at the end, so a run that
# crashes or hangs says nothing about the tests before it. This leaves out the test that
# did it and goes again, until a run finishes. Returns that run and what it left out.
def run_all(harness, file)
  stuck = {}
  Dir.mktmpdir("zruby-excludes") do |dir|
    loop do
      Excludes.write(dir, stuck)
      result = harness.run(file, dir)
      left_out = stuck.flat_map { |klass, tests| tests.keys.map { |name| "#{klass}##{name}" } }
      return result, left_out if result.stuck.nil? || left_out.include?(result.stuck)
      Excludes.add(stuck, result.stuck, result.status.to_s)
    end
  end
end

mode = :check
zruby = File.join(ROOT, "zig-out/bin/zruby")
timeout = 120
jobs = Etc.nprocessors
files = []
ARGV.each do |arg|
  case arg
  when "--record" then mode = :record
  when "--all" then mode = :all
  when /\A--zruby=(.+)/ then zruby = File.expand_path($1)
  when /\A--timeout=(\d+)\z/ then timeout = $1.to_i
  when /\A-j(\d+)\z/ then jobs = $1.to_i.clamp(1..)
  when /\A-/ then abort "unknown option: #{arg}"
  else files << File.expand_path(arg)
  end
end

everything = files.empty?
files = Dir.glob(File.join(TESTS, "test_*.rb")).sort.reject { |f| SKIPPED_FILES.key?(File.basename(f)) } if everything
unsupported = load_unsupported
name_of = ->(file) { file.delete_prefix("#{TESTS}/") }
# A file named on the command line runs whatever the list says.
files.reject! { |f| unsupported.key?(name_of[f]) } if everything && mode == :check

harness = Harness.new(zruby, timeout)
known = Excludes.load(EXCLUDES)

if mode == :record
  recorded = in_parallel(files, jobs) { |file| record(harness, file) }
  known = {} if everything
  unsupported = {} if everything
  files.zip(recorded) do |file, (excludes, why)|
    unsupported.delete(name_of[file])
    unsupported[name_of[file]] = why if why
    classes = File.binread(file).scan(/^class (\w+)/).flatten
    known.reject! { |klass, _| classes.include?(klass[/\A\w+/]) }
    excludes.each { |klass, tests| (known[klass] ||= {}).merge!(tests) }
  end
  Excludes.write(EXCLUDES, known)
  write_unsupported(unsupported)
  puts "Recorded #{known.sum { |_, tests| tests.size }} excluded tests and #{unsupported.size} unsupported files"
  exit
end

ok = true
fixed = []
ran = 0
results = in_parallel(files, jobs) do |file|
  mode == :all ? run_all(harness, file) : [harness.run(file, EXCLUDES), []]
end
files.zip(results) do |file, (result, left_out)|
  ran += result.ran.size + left_out.size
  if mode == :all
    excluded = ->(test) { test.split("#", 2).then { |klass, name| known.dig(klass, name) } }
    fixed.concat((result.ran - result.failures.keys).select(&excluded)) if result.status == :finished
    bad = (result.failures.keys + left_out).reject(&excluded)
    next if bad.empty? && (result.status == :finished || unsupported.key?(name_of[file]))
    puts "== #{name_of[file]}: not excluded: #{bad.join(", ")}"
  else
    next if result.status == :finished && result.failures.empty?
    puts "== #{name_of[file]}: #{result.status}#{" in #{result.stuck}" if result.stuck}"
  end
  ok = false
  puts result.output[/^ +1\) (?:Failure|Error|Timeout):.*/m] || result.output.lines.last(30)
end
unless fixed.empty?
  puts "#{fixed.size} excluded tests pass now:"
  fixed.sort.each { |test| puts "  #{test}" }
end
puts "#{files.size} files, #{ran} tests, #{known.sum { |_, tests| tests.size }} excluded, #{unsupported.size} files unsupported"
exit ok
