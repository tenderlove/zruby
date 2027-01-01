exclude :test_coerce, "Expected Exception(TypeError) was raised, but the message doesn't match."
exclude :test_coerced_remainder, "[ArgumentError] exception expected, not #<NoMethodError: undefined method 'negative?' for an inst..."
exclude :test_dummynumeric, "[ArgumentError] exception expected, not #<TypeError: coerce must return [x, y]>."
exclude :test_step, "TypeError expected but nothing was raised."
