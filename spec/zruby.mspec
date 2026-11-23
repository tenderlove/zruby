# -*- ruby -*-

class MSpecScript
  set :tags_patterns, [
    [%r(^.*/spec/ruby/), 'spec/tags/'],
    [%r(^spec/ruby/), 'spec/tags/'],
    [/_spec\.rb$/, '_tags.txt'],
  ]

  excluded_file = File.expand_path('excluded_specs.txt', __dir__)
  excluded = File.exist?(excluded_file) ? File.read(excluded_file).split("\n").filter_map { |line|
    next if line.empty? || line.start_with?('#')
    line.split("\t", 2).last
  } : []

  # Deliberate differences from CRuby, tagged `incompatible(reason):`.
  set :ci_xtags, ['incompatible']

  set :ci_files, (
    Dir['spec/ruby/{language,core,library,command_line,security}/**/*_spec.rb'].sort - excluded
  )
end
