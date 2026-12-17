# frozen_string_literal: true

$expect_verbose = false

class IO
  def expect pat, timeout = 9999999
    buf = +""
    e_pat =
      case pat
      when String
        Regexp.new Regexp.escape(pat)
      when Regexp
        pat
      else
        raise TypeError, "unsupported pattern class: #{pat.class}"
      end

    @unusedBuf ||= ""

    result = nil
    while true
      if !@unusedBuf.empty?
        c = @unusedBuf.slice!(0)
      elsif !IO.select([self], nil, nil, timeout) || eof?
        @unusedBuf = buf
        break
      else
        c = getc
      end

      buf << c
      if $expect_verbose
        STDOUT.print c
        STDOUT.flush
      end

      if (mat = e_pat.match(buf))
        result = [buf, *mat.captures]
        break
      end
    end

    if block_given?
      yield result
      nil
    else
      result
    end
  end
end
