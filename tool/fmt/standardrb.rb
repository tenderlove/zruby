# Compare `zruby fmt` with `standardrb --fix` on Rails files: how many come out
# the same, and which cops standardrb still finds in ours (what we're missing).
#   [REUSE=1] [ROOT=dir [NAME=name]] ruby standardrb.rb [LIMIT]
# REUSE=1 keeps standardrb's side from the last run with the same LIMIT and
# ROOT. ROOT compares every .rb file under another directory instead, its
# results kept under its basename or NAME. For Rails, run check_rails.sh
# first (it writes the file list). Needs Ruby master and the standard gem.
require "fileutils"
require "json"
require "open3"
require "rubocop"

RAILS = File.expand_path(ENV.fetch("ROOT", "~/git/rails"))
ZRUBY = File.expand_path("../../zig-out/bin/zruby", __dir__)
OUT = File.join(ENV.fetch("TMPDIR", "/tmp"), "zruby-fmt")
limit = (ARGV[0] || 300).to_i
suffix = ENV["ROOT"] ? "_" + ENV.fetch("NAME", File.basename(RAILS)) : ""
theirs = File.join(OUT, "standardrb_theirs#{suffix}")
ours = File.join(OUT, "standardrb_ours#{suffix}")
reuse = ENV["REUSE"] && File.exist?(File.join(theirs, ".limit")) && File.read(File.join(theirs, ".limit")) == limit.to_s
FileUtils.rm_rf(reuse ? [ours] : [theirs, ours])

files = if ENV["ROOT"]
  Dir.chdir(RAILS) { Dir.glob("**/*.rb").sort }
else
  File.readlines(File.join(OUT, "rails_all.txt"), chomp: true)
end
files = files.each_slice([files.size / limit, 1].max).map(&:first)
# The Rails checkout moves on; a file it dropped since the list was written
# is skipped.
files = files.select { |f| File.exist?(File.join(RAILS, f)) }
files.each do |f|
  src = File.read(File.join(RAILS, f))
  (reuse ? [ours] : [theirs, ours]).each do |dir|
    FileUtils.mkdir_p(File.dirname(File.join(dir, f)))
    File.write(File.join(dir, f), src)
  end
end
unless reuse
  Dir.chdir(theirs) { Open3.capture2e("standardrb", "--fix", *files) }
  File.write(File.join(theirs, ".limit"), limit.to_s)
end
Dir.chdir(ours) { Open3.capture2e(ZRUBY, "fmt", "-w", *files) }

same = files.count { |f| File.read(File.join(theirs, f)) == File.read(File.join(ours, f)) }
puts "#{same} of #{files.size} files match standardrb --fix"

# `--fix` applies only safe corrections: skip the cops RuboCop or Standard
# mark unsafe.
require "yaml"
std = YAML.unsafe_load_file(File.expand_path("~/git/standard/config/base.yml"))
dflt = YAML.unsafe_load_file(File.join(Gem.loaded_specs["rubocop"].full_gem_path, "config/default.yml"))
unsafe = ->(cop) {
  c = (dflt[cop] || {}).merge(std[cop] || {})
  c["Safe"] == false || c["SafeAutoCorrect"] == false
}
# What standardrb still finds in a tree, by cop: in its own output, those are
# what --fix leaves; in ours, the rest is what we miss.
def offenses(dir, files, unsafe)
  json, _ = Dir.chdir(dir) { Open3.capture2("standardrb", "--format", "json", *files) }
  counts = Hash.new(0)
  where = Hash.new { |h, k| h[k] = [] }
  JSON.parse(json)["files"].each do |f|
    f["offenses"].each do |o|
      next unless o["correctable"]
      next if unsafe.(o["cop_name"])
      counts[o["cop_name"]] += 1
      where[o["cop_name"]] << "#{f["path"]}:#{o["location"]["line"]}" if where[o["cop_name"]].size < 2
    end
  end
  [counts, where]
end
counts, where = offenses(ours, files, unsafe)
left_file = File.join(theirs, ".left.json")
left = if reuse && File.exist?(left_file)
  JSON.parse(File.read(left_file))
else
  offenses(theirs, files, unsafe)[0].tap { File.write(left_file, JSON.dump(_1)) }
end
puts "correctable offenses left in ours, beyond what standardrb --fix leaves:"
counts.map { |cop, n| [cop, n - left.fetch(cop, 0)] }.select { _2 > 0 }.sort_by { -_2 }.each do |cop, n|
  puts format("%6d  %-45s %s", n, cop, where[cop].join(" "))
end
