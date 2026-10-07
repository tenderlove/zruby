module ZRuby
  # The built-in sampling profiler. Every `interval` microseconds a separate OS thread
  # pauses the interpreter and records every thread's stack. The profile is ZRuby's
  # raw JSON; tool/zprof2ff.rb turns it into one the Firefox Profiler opens.
  #
  # One profiler runs at a time, including the one `zruby profile` starts.
  module Profiler
    def self.start(interval: 1000)
      Primitive.rb_profiler_start(interval)
    end

    # Stop the profiler `start` began. Writes the profile to `out` and returns the
    # path, or returns the profile as a String when no `out` is given.
    def self.stop(out: nil)
      json = Primitive.rb_profiler_stop
      return json unless out
      File.open(out, "w") { |f| f.write(json) }
      out
    end

    # Profile the block, then stop as `stop` does. Stops even if the block raises.
    def self.run(out: nil, interval: 1000)
      start(interval: interval)
      done = false
      begin
        yield
        done = true
        stop(out: out)
      ensure
        stop unless done
      end
    end
  end
end
