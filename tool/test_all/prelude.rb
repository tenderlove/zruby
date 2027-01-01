# Loaded into zruby ahead of CRuby's test runner. The runner's leak checker walks the
# heap around every test, which zruby can't do yet:
# https://github.com/tenderlove/zruby/issues/10
module ObjectSpace
  def self.each_object(*) = [].each unless respond_to?(:each_object)
end

# The last test named in the output has to be the one that crashed or hung.
$stdout.sync = true
