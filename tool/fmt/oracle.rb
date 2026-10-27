# Damage Rails files, then fix them with both `rubocop -A` (the profile's config,
# only the cops zruby fmt implements: cops_PROFILE.txt) and `zruby fmt`, and
# report where the two disagree, and whether RuboCop finds anything wrong with
# ours where they do. RuboCop is a black box here: never port its source.
#   PROFILE=core|omakase|standard ruby oracle.rb KIND [LIMIT]
# KIND is a mutation from mutate_lib.rb, or `none`. Run check_rails.sh first
# (it writes the file list). Needs Ruby master, rubocop, rubocop-rails,
# rubocop-performance, rubocop-minitest, rubocop-packaging, rubocop-md and
# rubocop-rails-omakase.
require "prism"
require "open3"
require "fileutils"
load File.join(__dir__, "mutate_lib.rb")

RAILS = File.expand_path("~/git/rails")
ZRUBY = File.expand_path("../../zig-out/bin/zruby", __dir__)
kind = ARGV[0]
limit = (ARGV[1] || 400).to_i
PROFILE = ENV.fetch("PROFILE", "core")
cops = File.read(File.join(__dir__, "cops_#{PROFILE}.txt")).strip
FLAG = { "core" => "--rails-core", "omakase" => "--rails", "standard" => nil }.fetch(PROFILE)
OUT = File.join(ENV.fetch("TMPDIR", "/tmp"), "zruby-fmt")
work = File.join(OUT, "oracle_#{PROFILE}_#{kind}")
FileUtils.rm_rf(work)
FileUtils.mkdir_p(work)
# Outside the repo RuboCop can't read the Ruby version from the gemspec.
config = case PROFILE
when "core" then File.join(RAILS, ".rubocop.yml")
when "omakase" then `gem contents rubocop-rails-omakase`.lines.map(&:strip).find { |l| l.end_with?("rubocop.yml") }
else File.expand_path("~/git/standard/config/base.yml")
end
FileUtils.cp(config, File.join(work, "rails.yml"))
File.write(File.join(work, ".rubocop.yml"), "inherit_from: rails.yml

AllCops:
  TargetRubyVersion: 3.4
")

files = File.readlines(File.join(OUT, "rails_all.txt"), chomp: true)
files = files.each_slice([files.size / limit, 1].max).map(&:first)
# The Rails checkout moves on; a file it dropped since the list was written
# is skipped.
files = files.select { |f| File.exist?(File.join(RAILS, f)) }
mutated = {}
Dir.chdir(RAILS) do
  files.each do |f|
    src = File.read(f)
    m = kind == "none" ? src : apply_mutation(kind, src)
    next if m == src && kind != "none"
    b = Prism.parse(src)
    a = Prism.parse(m)
    next unless a.success? && shape(a.value) == shape(b.value)
    mutated[f] = m
  end
end
mutated.each do |f, m|
  path = File.join(work, f)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, m)
end
Dir.chdir(work) do
  out, _ = Open3.capture2e("rubocop", "--only", cops, "-A", "--format", "quiet", *mutated.keys)
end
bad = 0
mutated.each do |f, m|
  rubo = File.read(File.join(work, f))
  ours, _ = Open3.capture2(ZRUBY, "fmt", *FLAG, stdin_data: m)
  next if ours == rubo
  bad += 1
  File.write(File.join(work, "#{f}.zruby"), ours)
  File.write(File.join(work, "#{f}.mutated"), m)
  if bad <= 3
    puts "== #{f}"
    puts `diff -U1 #{File.join(work, f)} #{File.join(work, f)}.zruby | head -20`
  end
end
# A disagreement where RuboCop finds nothing wrong with our output is a
# different-but-clean fix, not a bug.
ours = Dir.glob(File.join(work, "**", "*.rb.zruby"))
clean = 0
unless ours.empty?
  ours.each { |z| File.write(z.sub(/\.zruby\z/, ".ours.rb"), File.read(z)) }
  Dir.chdir(work) do
    json, _ = Open3.capture2("rubocop", "--only", cops, "--format", "json", *ours.map { |z| z.sub(/\.zruby\z/, ".ours.rb").delete_prefix(work + "/") })
    require "json"
    JSON.parse(json)["files"].each do |f|
      if f["offenses"].empty?
        clean += 1
      else
        puts "not clean: #{f["path"]}: #{f["offenses"].map { |o| "#{o["cop_name"]}@#{o["location"]["line"]}" }.uniq.first(5).join(" ")}"
      end
    end
  end
end
puts "#{PROFILE} #{kind}: #{mutated.size} mutated files, #{bad} disagree with rubocop (#{clean} of those rubocop-clean)"
