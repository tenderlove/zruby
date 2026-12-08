# frozen_string_literal: true

def IO.default_console_size
  lines = ENV["LINES"].to_i
  columns = ENV["COLUMNS"].to_i
  [
    lines.positive? ? lines : 25,
    columns.positive? ? columns : 80,
  ]
end

begin
  require "io/console"
rescue LoadError
  class << IO
    alias console_size default_console_size
  end
else
  def IO.console_size
    con = console
    con ? con.winsize : default_console_size
  rescue SystemCallError, NoMethodError
    default_console_size
  end
end
