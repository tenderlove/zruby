def shape(node)
  # `(x)` around one expression doesn't change the shape.
  if node.is_a?(Prism::ParenthesesNode) && node.body.is_a?(Prism::StatementsNode) && node.body.body.size == 1
    return shape(node.body.body[0])
  end
  [node.type, *node.compact_child_nodes.map { |c| shape(c) }]
end

OPS = %i[EQUAL EQUAL_EQUAL PLUS MINUS STAR PIPE_PIPE AMPERSAND_AMPERSAND EQUAL_GREATER LESS GREATER PIPE_PIPE_EQUAL PLUS_EQUAL]

def mutate(kind, text)
  toks = Prism.lex(text).value.map(&:first)
  src = text.b
  edits = []
  toks.each_with_index do |t, i|
    nxt = toks[i + 1]
    prv = i > 0 ? toks[i - 1] : nil
    s, e = t.location.start_offset, t.location.end_offset
    case kind
    when "comma"
      edits << [e, e + 1, ""] if t.type == :COMMA && src[e] == " " && src[e + 1] != " " && src[e + 1] != "\n"
    when "operators"
      if OPS.include?(t.type) && src[s - 1] == " " && src[e] == " " && src[s - 2] != " " && src[e + 1] != " " && src[e + 1] != "\n"
        edits << [s - 1, s, ""] << [e, e + 1, ""]
      end
    when "braces"
      edits << [e, e + 1, ""] if (t.type == :BRACE_LEFT) && src[e] == " " && src[e + 1] =~ /[^\s}]/
    when "comments"
      edits << [s + 1, s + 2, ""] if t.type == :COMMENT && src[s + 1] == " " && src[s + 2] =~ /[a-z]/
    when "parens"
      edits << [e, e, " "] if t.type == :PARENTHESIS_LEFT && nxt && nxt.location.start_offset == e && nxt.type != :PARENTHESIS_RIGHT && src[e] != "\n"
    end
  end
  out = src.dup
  edits.sort_by(&:first).reverse_each { |a, b, t| out[a...b] = t }
  out.force_encoding(text.encoding)
end

# Line-level damage, by line number: insert a blank after, or delete.
def header_line(node)
  case node
  when Prism::DefNode
    return nil if node.equal_loc
    (node.rparen_loc || node.parameters&.location || node.name_loc).end_line
  when Prism::ClassNode then (node.superclass || node.constant_path).location.end_line
  when Prism::ModuleNode then node.constant_path.location.end_line
  when Prism::BlockNode then (node.parameters&.location || node.opening_loc).end_line
  end
end

def closing_line(node)
  loc = node.respond_to?(:end_keyword_loc) ? node.end_keyword_loc : (node.respond_to?(:closing_loc) ? node.closing_loc : nil)
  loc&.start_line
end

def each_node(node, &blk)
  yield node
  node.compact_child_nodes.each { |c| each_node(c, &blk) }
end

def mutate_lines(kind, text)
  result = Prism.parse(text)
  lines = text.lines
  insert_after = []
  delete = []
  heredoc_lines = []
  Prism.lex(text).value.each { |t, _| heredoc_lines << t.location.start_line if t.type == :HEREDOC_START }
  each_node(result.value) do |n|
    case kind
    when "body_blanks"
      h = header_line(n)
      e = closing_line(n)
      next unless h && e && e > h + 1
      next if heredoc_lines.include?(h)
      insert_after << h unless lines[h].strip.empty?
      insert_after << e - 1 unless lines[e - 2].strip.empty?
    when "modifiers"
      next unless n.is_a?(Prism::CallNode) && n.receiver.nil? && n.arguments.nil? && n.block.nil? && %i[private protected].include?(n.name)
      l = n.location.start_line
      next unless lines[l - 1].strip == n.name.to_s
      delete << l - 1 if l >= 3 && lines[l - 2].strip.empty? && !lines[l - 3].strip.empty?
      insert_after << l if lines[l] && !lines[l].strip.empty?
    end
  end
  if kind == "magic" && lines[0]&.start_with?("# frozen_string_literal") && lines[1]&.strip&.empty?
    delete << 2
  end
  out = []
  lines.each_with_index do |line, i|
    out << line unless delete.include?(i + 1)
    out << "
" if insert_after.include?(i + 1)
  end
  out.join
end

def literal_lines(root)
  lit = {}
  each_node(root) do |n|
    next unless n.respond_to?(:opening_loc)
    case n
    when Prism::StringNode, Prism::InterpolatedStringNode, Prism::XStringNode, Prism::InterpolatedXStringNode
      if n.opening_loc&.slice&.start_with?("<<")
        ((n.opening_loc.start_line + 1)..n.closing_loc.start_line).each { |l| lit[l] = true } if n.closing_loc
      else
        ((n.location.start_line + 1)..n.location.end_line).each { |l| lit[l] = true }
      end
    when Prism::RegularExpressionNode, Prism::InterpolatedRegularExpressionNode, Prism::SymbolNode, Prism::InterpolatedSymbolNode
      ((n.location.start_line + 1)..n.location.end_line).each { |l| lit[l] = true }
    end
  end
  lit
end

def shift_lines(lines, range, by, lit)
  range.each do |l|
    next if lit[l] || lines[l - 1].strip.empty?
    line = lines[l - 1]
    if by > 0
      lines[l - 1] = (" " * by) + line
    else
      return false unless line.start_with?(" " * -by)
      lines[l - 1] = line[-by..]
    end
  end
  true
end

def mutate_indent(kind, text)
  root = Prism.parse(text).value
  lines = text.lines
  lit = literal_lines(root)
  done = {}
  each_node(root) do |n|
    case kind
    when "indent_defs"
      next unless n.is_a?(Prism::DefNode) && n.end_keyword_loc && n.location.start_line != n.location.end_line
      r = n.location.start_line..n.location.end_line
      next if r.any? { |l| done[l] }
      next unless lines[n.location.start_line - 1] =~ /\A\s*(def|private def|protected def)\b/
      r.each { |l| done[l] = true }
      shift_lines(lines, r, done.size.even? ? 3 : -2, lit)
    when "indent_stmts"
      next unless n.is_a?(Prism::StatementsNode) && n.body.size >= 2
      s = n.body[1]
      first = n.body[0]
      next unless first.location.start_line != s.location.start_line
      r = s.location.start_line..s.location.end_line
      next if r.any? { |l| done[l] || lit[l] }
      next unless lines[s.location.start_line - 1] =~ /\A\s*\S/ && lines[s.location.start_line - 1].index(/\S/) == s.location.start_column
      r.each { |l| done[l] = true }
      shift_lines(lines, r, 2, lit)
    when "indent_ends"
      locs = []
      # Nothing places a begin's end (BeginEndAlignment is off), so moving it is fine.
      locs << n.end_keyword_loc if n.respond_to?(:end_keyword_loc) && n.end_keyword_loc && !n.is_a?(Prism::BeginNode)
      locs << n.closing_loc if n.is_a?(Prism::BlockNode) && n.closing_loc&.slice == "end"
      locs.each do |loc|
        l = loc.start_line
        next if done[l] || lit[l] || l == n.location.start_line
        next unless lines[l - 1].strip == "end"
        done[l] = true
        shift_lines(lines, l..l, 2, lit)
      end
    end
  end
  if kind == "indent_comments"
    Prism.parse(text).comments.each do |cm|
      l = cm.location.start_line
      next if lit[l] || !lines[l - 1].lstrip.start_with?("#") || l == 1
      shift_lines(lines, l..l, 2, lit)
    end
  end
  if kind == "tabs"
    lines.each_with_index do |line, i|
      next if lit[i + 1]
      lead = line[/\A */]
      next if lead.size < 2 || lead.size.odd?
      lines[i] = ("	" * (lead.size / 2)) + line[lead.size..]
    end
  end
  lines.join
end


def mutate_style(kind, text)
  root = Prism.parse(text).value
  src = text.b
  edits = []
  each_node(root) do |n|
    case kind
    when "quotes"
      next unless n.is_a?(Prism::StringNode) && n.opening_loc&.slice == '"' && n.closing_loc
      raw = src[n.content_loc.start_offset...n.content_loc.end_offset]
      next if raw.include?("'") || raw.include?("\\") || raw.include?("#") || raw.include?("
")
      edits << [n.opening_loc.start_offset, n.opening_loc.end_offset, "'"] << [n.closing_loc.start_offset, n.closing_loc.end_offset, "'"]
    when "cond_parens"
      next unless (n.is_a?(Prism::IfNode) || n.is_a?(Prism::WhileNode) || n.is_a?(Prism::UnlessNode)) && n.respond_to?(:predicate)
      kw = n.respond_to?(:if_keyword_loc) ? n.if_keyword_loc : n.keyword_loc
      next unless kw && n.predicate && !n.predicate.is_a?(Prism::ParenthesesNode)
      next if n.predicate.location.start_line != n.predicate.location.end_line
      next unless src[kw.end_offset] == " "
      edits << [n.predicate.location.start_offset, n.predicate.location.start_offset, "("] << [n.predicate.location.end_offset, n.predicate.location.end_offset, ")"]
    when "colon_calls"
      next unless n.is_a?(Prism::CallNode) && n.call_operator_loc&.slice == "." && n.receiver.is_a?(Prism::ConstantReadNode) && n.message_loc && n.name.to_s =~ /\A[a-z_]/
      edits << [n.call_operator_loc.start_offset, n.call_operator_loc.end_offset, "::"]
    when "returns"
      next unless n.is_a?(Prism::DefNode) && n.body.is_a?(Prism::StatementsNode) && !n.equal_loc
      last = n.body.body.last
      tails = [last]
      if last.is_a?(Prism::IfNode) && last.if_keyword_loc&.slice == "if"
        tails = [last.statements&.body&.last, last.subsequent.is_a?(Prism::ElseNode) ? last.subsequent.statements&.body&.last : nil].compact
      end
      tails.each do |t|
        next unless t.is_a?(Prism::CallNode) || t.is_a?(Prism::LocalVariableReadNode) || t.is_a?(Prism::InstanceVariableReadNode) || t.is_a?(Prism::StringNode)
        next if t.is_a?(Prism::CallNode) && (t.block || t.name.to_s.end_with?("=") || t.receiver.nil? && t.arguments && !t.opening_loc)
        next unless t.location.start_line == t.location.end_line
        edits << [t.location.start_offset, t.location.start_offset, "return "]
      end
    when "and_or"
      next unless n.is_a?(Prism::IfNode) || n.is_a?(Prism::WhileNode) || n.is_a?(Prism::UnlessNode)
      pr = n.predicate
      next unless (pr.is_a?(Prism::AndNode) || pr.is_a?(Prism::OrNode)) && %w[&& ||].include?(pr.operator_loc.slice)
      next unless [pr.left, pr.right].all? { |o| o.is_a?(Prism::CallNode) && (o.opening_loc || o.arguments.nil?) || o.is_a?(Prism::LocalVariableReadNode) || o.is_a?(Prism::InstanceVariableReadNode) }
      edits << [pr.operator_loc.start_offset, pr.operator_loc.end_offset, pr.operator_loc.slice == "&&" ? "and" : "or"]
    when "rockets"
      next unless n.is_a?(Prism::AssocNode) && n.key.is_a?(Prism::SymbolNode) && n.operator_loc.nil?
      k = n.key
      next unless k.value_loc && k.closing_loc&.slice == ":" && k.opening_loc.nil? && n.value
      name = src[k.value_loc.start_offset...k.value_loc.end_offset]
      next unless name =~ /\A[a-z_][a-zA-Z0-9_]*\z/
      edits << [k.location.start_offset, n.value.location.start_offset, ":#{name} => "]
    end
  end
  out = src.dup
  edits.sort_by(&:first).reverse_each { |a, b, t| out[a...b] = t }
  out.force_encoding(text.encoding)
end

def mutate_semicolons(text)
  root = Prism.parse(text).value
  src = text.b
  ends = []
  each_node(root) do |n|
    next unless n.is_a?(Prism::StatementsNode)
    n.body.each do |st|
      e = st.location.end_offset
      ends << e if src[e] == "\n" && st.location.start_line == st.location.end_line
    end
  end
  out = src.dup
  ends.uniq.sort.reverse.each_with_index { |e, i| out[e, 0] = ";" if i.even? }
  out.force_encoding(text.encoding)
end

def apply_mutation(kind, src)
  return mutate_semicolons(src) if kind == "semicolons"
  return mutate_style(kind, src) if %w[quotes rockets cond_parens colon_calls returns and_or].include?(kind)
  if %w[body_blanks modifiers magic].include?(kind) then mutate_lines(kind, src)
  elsif kind.start_with?("indent") || kind == "tabs" then mutate_indent(kind, src)
  else mutate(kind, src)
  end
end
