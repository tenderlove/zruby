# ZRuby

A Ruby implementation written in [Zig](https://ziglang.org), built on the [Prism parser](https://github.com/ruby/prism), and [MMTk garbage collector](https://www.mmtk.io).

## Description

ZRuby is a Ruby implementation written in Zig.
ZRuby targets Ruby master (currently 4.2).
It uses [MMTk](https://www.mmtk.io) for the GC implementation and [Prism](https://github.com/ruby/prism) as the parser.
The object relationships and internals are very similar to CRuby.
The virtual machine uses registers and a register transfer language.

The compiler is an optimizing compiler, so it takes more liberties with Ruby than CRuby's YARV compiler.

I initially wrote ZRuby as a way to play with compiler techniques before implementing them in ZJIT.
But working with Ruby and Zig together made me wonder how far I could take the project.
My goal now is to write a Ruby implementation in Zig that makes language level trade-offs: trading language features for speed or ease of implementation.
Don't expect ZRuby to be 100% compatible with CRuby.
Expect it to be VERY compatible with commonly used code and idioms, and incompatible with rarely used features.

ZRuby is slower than CRuby today, but the goal is high speed on large Ruby applications — combining ahead-of-time (AOT) compilation over large compilation units with a speculative JIT for dynamic code.

## Roadmap

### Where ZRuby is today

ZRuby already runs a substantial subset of Ruby 4.2:

* **Compiler & VM**: Prism AST to SSA HIR with type lattice, constant folding, linear-scan register allocation, LIR, a register bytecode interpreter, and an LIR-to-HIR lifter.
* **Memory & Concurrency**: Two moving garbage collectors (a Zig semi-space collector for testing and [MMTk](https://www.mmtk.io)), green threads with non-blocking IO (kqueue/epoll), and Ractors for true CPU parallelism.
* **Static Guarantees**: Enforced RBS type annotations (methods, instance variables, and generic `Array`/`Hash`/`Set`), sealed builtins, and `# @frozen` / `# @final` directives on methods and classes.
* **Extensions & Tooling**: Experimental C extension support (`ruby.h` + `mkmf`), built-in `zruby fmt` formatter, and a sampling profiler (`zruby profile`) with Firefox Profiler export.
* **Test Coverage**: CRuby's bootstrap suite (`btest`) passes with 7 known failures, and ~2,970 of ~3,790 `ruby/spec` files run in CI.

### Phase 1: Compatibility for large Ruby applications

Get real-world Ruby applications, gems, and test suites running reliably:

* Burn down remaining `ruby/spec` failures and exclusions ([#2](https://github.com/tenderlove/zruby/issues/2)) and stand up CRuby's `test-all` harness ([#12](https://github.com/tenderlove/zruby/issues/12)).
* Implement pattern matching ([#3](https://github.com/tenderlove/zruby/issues/3)) and clear the remaining compiler `NotImplemented` tail ([#6](https://github.com/tenderlove/zruby/issues/6)).
* Finish remaining CRuby default gems — `json` over `ZRuby::JSON`, `psych`, pure-Ruby `strscan` via `Regexp#match_at` ([#4](https://github.com/tenderlove/zruby/issues/4)), `etc`, `io-console`, `io-wait` ([#5](https://github.com/tenderlove/zruby/issues/5)).
* Close core runtime gaps: wide re-entrant native calls ([#7](https://github.com/tenderlove/zruby/issues/7)), `$~` across escaped nested blocks ([#8](https://github.com/tenderlove/zruby/issues/8)), and `ObjectSpace` ([#10](https://github.com/tenderlove/zruby/issues/10)).

### Phase 2: Optimizing compiler

Build out the middle-end optimizations that both AOT and JIT code generation depend on:

* Method and block inlining over lifted HIR ([#16](https://github.com/tenderlove/zruby/issues/16)) and Global Value Numbering ([#17](https://github.com/tenderlove/zruby/issues/17)).
* Richer type information: exact class facts and lazy-bound `@final` calls ([#13](https://github.com/tenderlove/zruby/issues/13)) plus implicit shape-based instance variable type tracking ([#14](https://github.com/tenderlove/zruby/issues/14)).
* Keep captured locals out of heap environments inside loops ([#15](https://github.com/tenderlove/zruby/issues/15)).
* IR/LIR infrastructure improvements: operand pool ([#18](https://github.com/tenderlove/zruby/issues/18)) and real basic blocks in LIR ([#19](https://github.com/tenderlove/zruby/issues/19)).

### Phase 3: Large compilation units, AOT, and speculative JIT

Move from single-method bytecode interpretation to native code generation optimized for large Ruby apps:

* **Large compilation units / closed-world compilation** ([#22](https://github.com/tenderlove/zruby/issues/22)): Compile an entire gem or a whole application as a single compilation unit, enabling cross-file inlining, devirtualization, and whole-hierarchy optimization across closed boundaries.
* **Ahead-of-Time (AOT) compilation** ([#25](https://github.com/tenderlove/zruby/issues/25)): Compile closed, statically-known, and typed code directly to native machine code (or precompiled ISeqs) ahead of execution, paired with an ISeq compile cache ([#20](https://github.com/tenderlove/zruby/issues/20)) and stand-alone binary distribution ([#21](https://github.com/tenderlove/zruby/issues/21)).
* **Speculative JIT** ([#26](https://github.com/tenderlove/zruby/issues/26)): Compile dynamic and unannotated code that remains interpreted at runtime using profiling feedback and speculation, targeting maximum steady-state throughput rather than minimal memory footprint.

### Phase 4: Ecosystem & runtime polish

* Native, compiler-aware FFI (`ZRuby::FFI`) so Ruby can call C libraries directly without C-extension wrapper overhead ([#23](https://github.com/tenderlove/zruby/issues/23)).
* Public `ZRuby::Types.of` runtime type introspection returning real classes ([#24](https://github.com/tenderlove/zruby/issues/24)).
* Non-blocking long regular expression matches so slow regexps don't starve other green threads in the same Ractor ([#9](https://github.com/tenderlove/zruby/issues/9)).

## Getting Started

### Requirements

* [Zig](https://ziglang.org/download/) master.  ZRuby tracks Zig's development branch, so a tagged release probably won't work.
* Ruby, to generate the Prism templates at build time.
* Rust and cargo, but only if you want the MMTk collector.

ZRuby is developed on macOS (arm64), and CI also runs on x86_64 Linux.
Other platforms probably don't work yet.

### Building

```
$ git clone --recursive https://github.com/tenderlove/zruby.git
$ cd zruby
$ zig build -Doptimize=ReleaseFast
```

If you already cloned without `--recursive`, run `git submodule update --recursive --init`.

The binary ends up in `zig-out/bin/zruby`.

#### Build options

| Flag | Description |
|---|---|
| `-Doptimize=ReleaseFast` / `ReleaseSafe` | Optimization mode (`ReleaseSafe` is recommended for development and tests; `Debug` is much slower at boot). |
| `-Dgc=mmtk` | Build with the [MMTk](https://www.mmtk.io) collector instead of the default Zig semi-space collector (runs `cargo build --release` in `mmtk-zruby`). |
| `-Dgc-stress` | Trigger a moving collection on every allocation (Zig collector); used to catch GC rooting bugs. |
| `-Dgc-verify-barriers` | Assert that no reference slot is overwritten without a write barrier (Zig collector). |
| `-Dlift-round-trip` | Lift every compiled ISeq from LIR back to HIR and re-lower it, verifying the lifter. |

### Running Tests

I recommend running unit tests like this:

```
$ zig build test -Doptimize=ReleaseSafe
```

Boot allocates a lot of Ruby objects, so Debug builds make the tests several times slower.
To run a subset of unit tests, pass `-Dtest-filter`:

```
$ zig build test -Doptimize=ReleaseSafe -Dtest-filter='substring of test name'
```

ZRuby's own Ruby-level tests live in `test/ruby`, one `test_*.rb` file per area, written against the small runner in `test/ruby/helper.rb`:

```
$ zig build rtest -Doptimize=ReleaseSafe
```

Each file is its own build step, so files run in parallel, and a passing file isn't rerun until it or ZRuby changes.
A passing run prints nothing. `-Drtest-filter='substring of path'` picks files, and `-Drtest-name=test_name` (or `-Drtest-name=/pattern/`) picks tests.
To run one file directly, use `zig-out/bin/zruby run test/ruby/core/numeric/test_to_s.rb -n test_name`.

CRuby's bootstrap tests run against ZRuby too, from the `test/cruby` submodule:

```
$ zig build btest -Doptimize=ReleaseSafe
```

Assertions listed in `test/btest/known_failures.txt` are skipped, so the step fails only on a new failure.
`zig build btest -- --all` also runs the known failures and lists the ones that pass now, and `-- --record` rewrites the list.

So do the core tests from CRuby's `test-all`, a file at a time:

```
$ zig build test-all -Doptimize=ReleaseSafe
$ zig build test-all -Doptimize=ReleaseSafe -- test/cruby/test/ruby/test_struct.rb
```

Tests that are known to fail are excluded by the files in `test/test_all/excludes`, one per test class, and `test/test_all/unsupported_files.txt` lists the files that can't be loaded yet.
`-- --all` runs the excluded tests too and lists the ones that pass now, and `-- --record` rewrites the lists. Both take files as well.

Ruby specs (`spec/ruby`, run via `spec/mspec`) can be run individually or as the full CI suite:

```
$ zig build spec -Doptimize=ReleaseSafe -- spec/ruby/language/and_spec.rb
$ zig build spec-ci -Doptimize=ReleaseSafe
```

`spec-ci` skips the examples tagged in `spec/tags`.
When a change makes an example tagged `fails` pass, its tag has to go, and CI checks that with:

```
$ zig build spec-stale -Doptimize=ReleaseSafe
```

`zig build spec-stale -- --delete` deletes the stale tags for you.
Tags with a reason, like `fails(reason):`, are left alone.

## Running Code

`zruby` runs code like `ruby` does:

```
$ zruby file.rb
$ zruby -e 'puts :hi'
```

Common execution flags (accepted by both `zruby` and `zruby run`):

* `-e`, `--eval <str>`: Execute Ruby code (may be repeated).
* `-r <lib>`: Require a library before running (may be repeated).
* `-I <dir>`: Add colon-delimited directories to `$LOAD_PATH` (may be repeated).
* `-c`, `--check`: Compile and check syntax only (`Syntax OK`).
* `-n`: Run the program once for each line read by `gets`, as `while gets; ...; end`.
* `-p`: Like `-n`, and print `$_` after each pass.
* `-v`, `--verbose`: Print the version banner and set `$VERBOSE = true`.
* `-W0` / `-W1` / `-W2`: Set warning level (`$VERBOSE`).
* `--enable-frozen-string-literal` / `--disable-frozen-string-literal`: Control default string literal mutability when no magic comment is present.

ZRuby also has subcommands:

* `zruby run`: Run a file or `-e` script (same flags as above).
* `zruby compile`: Inspect the parser, IR, register allocation, and bytecode:
  * `--parse`: Print the Prism AST and exit.
  * `--hir`: Print the high-level IR (HIR).
  * `--lir`: Print the low-level IR (LIR) disassembled from the encoded ISeq.
  * `--cfg ascii` / `--cfg iongraph`: Print the HIR CFG as ASCII or [IONGraph](https://mozilla-spidermonkey.github.io/iongraph/) JSON.
  * `--types`, `--memory-ssa`, `--origins`: Annotate `--hir` / `--cfg ascii` with inferred types, MemorySSA, or source positions.
  * `--live-ranges`: Show HIR CFG with live-range columns.
  * `--regalloc <NUM>`: Allocate `<NUM>` registers and show the assignments.
* `zruby profile`: Run a script under the built-in sampling profiler:
  * `--open`: Serve the captured profile to the Firefox Profiler and open it in your browser.
  * `-o`, `--out <file>`: Write a Firefox Profiler JSON profile to disk instead of printing a text table.
  * `-i`, `--interval <us>`: Microseconds between samples (default `1000`).
  * `-n`, `--top <count>`: Rows in the printed table (default `20`).
  * You can also control profiling from Ruby via `ZRuby::Profiler.start`, `ZRuby::Profiler.stop`, and `ZRuby::Profiler.run(out: "profile.json") { ... }`.
* `zruby fmt`: Format Ruby code (see below).
* `zruby install`, `zruby add` and `zruby exec`: Manage gems and run their executables (see below).

## Gems

RubyGems and Bundler are built in to the `zruby` binary:

```
$ zruby install          # install the gems in the Gemfile, like `bundle install`
$ zruby install sqlite3  # install a gem, like `gem install sqlite3`
$ zruby add sqlite3      # add a gem to the Gemfile, like `bundle add sqlite3`
$ zruby exec rake test   # run a gem's executable
```

With `zruby install`, options for a gem go after its name: `zruby install rake --no-document`.

Gems are installed in `$XDG_DATA_HOME/gem/zruby/4.2.0` (`~/.local/share/gem/zruby/4.2.0` if `XDG_DATA_HOME` isn't set).
Set `GEM_HOME` to install them somewhere else.

`zruby exec` uses the gems in your Gemfile if there is one, and all installed gems if there isn't.
Pass `--no-gemfile` before the command to ignore the Gemfile.
If no gem has the executable, it runs the command from your `PATH`.
`ruby` always means ZRuby, and so does a `ruby` shebang in a script it finds.

`gem` and `bundle` run without loading the Gemfile's gems, so the rest of their commands work too:

```
$ zruby exec gem list
$ zruby exec bundle update
```

A few gems choose how to behave by `RUBY_ENGINE` and take a broken path on an engine they don't know.
ZRuby patches those as they load instead of changing `RUBY_ENGINE`.
See [docs/gem-patches.md](docs/gem-patches.md) for how that works, which gems are patched, and how to add one.

## Formatting Code

ZRuby ships with a code formatter.  By default the formatter uses [Standard](https://github.com/standardrb/standard) rules.

You can format your code like this:

```
$ zruby fmt .
```

Useful formatter flags include `-n`/`--dry-run` (print formatted output without modifying files), `--check` (exit 1 if any file would change), and `--verify` (re-parse output to verify AST preservation).

If you're working in a Rails codebase, and you want to use the [Rails Omakase rules](https://github.com/rails/rubocop-rails-omakase), add the `--rails` flag:

```
$ zruby fmt --rails .
```

If you're working in Rails itself:

```
$ zruby fmt --rails-core .
```

If you're me (@tenderlove), or you like Seattle style:

```
$ zruby fmt --tlo .
```

## Incompatibilities with CRuby

ZRuby is meant to be "mostly compatible" with CRuby.
The idea is to maximize "bang for your buck" changes.
Any incompatibilities will be justified by improvements to performance or security, and will hopefully be small enough as to not impact "normal" code.
Below is a non-exhaustive list of incompatibilities.

### No calling aliases of eval / binding

ZRuby doesn't allow you to call aliases of `eval` or `binding`.
For example the following code gives you an error:

```ruby
class Foo
  alias my_eval eval

  def hi
    my_eval("puts :hi") # boom
  end
end

Foo.new.hi
```

Since users aren't allowed to call aliases of `eval`, ZRuby can make optimizations on local variables that CRuby cannot.

Similarly, `Proc#binding` sees the snapshot of uncaptured locals captured when the proc was created; writes through `Proc#binding` (such as `local_variable_set`) or writes in the defining scope after the proc was created do not sync with uncaptured SSA local variables.

### `TOPLEVEL_BINDING` only has locals when the main script uses it

`TOPLEVEL_BINDING` can see the main script's local variables only if the main script itself mentions `TOPLEVEL_BINDING`.
Otherwise the compiler keeps those locals in registers, and a library that reads them through `TOPLEVEL_BINDING` won't find them:

```ruby
# lib.rb
def main_locals = TOPLEVEL_BINDING.local_variables

# main.rb
require_relative "lib"
x = 1
p main_locals # CRuby: [:x], ZRuby: []
```

### `$~` is a local variable

ZRuby treats `$~` as a hidden local variable of the method that uses it, and
`$1`, `$&` and the other match globals read from it.

So you can imagine the following code:

```ruby
def check
  "foo" =~ /(o+)/
  $1
end
```

will desugar to something like this:


```ruby
def check
  dollar_tilde = "foo".match(/(o+)/)
  dollar_tilde[1]
end
```

A match data object is only allocated if the method:

* uses `$~`, `$1`, `$&` or another match global, or one of the names `English` gives them, like `$LAST_MATCH_INFO`,
* matches a regular expression with named captures (`/(?<word>\w+)/ =~ s`),
* calls `Regexp.last_match`, or
* calls `eval`, `instance_eval`, `class_eval`, `module_eval` or `binding`.

Matches made anywhere else skip building the `MatchData`, so `=~` costs about
what `match?` does.  Class bodies and the top level work the same way.

Like any local, it's captured by blocks, including blocks given to a `Thread` or `Fiber`.
In CRuby, `$~` is a thread local, so a block given to a thread gets its own copy
of `$~`, but in ZRuby the block captures `$~` just like a local.

For example, the following code will behave differently on ZRuby vs CRuby:

```ruby
def check
  "foo" =~ /(o+)/
  Thread.new { "bar" =~ /(a)/ }.join
  $1 # CRuby: "oo", ZRuby: "a"
end
```

On ZRuby, the above code will desugar to this:

```ruby
def check
  dollar_tilde = "foo".match(/(o+)/)
  Thread.new { dollar_tilde = "bar".match(/(a)/) }.join
  dollar_tilde[1]
end
```

Aliases and dynamic calls aren't supported, so the following code will return
`nil` on ZRuby where it will return a value on CRuby:

```ruby
def word
  "hi there" =~ /(\w+)/
  Regexp.send(:last_match, 1) # nil
end
```

### Only Binary / UTF-8 strings

ZRuby only allows user code to have references to binary or UTF-8 encoded strings.
If you have a binary string that contains Shift_JIS encoded data, you must transcode it to UTF-8 before using it.

For example:

```ruby
data = socket.read(123) # read binary data from the socket

# We somehow know the data is encoded as Shift_JIS, so we'll decode it to UTF-8
string = data.encode("UTF-8", "Shift_JIS")
```

You can't tag a string with any other encoding, so `force_encoding` only accepts UTF-8 and binary:

```ruby
data.force_encoding("Shift_JIS") # boom, use data.encode("UTF-8", "Shift_JIS")
```

If you open a file with an external encoding, reads are transcoded to UTF-8 and writes are transcoded from it:

```ruby
File.open("sjis.txt", "r:Shift_JIS") do |f|
  f.read.encoding # => #<Encoding:UTF-8>
end

File.open("sjis.txt", "w:Shift_JIS") do |f|
  f.write "こんにちは" # written to the file as Shift_JIS
end
```

### Frozen strings by default

String literals default to frozen.
If you want them to not be frozen, you need to opt in by adding `# frozen_string_literal: false` to the top of your scripts.

`Integer#to_s` and `Float#to_s` (and their `inspect` aliases) also return frozen strings, so ZRuby can hand out cached strings for small integers:

```ruby
3.to_s << "x"         # boom: FrozenError
3.to_s.dup << "x"     # => "3x"
3.to_s.equal?(3.to_s) # => true
```

### Immutable `Time` objects

`Time` objects are frozen by default (and Ractor-shareable unless attached to a non-shareable custom timezone object).
Zone conversion methods such as `Time#utc`, `Time#gmtime`, and `Time#localtime` return a new `Time` instance instead of mutating the receiver in place. `Time#utc` and `Time#gmtime` return `self` when already UTC; `Time#localtime` returns `self` when called without an argument on a local-zone time.

Instances of a subclass of `Time` aren't frozen, so they can have instance variables, and those methods change them in place, as in CRuby.
Once frozen they behave like any other `Time`.

### Removing deprecations

ZRuby doesn't support `ruby2_keywords`.  You can call `ruby2_keywords`, but it doesn't do anything.

ZRuby also doesn't support `set_trace_func`, `trace_var`, or `untrace_var`.

The `/o` regexp flag is accepted but ignored, so `/#{x}/o` is rebuilt every time it runs.

CRuby deprecates non-nil values for the separator globals `$,`, `$;`, `$\` and `$/` (`$-0`), and ignores assignments to `$=`.
ZRuby doesn't support them: `$/` can only be `nil` or `"\n"`, and the others can only be `nil`.
Assigning an unsupported value raises `NotImplementedError`, and a value CRuby rejects, like `$, = 1`, still raises `TypeError`:

```ruby
$, = ", " # boom
[1, 2].join(", ") # => "1, 2"
```

### No unused block warnings

With `-w` or `-W:strict_unused_block`, CRuby warns when you pass a block to a method that never uses it.
ZRuby accepts the `strict_unused_block` warning category, but never gives that warning:

```ruby
def foo = 42
foo { } # CRuby with -w: warning: the block passed to 'Object#foo' defined at -e:1 may be ignored
```

### `TracePoint` sees the program after it was optimized

`TracePoint` costs almost nothing until one is enabled, but it can only report what is still there to run.
A line that does no work of its own, such as one that only names a local variable, has no `:line` event.

Most local variables are kept in registers, where nothing outside of their method can read them.
`TracePoint#binding` works, but using the local variables in it raises `NotImplementedError` unless the method calls `binding` or `eval` itself, or a block uses the variable too.

ZRuby's builtins are reported with `:c_call` and `:c_return`, whether they're written in Zig or in Ruby.
A call the compiler or the interpreter optimized away has no events.
Today that includes `Integer#+`, `Array#[]` and `is_a?`, and more methods, including your own, may join them as ZRuby learns to inline calls:

```ruby
calls = []
TracePoint.new(:c_call) { |t| calls << t.method_id }.enable { 3.is_a?(Integer) }
p calls # CRuby: [:is_a?], ZRuby: []
```

The `:rescue` and `:fiber_switch` events aren't supported.

If `enable` is called from inside a `load`, a `Fiber`, a `Thread`, or a block that a builtin like `sort` or `Hash.new` runs, a method that was already running outside of it isn't traced until its next loop iteration.

### No `$_` outside of `-n` and `-p`

ZRuby doesn't support `$_` in normal programs.
`gets` doesn't set it, `print` with no arguments doesn't print it, and reading or assigning `$_` (or using a bare `/re/` as a condition, which matches against it) is a `SyntaxError`:

```ruby
while gets
  print if /error/ # boom: $_ is only available with -n or -p
end
```

Use the line `gets` returns instead:

```ruby
while line = gets
  print line if line.match?(/error/)
end
```

`$_` still works in one-liners run with `-n` or `-p`, where it's the line the loop read:

```
$ zruby -ne 'print if /error/' < log.txt
```

`$.` is the line number of the last line the current thread read, rather than a process-wide global, so every thread and Ractor has its own.
To get the line number of a particular IO, use `IO#lineno` or `each_line.with_index(1)`.

### RBS comments are enforced

RBS comments (`#: (Integer) -> String`) in your code are enforced.
When possible, RBS types are enforced at compile time, otherwise they will be checked at runtime, and a failed check is a fatal error that can't be rescued.
In CRuby these comments do nothing, so a gem with a wrong annotation works fine there and crashes in ZRuby.
See [Types](#types) for details.

### Builtin methods can't be redefined

Most core methods can't be monkey patched.
I'm starting conservatively and annotating most methods as "not redefinable", but I think this restriction can be loosened.
The reason for disallowing monkey patching is so that the compiler can make optimizations based on assumptions about what will happen at runtime.
For example, ZRuby can do constant folding because it doesn't allow `Integer#+` to be redefined.
See [Monkey Patch Restrictions](#monkey-patch-restrictions).

### C extensions

C extension support is experimental, but working for real extensions compiled with `mkmf`.
Extensions have to be compiled against ZRuby's own `ruby.h`, and extensions built for CRuby won't load.
See [docs/c-extensions.md](docs/c-extensions.md) for the handle design and details.

### A local doesn't keep its object alive after its last use

ZRuby can collect the object in a local as soon as nothing uses that local again, while CRuby usually keeps it until the method returns.
You'd only notice with an object that does something when it's collected, like a `File`, which closes its descriptor:

```ruby
file = File.open("log.txt")
fd = file.fileno
# `file` isn't used after this, so the GC can close it before `spawn` runs
Process.wait spawn("cat", in: fd)
```

A descriptor is just a number, so having one doesn't keep the file open.
If you need the descriptor, use the file again when you're done with it, for example by closing it, or open it with a block:

```ruby
File.open("log.txt") do |file|
  Process.wait spawn("cat", in: file.fileno)
end
```

### `ripper` is built on Prism

`require "ripper"` gives you Prism's translation layer instead of a second parser.
`Ripper.sexp` and the tokens from `Ripper.lex` match CRuby's, but the lexer state on whitespace and comment tokens can be different, and so can the messages for syntax errors.

### Zlib output differs slightly

ZRuby's `zlib` is built on Zig's deflate implementation instead of C zlib.
It's fully interoperable: data compressed by ZRuby decompresses with any zlib, and ZRuby decompresses anything zlib produces.
The compressed bytes just aren't identical to C zlib's, so output sizes and the chunks yielded by `Zlib::Deflate#deflate` can be a little different.

## Architecture

### Interpreter

ZRuby has a bytecode interpreter that uses a stack and registers with an RTL representation for instructions.
When possible, the interpreter tries to emulate a real CPU, so registers are reused between frames (unlike Lua).

The interpreter uses 19 registers (16 allocatable, 3 scratch), all of them are caller saved (at the moment).
I may add callee saved registers at some point, I just haven't bothered for now.

Instructions are fixed width, 64 bit integers.

### Compiler

ZRuby uses Prism to build an AST.
The compiler converts the AST to a high level IR (HIR) in a CFG.
The compiler uses techniques from [the Braun SSA paper](https://c9x.me/compile/bib/braun13cc.pdf) to convert the AST to simplified SSA CFG with a high-level IR.
Optimizations are applied to the high level IR.

Register allocation is an implementation of Wimmer linear scan with lifetime holes and is performed over the HIR.
After registers are allocated, the HIR is converted to LIR and finally encoded for the interpreter.

### Types

The compiler uses a type lattice, along with RBS comments.
Every builtin method has to have an RBS signature (ZRuby won't boot if one is missing), and the compiler trusts them:

```ruby
class Integer
  #: () -> Integer
  def succ
    self + 1
  end
end
```

Methods written in Zig get theirs from an `# @rbs!` block in the class's Ruby file.
`tool/gentypes/main.zig` parses them all at build time, with the C RBS parser from the `rbs` submodule.

Types in your own code are enforced too, at compile time if possible and otherwise at runtime.
A failed check is a fatal error, not an exception, so it can't be rescued.
Code without types behaves like normal Ruby.

```ruby
class Person
  #: () -> String
  def name
    123 # boom
  end
end
```

Core class names like `Integer` and `String` always mean the core class, even inside a namespace that defines its own.
Using one that's shadowed is a fatal error, so qualify yours:

```ruby
module Types
  class Integer
  end

  class Cast
    #: (Types::Integer) -> ::Integer
    def cast(value) = 1 # fine

    #: (Integer) -> nil
    def bad(value) = nil # boom: Types::Integer shadows Integer
  end
end
```

Instance variable types use [Sorbet's RBS comment syntax](https://sorbet.org/docs/rbs-support): a `#:` comment above an `attr_reader`, `attr_writer` or `attr_accessor`, or after an assignment in `initialize`.
They apply to every method in the class, and declaring one twice with different types is an error.

```ruby
class Person
  #: String
  attr_accessor :name

  #: (String, Integer, Symbol) -> void
  def initialize(name, age, role)
    @name = name
    @age = age #: Integer
    @role = role # takes the parameter's type
  end

  def birthday
    @age = "old" # boom
  end
end
```

An instance variable only takes a parameter's type when that assignment is the first write to it, at the top level of `initialize`, and nothing else declares its type.

Arrays and Sets take a type argument, and Hashes take two, which are checked on every store:

```ruby
x = [] #: Array[Integer]
x << "string" # boom

counts = Hash.new(0) #: Hash[String, Integer]
counts["a"] += 1
counts[:b] = 1 # boom

names = Set.new #: Set[Symbol]
names << "string" # boom
```

An Array, Hash or Set bound with type arguments can't have instance variables.

#### Reading declared types

`ZRuby::Types.of` returns the types declared for a method or an object.
For a `Method` or `UnboundMethod`, it returns one Hash per `#:` line, in the order written:

```ruby
class A
  #: (Integer) -> String
  #: (String count, ?k: Symbol) { (Integer) -> void } -> Integer?
  def go x, k: nil
    x.is_a?(Integer) ? x.to_s : x.size
  end
end

ZRuby::Types.of(A.instance_method(:go))
# => [{params: [[:req, :x, Integer]], returns: String},
#     {params: [[:req, :count, String], [:key, :k, Symbol]],
#      returns: #<ZRuby::Types::Union Integer | nil>,
#      block: {required: true, params: [[:req, nil, Integer]], returns: :void}}]
```

Parameters use the kinds `Method#parameters` does.
A parameter the signature doesn't name takes the name of the method's own parameter in the same place.
Builtin methods return their signatures too, and a method with none returns `[]`.

For any other object, it returns the declared instance variable types, including ones its ancestors declare, and what its type parameters are bound to:

```ruby
ZRuby::Types.of(box) # => {ivars: {:@item => Integer}, bound_types: {T: Integer}}
```

A type is a class when it is one.
Otherwise it is a `ZRuby::Types::Union` (`Integer | String`), a `ZRuby::Types::Generic` (`Array[Integer]`) or a `ZRuby::Types::Frozen` (`frozen[String]`), all of which answer `===`.
An RBS keyword, alias, interface or type variable is its name as a Symbol (`:untyped`, `:void`, `:self`, `:int`, `:_ToS`, `:T`), and a constant that isn't defined, or hasn't been autoloaded yet, is `nil`.

### Frozen and Final methods

A method marked `# @frozen` can't be redefined, and one marked `# @final` can't be overridden in a subclass.
`# @final` on a class prevents subclassing it.

```ruby
class Person
  # @frozen
  #: () -> String
  def name = "Aaron"

  # @final
  #: () -> Integer
  def age = 21
end

class Person
  def name = "Bob" # boom!
end

class Neat < Person
  def age = 22 # boom!
end
```

### Monkey Patch Restrictions

Certain builtin methods can't be monkey patched, so that ZRuby can do optimizations CRuby can't:

```ruby
class Integer
  def + _ # boom
    15
  end
end
```

That includes methods a builtin class inherits.
`String` gets `frozen?` from `Kernel`, so you can't define `frozen?` on `String`, on `Object`, `Comparable` or anything else `String` would find it through, or in a module you include or prepend there.
Your own classes, including subclasses of `String`, can define it as usual.

Refinements can add methods to a builtin class, but can't override one that can't be monkey patched.

Any class can define its own `===` class method except `Integer`, `Float`, `String`, `Symbol`, `Array`, `Hash`, `NilClass`, `TrueClass` and `FalseClass`, and the classes they inherit from: `Numeric`, `Object` and `BasicObject`.
The compiler turns `::String === x` into a type test, and uses it to work out the type of `x`.

I'm starting out restrictive, and I'll allow more methods to be overridden as use cases come up.
Builtins that popular libraries patch can be tagged `# @overridable` in `src/builtin`, as `Range#===` and `Range#include?` are.
Your method needs an RBS signature that takes everything the builtin takes and returns nothing the builtin couldn't.
The signature has to be there when the method lands on the class, so prepend a module or use `alias_method`:

```ruby
module RangeInRange
  #: (untyped) -> bool
  def === other
    other.is_a?(Range) ? cover?(other) : super
  end
end

Range.prepend RangeInRange # boom without the signature
```

ZRuby's own library code keeps calling the builtin, and the tag does nothing outside of ZRuby's builtins.

To turn off all of these restrictions (builtin redefinition, `@frozen`/`@final` locks, and RBS type checks), set `ZRUBY_RELAXED=1`.

### GC

ZRuby has two collectors, and both of them move objects.
The default is a simple semi-space copying collector written in Zig, meant for testing.
The real collector is [MMTk](https://www.mmtk.io).
To build with MMTk, do `zig build -Dgc=mmtk`.

### Threads

ZRuby doesn't have a GVL.
Instead, Ruby threads are green threads, and each Ractor runs its threads on a single OS thread.
IO is non-blocking under the hood (kqueue on macOS, epoll on Linux) and calls in to the thread scheduler.
User code looks blocking (so calling `file.read` looks like a blocking operation), but it yields to other threads while it waits.

Ractors are the only way to get true CPU parallelism.

### Regular Expressions

I didn't want to build my own regular expression engine, so ZRuby embeds Onigmo from CRuby.
ZRuby's garbage collector allows objects (including strings) to move, but Onigmo depends on the string buffer being stable.
Because of this, doing a regular expression match in ZRuby will block all green threads on that Ractor.
Eventually I would like to rewrite Onigmo in Zig so that we can make it "movable object aware" and unblock green threads.

## Contributing

Pull requests are only accepted from vouched contributors.
See [CONTRIBUTING.md](CONTRIBUTING.md) for how to get vouched, how changes are reviewed, and the policy on AI-assisted contributions, and please follow the [Code of Conduct](CODE_OF_CONDUCT.md).

## License

ZRuby is licensed under the [Apache License 2.0](LICENSE).
Bundled third-party code (Prism, Onigmo, MMTk, and parts of CRuby) keeps its own license.
