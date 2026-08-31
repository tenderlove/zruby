# ZRuby

A Ruby implementation written in [Zig](https://ziglang.org), built on the [Prism parser](https://github.com/ruby/prism).

## Description

ZRuby is a Ruby implementation written in Zig.
It uses [MMTk](https://www.mmtk.io) for the GC implementation and [Prism](https://github.com/ruby/prism) as the parser.
The object relationships and internals are very similar to CRuby.
The virtual machine uses registers and a register transfer language.

The compiler is an optimizing compiler, so it takes more liberties with Ruby than CRuby's YARV compiler.

I pretty much wrote this so I could mess around with compiler techniques before implementing them in ZJIT.
