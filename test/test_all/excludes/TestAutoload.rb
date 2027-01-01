exclude :test_autoload_fork, "Expected [[pid, #<Process::Status: pid exit 1>],"
exclude :test_autoload_parallel_race, "pid exit 1"
exclude :test_autoload_while_checking_another_autoload, "<:b> expected but was"
exclude :test_no_memory_leak, "NoMethodError: undefined method 'split' for nil"
