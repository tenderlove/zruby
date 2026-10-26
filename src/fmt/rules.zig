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
    /// RBS inline comments (`#:`, `#|`) keep their spelling.
    rbs_comments: bool = false,
    blank_around_bodies: bool = false,
    blank_around_modifiers: enum { off, before, around } = .off,
    blank_after_magic: bool = false,
    /// At most one blank line in a row.
    single_blank_lines: bool = false,
    /// A blank line between defs, classes and modules.
    blank_between_defs: bool = false,
    indent_bodies: bool = false,
    /// A body's members after an access modifier are indented under it.
    modifier_sections: bool = false,
    /// `end` of class, module, if, while, case.
    indent_end: bool = false,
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
    /// `--tlo`: parentheses go from def parameters and statement calls.
    tlo_parens: bool = false,

    pub fn of(options: Options) Rules {
        var r = profile(options);
        if (options.tlo) {
            r.tlo_parens = true;
            r.frozen_string_literal = true;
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
                .and_or = true,
                .percent_delimiters = true,
                .lambda_parens = true,
                .trailing_commas = true,
                .redundant_return = true,
                .return_arrays = true,
                .indent_bodies = true,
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
