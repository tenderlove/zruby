require_relative "../../helper"

class TestIOForFd < ZRuby::TestCase
  class Sub < IO; end

  def with_fd
    IO.pipe { |r, _| yield r.fileno }
  end

  def test_path
    with_fd do |fd|
      [IO, File, Sub].each do |klass|
        io = klass.for_fd(fd, path: "/some/path", autoclose: false)
        assert_instance_of klass, io
        assert_equal "/some/path", io.path
        assert_equal "#<#{klass}:/some/path>", io.inspect
      end
      assert_nil IO.for_fd(fd, path: nil, autoclose: false).path
      assert_nil IO.for_fd(fd, autoclose: false).path
    end
  end

  def test_path_is_copied
    with_fd do |fd|
      path = +"/some/path"
      io = IO.for_fd(fd, path: path, autoclose: false)
      path << "/changed"
      assert_equal "/some/path", io.path
    end
  end

  def test_a_wrong_path_leaves_the_descriptor_open
    with_fd do |fd|
      [IO, File].product([:for_fd, :new]).each do |klass, name|
        assert_raise(TypeError) { klass.send(name, fd, path: 1) }
      end
      GC.start
      assert_equal fd, IO.for_fd(fd, autoclose: false).fileno
    end
  end
end
