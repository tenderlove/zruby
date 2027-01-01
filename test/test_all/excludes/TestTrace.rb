exclude :test_trace, "NoMethodError: undefined method 'trace_var' for an instance of TestTrace"
exclude :test_trace_break, "NoMethodError: undefined method 'add_trace_func' for an instance of Thread"
exclude :test_trace_proc_that_raises_exception, "NoMethodError: undefined method 'untrace_var' for an instance of TestTrace"
exclude :test_trace_string, "NoMethodError: undefined method 'untrace_var' for an instance of TestTrace"
