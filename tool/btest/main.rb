# Run CRuby's bootstrap tests (test/cruby/bootstraptest) against zruby.
#
# CRuby's own runner does the work: it runs on the host Ruby and spawns the target
# once per assertion, so zruby only has to run a file and print. This adds the one
# thing the runner lacks, a list of known failures, so a run is green when nothing
# new breaks.
#
#   ruby tool/btest/main.rb --ruby="zig-out/bin/zruby run" [options] [test files]
#
#   --record   Run everything and rewrite the known-failures list from what fails.
#   --all      Run the known failures too, and report the ones that pass now.
#
# Anything else goes to CRuby's runner (-j, -v, --timeout=, ...).
#
# An assertion is known by its file and a digest of its source, not its line, so
# moving the submodule doesn't shuffle the list. Lines are written alongside for
# reading only.

require "digest"

ROOT = File.expand_path("../..", __dir__)
BTEST_DIR = File.join(ROOT, "test/cruby/bootstraptest")
KNOWN_FAILURES = File.join(ROOT, "test/btest/known_failures.txt")

# Whole files that test something zruby doesn't have, rather than a gap to close.
SKIPPED_FILES = {
  "test_ractor.rb" => "no Ractors yet",
  "test_ractor_nt_switch.rb" => "no Ractors yet",
  "test_yjit.rb" => "YJIT-specific",
  "test_yjit_30k_ifelse.rb" => "YJIT-specific",
  "test_yjit_30k_methods.rb" => "YJIT-specific",
  "test_yjit_rust_port.rb" => "YJIT-specific",
}

# Single assertions that test YARV rather than Ruby, matched on their source. These
# never run and are left out of the counts, like a skipped file.
SKIPPED_SOURCES = {
  # test_insns.rb runs each of its snippets a second time under `set_trace_func`,
  # which only switches YARV to its `trace_*` instruction variants. The plain copies
  # still run.
  /\Aset_trace_func\(proc\{\}\)\n/ => "YARV trace_* instruction variants",
  # `/o` is ignored on interpolated regexps, so assertions that feed different
  # values through the same literal and expect the first one back don't apply.
  /once\(true\); x = once\(false\)/ => "stateful /o memoization",
  /\bf = proc \{\|s, c\| \/\#\{c\.call; s\}\/o \}/ => "stateful /o memoization",
}

module KnownFailures
  Entry = Struct.new(:key, :path, :lineno)

  class << self
    attr_accessor :mode
    attr_reader :known, :skipped, :failed, :registered, :yarv_only

    def setup mode
      @mode = mode
      @known = load_list
      @skipped = []
      @failed = []
      @registered = []
      @yarv_only = 0
      @lock = Mutex.new
      @seen = Hash.new(0)
    end

    def load_list
      return {} unless File.exist?(KNOWN_FAILURES)
      File.readlines(KNOWN_FAILURES, chomp: true).each_with_object({}) do |line, h|
        next if line.empty? || line.start_with?("#")
        key, where = line.split(" ", 2)
        h[key] = where
      end
    end

    # The digest of a source the file repeats gets the occurrence appended, so the
    # second copy has a key of its own.
    def key_for as
      base = "#{as.path}:#{Digest::SHA256.hexdigest(as.src)[0, 16]}"
      n = (@seen[base] += 1)
      n == 1 ? base : "#{base}##{n}"
    end

    def entry_for as
      Entry.new(key_for(as), as.path, as.lineno)
    end

    def register as
      if SKIPPED_SOURCES.any? { |pattern, _| pattern.match?(as.src) }
        @yarv_only += 1
        return false
      end

      entry = entry_for(as)
      as.instance_variable_set(:@known_failure_entry, entry)
      @registered << entry
      if @mode == :check && @known.key?(entry.key)
        @skipped << entry
        return false
      end
      true
    end

    def record_failure as
      entry = as.instance_variable_get(:@known_failure_entry)
      @lock.synchronize { @failed << entry }
    end

    # Entries for files this run didn't load are kept, so recording one file leaves
    # the others' alone.
    def write_list
      ran = @registered.map(&:path).uniq
      kept = @known.reject { |key, _| ran.include?(key[/\A[^:]+/]) }.map { |key, where| "#{key} #{where}" }
      lines = kept + @failed.sort_by { |e| [e.path, e.lineno] }.map { |e| "#{e.key} #{e.path}:#{e.lineno}" }
      lines.sort_by! { |l| l.split(" ", 2)[1].split(":").then { |f, n| [f, n.to_i] } }
      File.write(KNOWN_FAILURES, <<~HEADER + lines.join("\n") + "\n")
        # Bootstrap-test assertions zruby is known to fail. Regenerate with
        # `zig build btest -- --record`; see tool/btest/main.rb.
      HEADER
    end
  end
end

mode = :check
mode = :record if ARGV.delete("--record")
mode = :all if ARGV.delete("--all")
KnownFailures.setup(mode)

unless ARGV.any? { |a| a.start_with?("--ruby=") }
  ARGV.unshift("--ruby=#{File.join(ROOT, "zig-out/bin/zruby")} run")
end

files = ARGV.reject { |a| a.start_with?("-") }
if files.empty?
  files = Dir.glob(File.join(BTEST_DIR, "test_*.rb")).sort.reject { |f| SKIPPED_FILES.key?(File.basename(f)) }
  ARGV.concat(files)
end

# The runner is a script that ends by running itself. Load it without that last line
# so the hooks can go in first.
runner = File.join(BTEST_DIR, "runner.rb")
source = File.read(runner)
source.sub!(/^exit main\s*\z/, "") or abort "#{runner} no longer ends in `exit main`"
TOPLEVEL_BINDING.eval(source, runner, 1)

class Assertion
  class << self
    prepend(Module.new do
      def add as
        super if KnownFailures.register(as)
      end
    end)
  end

  prepend(Module.new do
    def show_error(*)
      KnownFailures.record_failure(self)
      super
    end
  end)
end

ok = main

known = KnownFailures.known
failed = KnownFailures.failed
$stderr.puts "#{KnownFailures.yarv_only} YARV-only assertions skipped" if KnownFailures.yarv_only > 0
case mode
when :record
  KnownFailures.write_list
  $stderr.puts "Recorded #{failed.size} known failures in #{KNOWN_FAILURES.delete_prefix(ROOT + "/")}"
  ok = true
when :check
  $stderr.puts "#{KnownFailures.skipped.size} known failures skipped" unless KnownFailures.skipped.empty?
  $stderr.puts "#{failed.size} new failures (not in the known-failures list)" unless failed.empty?
when :all
  # Only an assertion that ran can have been fixed.
  fixed = (KnownFailures.registered.map(&:key) & known.keys) - failed.map(&:key)
  new_failures = failed.reject { |e| known.key?(e.key) }
  unless fixed.empty?
    $stderr.puts "#{fixed.size} known failures pass now:"
    fixed.each { |k| $stderr.puts "  #{k} #{known[k]}" }
  end
  $stderr.puts "#{new_failures.size} new failures (not in the known-failures list)" unless new_failures.empty?
  ok = new_failures.empty?
end

exit ok
