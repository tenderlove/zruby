#!/usr/bin/env ruby
# frozen_string_literal: true
#
# Converts a ZRuby profile (from `zruby profile` or `ZRuby::Profiler`) into a
# Firefox Profiler processed profile, for https://profiler.firefox.com/.
#
#   ruby tool/zprof2ff/main.rb zruby-profile.json profile.json.gz
#
# The output is gzipped when its name ends in `.gz`; with no output name it goes
# to stdout.
#
# ZRuby writes its own raw format so it can stay put while Firefox's moves; this is
# where the two meet. The raw tables are already named and shaped like Firefox's
# (`stringArray`, `funcTable`, `frameTable`, `stackTable`), but shared by every
# thread, with times in nanoseconds and nothing presentational. This adds the
# rest: categories, per-thread copies of the tables, thread status as sample
# categories, and the GC samples. Modeled on vernier's `Vernier::Output::Firefox`,
# and pinned to the same profile version.
#
# CRuby rather than ZRuby because it needs `json` and `zlib`.

require "json"

class ZProf2FF
  CATEGORIES = [
    { name: "Other", color: "grey" },
    { name: "Ruby", color: "purple" },
    { name: "Kernel", color: "magenta" },
    { name: "cfunc", color: "yellow" },
    { name: "Idle", color: "transparent" },
    { name: "Stalled", color: "transparent" },
    { name: "GC", color: "red" },
  ].freeze
  CATEGORY = CATEGORIES.each_with_index.to_h { |c, i| [c[:name], i] }.freeze

  # What a green thread was doing when sampled, as the category its sample shows
  # in. Nil keeps the category of the stack's own leaf frame.
  STATUS_CATEGORY = {
    "running" => nil,
    "runnable" => "Stalled", # ready, waiting for its turn on the one OS thread
    "blocked" => "Idle",     # joining another thread
    "io_wait" => "Idle",     # parked on the reactor
  }.freeze

  GC_FUNC_NAME = "(garbage collection)"

  def initialize(raw)
    @raw = raw
    @meta = raw.fetch("meta")
    build_tables
  end

  def profile
    threads = @raw.fetch("threads").map { |t| thread(t) }
    attach_gc_samples(threads)
    duration = @meta.fetch("duration_ns") / 1e6

    {
      meta: {
        interval: @meta.fetch("interval_ns") / 1e6,
        startTime: @meta.fetch("start_time_ns") / 1e6,
        endTime: @meta.fetch("start_time_ns") / 1e6 + duration,
        processType: 0,
        product: "#{@meta.fetch("product")} #{@meta.fetch("version")}",
        stackwalk: 1,
        version: 28,
        preprocessedProfileVersion: 48,
        symbolicated: true,
        markerSchema: [],
        sampleUnits: { time: "ms", eventDelay: "ms", threadCPUDelta: "µs" },
        categories: CATEGORIES.map { |c| c.merge(subcategories: ["Other"]) },
        sourceCodeIsNotOnSearchfox: true,
        initialVisibleThreads: threads.each_index.to_a,
        initialSelectedThreads: [threads.index { |t| t[:isMainThread] } || 0],
      },
      libs: [],
      counters: [],
      threads: threads.map { |t| finish_thread(t, duration) },
    }
  end

  private

  # One set of tables for every thread: the raw ones plus a copy of each stack
  # leaf recolored per status category, and a GC frame. Firefox copes with entries
  # a thread never references, so sharing beats splitting them per thread.
  def build_tables
    strings = @raw.fetch("stringArray").dup
    intern = strings.each_with_index.to_h
    intern.default_proc = proc { |h, s| h[s] = (strings << s).size - 1 }

    funcs = @raw.fetch("funcTable")
    func_names = funcs.fetch("name")
    func_files = funcs.fetch("fileName")
    native = func_files.map(&:nil?)
    func_category = func_files.map { |f| file_category(f && strings[f]) }

    frames = @raw.fetch("frameTable")
    frame_func = frames.fetch("func").dup
    frame_line = frames.fetch("line").dup
    frame_category = frame_func.map { |f| func_category[f] }

    stacks = @raw.fetch("stackTable")
    stack_prefix = stacks.fetch("prefix").dup
    stack_frame = stacks.fetch("frame").dup
    stack_category = stack_frame.map { |f| frame_category[f] }

    # A frame shown in another category is a second frame for the same function,
    # and a stack ending in it a second stack.
    recolored_frame = Hash.new do |h, (frame, category)|
      frame_func << frame_func[frame]
      frame_line << frame_line[frame]
      frame_category << category
      h[[frame, category]] = frame_func.size - 1
    end
    @recolored_stack = Hash.new do |h, (stack, category)|
      stack_prefix << stack_prefix[stack]
      stack_frame << recolored_frame[[stack_frame[stack], category]]
      stack_category << category
      h[[stack, category]] = stack_prefix.size - 1
    end

    func_names += [intern[GC_FUNC_NAME]]
    func_files += [nil]
    native += [false]
    frame_func << func_names.size - 1
    frame_line << nil
    frame_category << CATEGORY["GC"]
    stack_prefix << nil
    stack_frame << frame_func.size - 1
    stack_category << CATEGORY["GC"]
    @gc_stack = stack_prefix.size - 1

    native_impl = intern["native"]
    @tables = {
      strings: strings,
      func: {
        name: func_names,
        isJS: native.map(&:!),
        relevantForJS: native.map(&:!),
        resource: [-1] * func_names.size,
        fileName: func_files,
        lineNumber: [nil] * func_names.size,
        columnNumber: [nil] * func_names.size,
        length: func_names.size,
      },
      frame: [frame_func, frame_line, frame_category],
      stack: [stack_prefix, stack_frame, stack_category],
      native_impl: native_impl,
      native: native,
    }
  end

  def file_category(path)
    return CATEGORY["cfunc"] if path.nil?
    return CATEGORY["Kernel"] if path.start_with?("<internal:")
    CATEGORY["Ruby"]
  end

  def thread(raw_thread)
    samples = raw_thread.fetch("samples")
    stacks = samples.fetch("stack").zip(samples.fetch("status")).map do |stack, status|
      category = STATUS_CATEGORY.fetch(status)
      stack && category ? @recolored_stack[[stack, CATEGORY[category]]] : stack
    end
    serial = raw_thread.fetch("serial")
    {
      serial: serial,
      name: serial == 0 ? "main" : "Thread #{serial}",
      isMainThread: raw_thread.fetch("isMainThread"),
      stack: stacks,
      time: samples.fetch("time_ns").map { |t| t / 1e6 },
      status: samples.fetch("status"),
    }
  end

  # A sample that landed in a collection walked nothing, so it is charged to the
  # thread that was running at the sample before it (main if none was).
  def attach_gc_samples(threads)
    running = threads.flat_map do |t|
      t[:time].zip(t[:status]).filter_map { |time, status| [time, t] if status == "running" }
    end.sort_by!(&:first)

    @meta.fetch("gc_time_ns").each do |ns|
      time = ns / 1e6
      before = running.bsearch_index { |(t, _)| t > time }
      before = before ? before - 1 : running.size - 1
      thread = before >= 0 ? running[before][1] : threads.find { |t| t[:isMainThread] } || threads.first
      next unless thread
      at = thread[:time].bsearch_index { |t| t > time } || thread[:time].size
      thread[:time].insert(at, time)
      thread[:stack].insert(at, @gc_stack)
    end
  end

  def finish_thread(t, duration)
    frame_func, frame_line, frame_category = @tables[:frame]
    stack_prefix, stack_frame, stack_category = @tables[:stack]
    native = @tables[:native]
    pid = @meta.fetch("pid", 0)
    {
      name: t[:name],
      processName: "zruby",
      isMainThread: t[:isMainThread],
      processStartupTime: 0,
      processShutdownTime: duration,
      registerTime: 0,
      unregisterTime: duration,
      pausedRanges: [],
      pid: pid.to_s,
      tid: t[:serial],
      samples: {
        stack: t[:stack],
        time: t[:time],
        weight: [1] * t[:stack].size,
        weightType: "samples",
        length: t[:stack].size,
      },
      stackTable: {
        frame: stack_frame,
        category: stack_category,
        subcategory: [0] * stack_frame.size,
        prefix: stack_prefix,
        length: stack_frame.size,
      },
      frameTable: {
        address: [-1] * frame_func.size,
        inlineDepth: [0] * frame_func.size,
        category: frame_category,
        subcategory: [0] * frame_func.size,
        func: frame_func,
        nativeSymbol: [nil] * frame_func.size,
        innerWindowID: [nil] * frame_func.size,
        implementation: frame_func.map { |f| native[f] ? @tables[:native_impl] : nil },
        line: frame_line,
        column: [nil] * frame_func.size,
        length: frame_func.size,
      },
      funcTable: @tables[:func],
      nativeSymbols: {},
      resourceTable: { length: 0, lib: [], name: [], host: [], type: [] },
      markers: { data: [], name: [], startTime: [], endTime: [], phase: [], category: [], length: 0 },
      stringArray: @tables[:strings],
    }
  end
end

if $0 == __FILE__
  input, output = ARGV
  abort "usage: #{$0} ZRUBY_PROFILE.json [OUT.json[.gz]]" unless input

  json = JSON.generate(ZProf2FF.new(JSON.parse(File.read(input))).profile)
  if output.nil?
    $stdout.write(json)
  elsif output.end_with?(".gz")
    require "zlib"
    Zlib::GzipWriter.open(output) { |gz| gz.write(json) }
  else
    File.write(output, json)
  end
end
