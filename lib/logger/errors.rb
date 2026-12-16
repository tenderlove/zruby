# frozen_string_literal: true

class Logger
  class Error < RuntimeError; end
  class ShiftingError < Error; end
end
