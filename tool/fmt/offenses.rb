# Where standardrb still finds COP in our output from the last standardrb.rb
# run, with its message and the line.
#   ruby offenses.rb COP [LIMIT]
require "json"
require "open3"

OUT = File.join(ENV.fetch("TMPDIR", "/tmp"), "zruby-fmt")
ours = File.join(OUT, "standardrb_ours")
cop = ARGV.fetch(0)
limit = (ARGV[1] || 40).to_i
files = Dir.chdir(ours) { Dir.glob("**/*.rb") }
json, _ = Dir.chdir(ours) { Open3.capture2("standardrb", "--format", "json", "--only", cop, *files) }
shown = 0
JSON.parse(json)["files"].each do |f|
  lines = File.readlines(File.join(ours, f["path"]))
  f["offenses"].each do |o|
    break if shown >= limit
    l = o["location"]["line"]
    puts "#{f["path"]}:#{l}: #{o["message"][0, 60]}"
    puts "    #{lines[l - 1].strip[0, 120]}"
    shown += 1
  end
end
