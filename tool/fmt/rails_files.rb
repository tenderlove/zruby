# Rails's own Ruby files, minus what its .rubocop.yml excludes.
require "yaml"
Dir.chdir(File.expand_path("~/git/rails"))
excl = YAML.load_file(".rubocop.yml").dig("AllCops", "Exclude")
files = `git ls-files '*.rb'`.split("\n").reject { |f| excl.any? { |g| File.fnmatch?(g, f, File::FNM_PATHNAME | File::FNM_EXTGLOB) } }
puts files
