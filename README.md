# ZRuby

A Ruby implementation written in [Zig](https://ziglang.org), built on the [Prism parser](https://github.com/ruby/prism).

## Description

ZRuby is a Ruby implementation written in Zig.
It uses [MMTk](https://www.mmtk.io) for the GC implementation and [Prism](https://github.com/ruby/prism) as the parser.
The object relationships and internals are very similar to CRuby.
The virtual machine uses registers and a register transfer language.

The compiler is an optimizing compiler, so it takes more liberties with Ruby than CRuby's YARV compiler.

I pretty much wrote this so I could mess around with compiler techniques before implementing them in ZJIT.
The goal of this project is to have fun hacking on a Ruby implementation in Zig.
If I can make it faster than CRuby, that's great, but I'm just doing this to have fun and learn things.

## Compiling and Running Tests

ZRuby depends on Ruby to generate Prism templates, so you need a Ruby installation.
A stock Ruby is enough.
MMtk uses Rust, so you need cargo if you want to use the mmtk GC.

I recommend running tests like this:

```
$ zig build test -Doptimize=ReleaseSafe
```

The interpreter boot process will use a Zig allocator when allocating a Ruby object, and since the boot process allocates tons of Ruby objects, running without `-Doptimize=ReleaseSafe` will make the tests extremely slow.

CRuby's bootstrap tests run against ZRuby too, from the `test/cruby` submodule:

```
$ zig build btest -Doptimize=ReleaseSafe
```

Assertions listed in `test/btest/known_failures.txt` are skipped, so the step fails only on a new failure.
`zig build btest -- --all` also runs the known failures and lists the ones that pass now, and `-- --record` rewrites the list.

## Running Code

You can run code with the "run" command like this:

```
$ zig build run -- run -e'puts :hi'
```

ZRuby also has a "compile" command that will output HIR, LIR, and control flow graphs in ASCII or IONGraph (which you can graph [here](https://mozilla-spidermonkey.github.io/iongraph/)).

## Formatting Code

ZRuby ships with a code formatter.  By default the formatter uses [Standard](https://github.com/standardrb/standard) rules.

You can format your code like this:

```
$ zruby fmt .
```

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

## Architecture

### Interpreter

ZRuby has a bytecode interpreter that uses a stack and registers with an RTL representation for instructions.
When possible, the interpreter tries to emulate a real CPU, so registers are reused between frames (unlike Lua).

The interpreter uses 19 registers (16 allocatable, 3 scratch), all of them are caller saved (at the moment).
I may add caller saved registers at some point, I just haven't bothered for now.

Instructions are fixed width, 64 bit integers.

### Compiler

ZRuby uses Prism to build an AST.
The compiler converts the AST to a high level IR (HIR) in a CFG.
The compiler uses techniques from [the Braun SSA paper](https://c9x.me/compile/bib/braun13cc.pdf) to convert the AST to simplified SSA CFG with a high-level IR.
Optimizations are applied to the high level IR.

Register allocation is an implementation of Wimmer linear scan with lifetime holes and is performed over the HIR.
After registers are allocated, the HIR is converted to LIR and finally encoded for the interpreter.

### Types

The compiler uses a type lattice along with type information from RBS comments in the built-in classes.
The built-in code is considered "trusted" and monkey patches are ignored, so it uses RBS types to optimize builtin functions.

```ruby
class Integer
  #: () -> Integer
  def succ
    self + 1
  end
end
```

`tool/gentypes/main.zig` parses them at build time, with the C RBS parser from the `rbs` submodule, and emits the table the lattice uses.

All methods in the builtin classes should have RBS comments.

If you add types to your code, they will be enforced at runtime.
For example, the following code will raise an exception:

```ruby
class Person
  #: () -> String
  def name
    123
  end
end

Person.new.name
```

If you declare parameter types and return types, they will be enforced.
If you don't declare types, then it behaves like normal Ruby and nothing is enforced.

You can specify that certain methods can't be monkeypatched by using `@frozen`.
For example the following code will raise an exception when you try to redefine the `name` method:

```ruby
class Person
  # @frozen
  #: () -> String
  def name
    "Aaron"
  end
end

class Person
  def name # boom!
  end
end
```

You can also specify that subclasses are not allowed to implement certain methods by using the `@final` directive.
For example the following code will raise an exception:

```ruby
class Person
  # @final
  #: () -> String
  def name
    "Aaron"
  end
end

class Neat < Person
  def name # boom
  end
end
```

### Monkey Patch Restrictions

I want to do some optimization that CRuby can't do, so I don't allow certain methods to be monkey patched by default.
For example, `Integer#+` can't be monkey patched:

```ruby
class Integer
  def + _ # boom
    15
  end
end
```

If you really want to redefine built-ins, you can, but you have to pass an environment variable to do so (`ZRUBY_ALLOW_REDEF=1`).

### GC

As mentioned above, there is a dummy GC but also an MMTk integration too.
To build with MMTk, do `zig build -Dgc=mmtk`.

### Regular Expressions

I didn't want to build my own regular expression engine, so ZRuby embeds Onigmo from CRuby.

### Threads

ZRuby doesn't have a GVL.
Instead, it is single threaded and uses green threads.
The plan (it's not fully implemented) is to make all IO operations non-blocking and have them call in to the thread scheduler.
User code will look blocking (so calling `file.read` will look like a blocking operation), but should yield back to the thread scheduler.

When Ractors are supported, they will be the only thing that provides true CPU parallelization.
Until Ractors are implemented, ZRuby will be more like Node.

## Getting started

First, clone this repo, then

```
$ git submodule update --recursive --init
$ zig build test -Doptimize=ReleaseSafe
```
