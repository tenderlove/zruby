//! Which rules each profile runs. Fixed: there is no configuration beyond the
//! command-line flags.

const Options = @import("fmt.zig").Options;

pub const Rules = struct {
    // Layout
    trailing_whitespace: bool = true,
    final_newline: bool = true,
    space_comma: bool = false,
    space_semicolon: bool = false,
    space_comment: bool = false,
    space_parens: bool = false,
    space_keyword: bool = false,
    space_braces: bool = false,
    space_default: bool = false,
    space_operators: bool = false,
    space_first_arg: bool = false,
    /// `%w[a b]`, `->(x)`, `h[:k]`.
    space_arrays: bool = false,
    /// Inside an array's brackets on one line.
    array_inside: enum { keep, space, no_space } = .keep,
    /// Inside a hash's braces on one line.
    hash_inside: enum { space, no_space } = .space,
    /// Between an empty block's braces.
    empty_block: []const u8 = " ",
    /// `{ |a| a }`: no space inside the pipes, one after.
    block_params: bool = false,
    /// More than one space between tokens becomes one, except before a
    /// trailing comment.
    extra_spacing: bool = false,
    /// `def foo (a)`, `! x`, `a . b`, `a ;`, `%w( a )`, `1 .. 2`, `#{ x }`
    /// and `x +\` lose or gain their space.
    tight_spacing: bool = false,
    /// RBS inline comments (`#:`, `#|`) keep their spelling.
    rbs_comments: bool = false,
    blank_around_bodies: bool = false,
    blank_around_modifiers: enum { off, before, around } = .off,
    blank_after_magic: bool = false,
    /// At most one blank line in a row.
    single_blank_lines: bool = false,
    /// A blank line between defs, classes and modules.
    blank_between_defs: bool = false,
    /// No blank lines opening the file, around `begin` bodies and
    /// `rescue`/`ensure`, or inside arguments; one after `include`s.
    blank_standard: bool = false,
    indent_bodies: bool = false,
    /// A body's members after an access modifier are indented under it.
    modifier_sections: bool = false,
    /// Continuation lines (arguments, parameters, elements, chained calls,
    /// operands, assigned values) two in from the line they continue; hash
    /// keys under the first.
    fixed_continuations: bool = false,
    /// The first line starts in column 0.
    initial_indentation: bool = false,
    /// `rescue`, `ensure`, a `begin`'s `else` and `end` line up with the start
    /// of the line the `begin`, `def` or block opens on.
    rescue_alignment: bool = false,
    /// `end` of class, module, if, while, case.
    indent_end: bool = false,
    /// `x = if …`, `a << if …`, `f(if …`: `end` under the line's start,
    /// whatever it was under.
    end_at_variable: bool = false,
    indent_def_block_end: bool = false,
    indent_else: bool = false,
    /// `when` under `end`.
    indent_when: bool = false,
    indent_parens: bool = false,
    indent_heredoc: bool = false,
    indent_comments: bool = false,
    tabs: bool = false,

    // Style
    def_without_parens: bool = true,
    call_without_parens: bool = false,
    /// `def foo a` → `def foo(a)`.
    def_with_parens: bool = false,
    colon_call: bool = false,
    percent_q: bool = false,
    double_quotes: bool = false,
    hash_labels: bool = false,
    condition_parens: bool = false,
    semicolons: bool = false,
    /// Standard's line breaks: no bare `#` comments, a condition on its
    /// keyword's line, a multi-line block's body and end on lines of their own.
    line_breaks: bool = false,
    /// `<<-E`/`<<E` with a body indented less than its opener's line + 2 →
    /// `<<~E` with the body indented.
    squiggly_heredocs: bool = false,
    /// `a; b` → two lines.
    split_semicolons: bool = false,
    /// A hash mixes no `a:` keys with `=>` ones.
    no_mixed_keys: bool = false,
    /// `return a, b` in tail position → `[a, b]`.
    return_arrays: bool = false,
    and_or: bool = false,
    frozen_string_literal: bool = false,
    percent_delimiters: bool = false,
    lambda_parens: bool = false,
    trailing_commas: bool = false,
    redundant_return: bool = false,
    // Standard's Style cops.
    quotes_in_interpolation: bool = false,
    redundant_escapes: bool = false,
    bare_percent: bool = false,
    quoted_symbols: bool = false,
    octal_prefix: bool = false,
    redundant_self: bool = false,
    ternary_parens: bool = false,
    alias_method: bool = false,
    rescue_modifier: bool = false,
    conditional_assignment: bool = false,
    /// One-line and empty methods over several lines.
    expanded_methods: bool = false,
    symbol_conversion: bool = false,
    heredoc_delimiters: bool = false,
    proc_literal: bool = false,
    interpolation_unfreeze: bool = false,
    symbol_arguments: bool = false,
    string_arguments: bool = false,
    lambda_call: bool = false,
    when_then: bool = false,
    it_parameter: bool = false,
    multiline_modifier: bool = false,
    redundant_parens: bool = false,
    super_arguments: bool = false,
    super_parens: bool = false,
    empty_literal: bool = false,
    mixin_grouping: bool = false,
    if_inside_else: bool = false,
    redundant_require: bool = false,
    redundant_continuation: bool = false,
    /// `warn`, `is_a?`, `raise "m"`, `.join`, `cover?`, `BigDecimal("1.5")`.
    small_calls: bool = false,
    self_assignment: bool = false,
    interpolation_literals: bool = false,
    nil_lambda: bool = false,
    empty_else: bool = false,
    redundant_begin: bool = false,
    /// The rest of Standard's small rewrites, cop by cop in `rewrites.zig`,
    /// `calls.zig` and `literals.zig`.
    small_rewrites: bool = false,
    /// `--tlo`: parentheses go from def parameters and statement calls.
    tlo_parens: bool = false,

    pub fn of(options: Options) Rules {
        var r = profile(options);
        if (options.tlo) {
            r.tlo_parens = true;
            r.frozen_string_literal = true;
            // Formatting only: nothing that rewrites the code.
            inline for (.{
                "redundant_self",         "alias_method",           "rescue_modifier",  "conditional_assignment",
                "proc_literal",           "interpolation_unfreeze", "symbol_arguments", "string_arguments",
                "it_parameter",           "super_arguments",        "empty_literal",    "mixin_grouping",
                "if_inside_else",         "redundant_require",      "small_calls",      "self_assignment",
                "interpolation_literals", "nil_lambda",             "empty_else",       "redundant_begin",
                "small_rewrites",         "redundant_return",       "return_arrays",
            }) |name| @field(r, name) = false;
        }
        return r;
    }

    fn profile(options: Options) Rules {
        return switch (options.style) {
            .standard => .{
                .call_without_parens = true,
                .colon_call = true,
                .percent_q = true,
                .double_quotes = true,
                .hash_labels = true,
                .no_mixed_keys = true,
                .condition_parens = true,
                .semicolons = true,
                .split_semicolons = true,
                .line_breaks = true,
                .squiggly_heredocs = true,
                .quotes_in_interpolation = true,
                .redundant_escapes = true,
                .bare_percent = true,
                .quoted_symbols = true,
                .octal_prefix = true,
                .redundant_self = true,
                .ternary_parens = true,
                .alias_method = true,
                .rescue_modifier = true,
                .conditional_assignment = true,
                .expanded_methods = true,
                .symbol_conversion = true,
                .heredoc_delimiters = true,
                .proc_literal = true,
                .interpolation_unfreeze = true,
                .symbol_arguments = true,
                .string_arguments = true,
                .lambda_call = true,
                .when_then = true,
                .it_parameter = true,
                .multiline_modifier = true,
                .redundant_parens = true,
                .super_arguments = true,
                .super_parens = true,
                .empty_literal = true,
                .mixin_grouping = true,
                .if_inside_else = true,
                .redundant_require = true,
                .redundant_continuation = true,
                .small_calls = true,
                .self_assignment = true,
                .interpolation_literals = true,
                .nil_lambda = true,
                .empty_else = true,
                .redundant_begin = true,
                .small_rewrites = true,
                .percent_delimiters = true,
                .lambda_parens = true,
                .trailing_commas = true,
                .redundant_return = true,
                .return_arrays = true,
                .indent_bodies = true,
                .initial_indentation = true,
                .fixed_continuations = true,
                .end_at_variable = true,
                .rescue_alignment = true,
                .indent_end = true,
                .indent_def_block_end = true,
                .indent_else = true,
                .indent_when = true,
                .indent_parens = true,
                .indent_heredoc = true,
                .indent_comments = true,
                .tabs = true,
                .blank_around_bodies = true,
                .blank_around_modifiers = .around,
                .blank_after_magic = true,
                .single_blank_lines = true,
                .blank_between_defs = true,
                .blank_standard = true,
                .space_comma = true,
                .space_semicolon = true,
                .space_operators = true,
                .space_comment = true,
                .rbs_comments = true,
                .space_parens = true,
                .space_keyword = true,
                .space_braces = true,
                .space_default = true,
                .space_first_arg = true,
                .space_arrays = true,
                .array_inside = .no_space,
                .hash_inside = .no_space,
                .empty_block = "",
                .block_params = true,
                .extra_spacing = true,
                .tight_spacing = true,
            },
            .rails => .{
                .percent_delimiters = true,
                .lambda_parens = true,
                .trailing_commas = true,
                .redundant_return = true,
                .def_with_parens = true,
                .colon_call = true,
                .double_quotes = true,
                .hash_labels = true,
                .condition_parens = true,
                .semicolons = true,
                .indent_end = true,
                .indent_else = true,
                .indent_when = true,
                .indent_comments = true,
                .tabs = true,
                .blank_around_bodies = true,
                .blank_after_magic = true,
                .space_arrays = true,
                .array_inside = .space,
                .space_comma = true,
                .space_comment = true,
                .space_parens = true,
                .space_keyword = true,
                .space_braces = true,
                .space_default = true,
                .space_first_arg = true,
            },
            .rails_core => .{
                .def_with_parens = true,
                .colon_call = true,
                .percent_q = true,
                .and_or = true,
                .frozen_string_literal = true,
                .double_quotes = true,
                .hash_labels = true,
                .condition_parens = true,
                .semicolons = true,
                .indent_bodies = true,
                .modifier_sections = true,
                .indent_end = true,
                .indent_def_block_end = true,
                .indent_else = true,
                .indent_parens = true,
                .indent_heredoc = true,
                .indent_comments = true,
                .tabs = true,
                .blank_around_bodies = true,
                .blank_around_modifiers = .before,
                .blank_after_magic = true,
                .space_comma = true,
                .space_semicolon = true,
                .space_operators = true,
                .space_comment = true,
                .space_parens = true,
                .space_keyword = true,
                .space_braces = true,
                .space_default = true,
                .space_first_arg = true,
            },
        };
    }
};
