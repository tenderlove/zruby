require_relative "../../helper"
require "timeout"

class TestIOFlush < ZRuby::TestCase
  # The pipe has no room for all of the buffer, so the first flush only writes a part.
  def test_flushing_again_after_an_interrupted_flush
    reader, writer = IO.pipe
    first = +""
    loop do
      chunk = "-" * 1024
      first << chunk[0, writer.write_nonblock(chunk)]
    rescue IO::WaitWritable
      break
    end
    first = first.byteslice(reader.read(4096).size..)
    writer.sync = false
    second = (1..1_600).map { |i| i.to_s.rjust(5) }.join
    writer.write second
    assert_raise(Timeout::Error) { Timeout.timeout(0.05) { writer.flush } }
    output = Thread.new { reader.read }
    writer.close
    assert_equal true, first + second == output.value
  end
end
