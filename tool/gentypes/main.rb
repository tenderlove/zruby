#!/usr/bin/env ruby
# frozen_string_literal: true
#
# Generates the type lattice's return-type table from the RBS annotations in the
# builtin Ruby sources.
#
#   ruby tool/gentypes/main.rb OUT.zig src/builtin/foo.rb ...
#
# Part of the default build; `build.zig` scans `src/builtin` for the inputs and
# hands the output to `src/frontend/type_lattice.zig` as the `rbs_signatures`
# module. Nothing here is committed.
#
# Two annotation forms are read, both rbs-inline's:
#
#   #: () -> Integer          directly above a `def`, one line per overload
#   # @rbs!                   a block of raw RBS members, for methods that are
#   #   def length: () -> Integer   defined in Zig and have no Ruby `def`
#
# Ruby rather than Zig because this parses Ruby: Prism decides which class a
# `def` is in and which comments sit above it, and RBS::Parser decides what a
# method type means. Neither judgement is one to re-litigate with a line
# scanner — a signature silently attached to the wrong class is an unsound
# optimizer table.
#
# This emits the *parsed RBS facts*, not lattice atoms. Mapping a Ruby class
# name to a type atom is `type_lattice.zig`'s business, because which classes
# can be keyed at all is a property of the lattice.

require "prism"
require "rbs"

# A class or module body, and the lines it spans.
Scope = Struct.new(:name, :kind, :range)

# One line of generated RBS, and the builtin source line it came from.
Line = Struct.new(:text, :origin)

class BadAnnotation < StandardError; end

# The annotations in one builtin `.rb`, as RBS member lines grouped by the class
# they belong to.
class Builtin
  def initialize(path)
    @path = path
    result = Prism.parse_file(path)
    unless result.success?
      raise BadAnnotation, "#{path}: #{result.errors.map(&:message).join("; ")}"
    end

    # Comment text with the leading `#` removed, by line. Trailing comments are
    # dropped: they belong to the code on their line, and letting one join the
    # run above a `def` would attach a signature across a statement.
    @comment = {}
    result.comments.each do |c|
      next if c.trailing?
      @comment[c.location.start_line] = c.slice.sub(/\A#/, "")
    end

    @scopes = []
    @defs = {}
    collect(result.value, [])
  end

  # `{ scope_or_nil => [Line, ...] }`, in source order. A nil key is a raw block
  # written outside any class, which goes to the document's top level.
  def members
    out = {}
    comment_runs.each do |run|
      raw = run.index { |line| @comment[line].strip.start_with?("@rbs!") }
      lines = raw ? raw_block(run, raw) : signature(run)
      next if lines.nil?
      scope, texts = lines
      (out[scope] ||= []).concat(texts)
    end
    out
  end

  private

  # Everything after `@rbs!` in the run is RBS as written, belonging to whatever
  # class encloses the block.
  def raw_block(run, at)
    texts = run[(at + 1)..].map { |line| Line.new(@comment[line].strip, origin(line)) }
    return nil if texts.empty?
    [scope_at(run[at]), texts]
  end

  # A run holding `#:` lines describes the `def` on the line after the run. More
  # than one is RBS overloads, which continue with `|`.
  def signature(run)
    types = run.select { |line| @comment[line].strip.start_with?(":") }
    return nil if types.empty?

    target = @defs[run.last + 1]
    if target.nil?
      raise BadAnnotation, "#{origin(types.first)}: `#:` does not sit directly above a `def`"
    end

    texts = types.each_with_index.map do |line, i|
      type = @comment[line].strip[1..].strip
      head = i.zero? ? "def #{target[:name]}: " : "#{" " * "def #{target[:name]}".length}| "
      Line.new("#{head}#{type}", origin(line))
    end
    [target[:scope], texts]
  end

  def collect(node, path)
    case node
    when Prism::ClassNode, Prism::ModuleNode
      name = node.constant_path.slice
      kind = node.is_a?(Prism::ClassNode) ? "class" : "module"
      @scopes << Scope.new((path + [name]).join("::"), kind, node.location.start_line..node.location.end_line)
      node.compact_child_nodes.each { |child| collect(child, path + [name]) }
      return
    when Prism::DefNode
      line = node.location.start_line
      # `def self.foo` is recorded as written so the RBS parser reports it as a
      # singleton and the emit step can say why it dropped it.
      @defs[line] = {
        scope: scope_at(line),
        name: "#{node.receiver.nil? ? "" : "self."}#{node.name}",
      }
    end
    node.compact_child_nodes.each { |child| collect(child, path) }
  end

  # The innermost class or module body containing `line`. Scopes nest, so the
  # deepest match is the one that starts last.
  def scope_at(line)
    @scopes.select { |s| s.range.cover?(line) }.max_by { |s| s.range.first }
  end

  # Comments on consecutive lines, as runs.
  def comment_runs
    @comment.keys.sort.chunk_while { |a, b| b == a + 1 }.to_a
  end

  def origin(line)
    "#{@path}:#{line}"
  end
end

# The RBS document assembled from every builtin, and the map back to the source
# line each of its lines came from, so a parse error cites the annotation rather
# than a synthetic buffer.
class Document
  def initialize
    @scopes = {}
    @toplevel = []
  end

  def add(builtin)
    builtin.members.each do |scope, lines|
      if scope.nil?
        @toplevel.concat(lines)
      else
        (@scopes[scope.name] ||= { kind: scope.kind, lines: [] })[:lines].concat(lines)
      end
    end
  end

  # `[source, origins]` where `origins[n]` is the builtin location of line n+1.
  def render
    out = []
    @toplevel.each { |line| out << line }
    @scopes.each do |name, decl|
      out << Line.new("#{decl[:kind]} #{name}", nil)
      decl[:lines].each { |line| out << Line.new("  #{line.text}", line.origin) }
      out << Line.new("end", nil)
    end
    [out.map(&:text).join("\n") + "\n", out.map(&:origin)]
  end
end

# One overload of one method: what a call site must look like, and what it
# returns.
Signature = Struct.new(:klass, :method, :min_arity, :max_arity, :returns)

# A union's members, flattened to the names RBS spelled. `Integer?` is
# `Integer | nil`, and both arrive here as two leaves.
def return_leaves(type)
  case type
  when RBS::Types::Union then type.types.flat_map { |t| return_leaves(t) }
  when RBS::Types::Optional then return_leaves(type.type) + ["nil"]
  else [type.to_s]
  end
end

# Every instance-method overload the document declares, plus the ones dropped
# and why. A drop is never silent: it lands in the artifact as a comment, so an
# annotation that does nothing is visible without reading this program.
def signatures(decls, path = [])
  found = []
  skipped = []

  decls.each do |decl|
    case decl
    when RBS::AST::Declarations::Class, RBS::AST::Declarations::Module
      name = (path + [decl.name.to_s]).join("::")
      nested_found, nested_skipped = signatures(decl.members, path + [decl.name.to_s])
      found.concat(nested_found)
      skipped.concat(nested_skipped)

      decl.members.each do |member|
        next unless member.is_a?(RBS::AST::Members::MethodDefinition)

        # The lattice keys a rule on the receiver's layout atom, and every class
        # object in the heap shares one — so `Array.new` and `String.new` would
        # be the same key. A singleton rule cannot be tied back to its class.
        if member.kind != :instance
          skipped << "#{name}.#{member.name}: #{member.kind} method, and every class object shares one atom"
          next
        end

        member.overloads.each do |overload|
          func = overload.method_type.type

          # A call site is matched on how many positionals it passes, which says
          # nothing about keywords.
          unless func.required_keywords.empty? && func.optional_keywords.empty? && func.rest_keywords.nil?
            skipped << "#{name}##{member.name}: keyword parameters"
            next
          end

          min = func.required_positionals.length + func.trailing_positionals.length
          max = func.rest_positionals.nil? ? min + func.optional_positionals.length : nil

          found << Signature.new(name, member.name.to_s, min, max, return_leaves(func.return_type))
        end
      end
    end
  end

  [found, skipped]
end

def zig_string(str)
  %("#{str.gsub("\\", "\\\\\\\\").gsub('"', '\\"')}")
end

def emit(signatures, skipped)
  out = +<<~ZIG
    //! The RBS annotations in `src/builtin/*.rb`, parsed. Generated by
    //! `tool/gentypes/main.rb` — edit the annotation, not this file.
    //!
    //! One row per overload of an instance method on an annotated class. Types are
    //! the names RBS spelled, not lattice atoms: `src/frontend/type_lattice.zig`
    //! owns which Ruby classes and which types it can key on, and drops the rest.

    /// What a call must look like for an overload to apply, and what it returns.
    pub const Signature = struct {
        /// Fully qualified Ruby class the method is defined on.
        class: []const u8,
        method: []const u8,
        /// Positional parameters the overload requires.
        min_arity: u8,
        /// Most positionals it accepts, or null for `*rest`.
        max_arity: ?u8,
        /// The return type's union members.
        returns: []const []const u8,
    };

    pub const signatures = [_]Signature{
  ZIG

  signatures.each do |sig|
    returns = sig.returns.map { |r| zig_string(r) }.join(", ")
    out << "    .{ .class = #{zig_string(sig.klass)}, .method = #{zig_string(sig.method)}, " \
           ".min_arity = #{sig.min_arity}, .max_arity = #{sig.max_arity || "null"}, " \
           ".returns = &.{#{returns}} },\n"
  end
  out << "};\n"

  unless skipped.empty?
    out << "\n// Annotations read but not emitted:\n"
    skipped.uniq.each { |note| out << "//   #{note}\n" }
  end

  out
end

out_path, *inputs = ARGV
abort "usage: #{$PROGRAM_NAME} OUT.zig IN.rb..." if out_path.nil?

doc = Document.new
begin
  inputs.each { |path| doc.add(Builtin.new(path)) }
rescue BadAnnotation => e
  abort e.message
end
source, origins = doc.render

buffer = RBS::Buffer.new(name: Pathname("builtin-annotations.rbs"), content: source)
begin
  _, _, decls = RBS::Parser.parse_signature(buffer)
rescue RBS::ParsingError => e
  # RBS reports where it gave up, which can be a line the document generated
  # (a closing `end`) rather than an annotation. The nearest annotation at or
  # above it is the one to blame.
  line = e.location&.start_line || origins.length
  where = origins[0, line].compact.last
  abort "#{where || "builtin annotations"}: #{e.message}"
end

File.write(out_path, emit(*signatures(decls)))
