//! Text-level reachability pruning of LLVM IR modules before the expensive AIR normalisation passes and the typed
//! parse.
//!
//! A linked Metal library can carry dozens of internal template instantiations and thousands of blocks that the
//! function constants and static initializer already decided are dead. The typed pipeline discovers that only after
//! parsing and lowering the whole text (MPSNDArray's copyNDArrayData AIR is 19.5 MB, 27 functions, 11k blocks in the
//! entry alone, of which 2 functions and 190 blocks survive). This pass reaches the same answer from the text:
//!
//! * It follows direct `@callee` references from the module's roots (external definitions, static initializers and
//!   symbols referenced outside function bodies: global initializers, `@llvm.used`, metadata).
//! * For each function it evaluates a small, conservative set of scalar integer constants (loads of static-initializer
//!   globals, `and`/`or`/`xor`, comparisons, `select`, `phi` whose incoming values all agree, width casts) and uses
//!   them to pick conventional `br`/`switch` targets. Unknown conditions keep every target.
//! * Blocks no path reaches are removed, together with their entries in the incoming lists of the successor blocks'
//!   `phi` nodes; internal functions no live block references are removed.
//!
//! Anything the pass does not recognise (an unknown terminator, an unparsable `phi` line, `blockaddress`/`indirectbr`,
//! malformed labels) makes it keep that function's blocks and all of their references, so it can only under-prune,
//! never change what a program means. It returns `None` when the module is unchanged.

use super::lex::{
    split_instruction_operands, split_top_level, split_top_level_whitespace, strip_comment,
};
use crate::fxhash::{HashMap, HashSet};
use crate::native::ir::LlType;
use crate::native::parse::{
    parse_phi, parse_switch, parse_type, parse_typed_value, parse_value,
};

const MAX_CONST_ROUNDS: usize = 8;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Const {
    bits: u32,
    value: u64,
}

impl Const {
    fn mask(value: u64, bits: u32) -> u64 {
        if bits >= 64 {
            value
        } else {
            value & ((1u64 << bits) - 1)
        }
    }
    fn new(value: u64, bits: u32) -> Self {
        Self {
            bits,
            value: Self::mask(value, bits),
        }
    }
    fn as_signed(self) -> i128 {
        if self.bits >= 64 {
            (self.value as i64) as i128
        } else {
            let shift = 64 - self.bits;
            (((self.value << shift) as i64) >> shift) as i128
        }
    }
}

struct Function {
    name: String,
    internal: bool,
    static_init: bool,
    entry_label: String,
    header_line: usize,
    body: std::ops::Range<usize>,
    close_line: usize,
}

struct Block {
    name: String,
    start: usize,
    end: usize,
    term: String,
    term_line: usize,
    switch_lines: Option<(usize, usize)>,
}

struct BlockPlan {
    live: Vec<bool>,
    phi_rewrites: HashMap<usize, String>,
    /// body line index -> (last line index of the replaced terminator, replacement text including newline)
    term_rewrites: HashMap<usize, (usize, String)>,
    blocks_snapshot: Vec<(usize, usize)>,
}

struct Analysis {
    /// Direct `@name` references from blocks/files that actually execute. Also the conservative superset when the
    /// function could not be analysed or its block plan was rejected.
    refs: HashSet<String>,
    plan: Option<BlockPlan>,
}

fn is_ident_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'$' | b'-')
}

fn collect_at_refs(line: &str, out: &mut HashSet<String>) {
    let line = strip_comment(line);
    let bytes = line.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] != b'@' {
            i += 1;
            continue;
        }
        let start = i + 1;
        if start >= bytes.len() {
            break;
        }
        if bytes[start] == b'"' {
            let mut j = start + 1;
            let mut escaped = false;
            while j < bytes.len() {
                let c = bytes[j];
                if escaped {
                    escaped = false;
                } else if c == b'\\' {
                    escaped = true;
                } else if c == b'"' {
                    j += 1;
                    break;
                }
                j += 1;
            }
            out.insert(line[start..j].to_string());
            i = j;
        } else {
            let mut j = start;
            while j < bytes.len() && is_ident_byte(bytes[j]) {
                j += 1;
            }
            if j > start {
                out.insert(line[start..j].to_string());
            }
            i = j.max(i + 1);
        }
    }
}

fn implicit_entry_label(line: &str) -> String {
    let Some(at) = line.find('@') else {
        return "0".to_string();
    };
    let after_at = &line[at + 1..];
    let name_end = if after_at.starts_with('"') {
        let mut j = 1;
        let bytes = after_at.as_bytes();
        let mut escaped = false;
        while j < bytes.len() {
            let c = bytes[j];
            if escaped {
                escaped = false;
            } else if c == b'\\' {
                escaped = true;
            } else if c == b'"' {
                j += 1;
                break;
            }
            j += 1;
        }
        j
    } else {
        after_at
            .bytes()
            .position(|b| !is_ident_byte(b))
            .unwrap_or(after_at.len())
    };
    let paren_offset = at + 1 + name_end;
    let Some(open_rel) = line[paren_offset..].find('(') else {
        return "0".to_string();
    };
    let open = paren_offset + open_rel;
    let Some(close) = super::lex::matching_paren(line, open) else {
        return "0".to_string();
    };
    let params = &line[open + 1..close];
    let mut next = 0usize;
    for part in split_top_level(params, ',') {
        let part = part.trim();
        if part.is_empty() || part == "..." {
            continue;
        }
        let token = part.split_whitespace().last().unwrap_or("");
        if let Some(number) = token.strip_prefix('%').and_then(|s| s.parse::<usize>().ok()) {
            if number >= next {
                next = number + 1;
            }
        }
    }
    next.to_string()
}

fn parse_header(line: &str) -> Option<(String, bool, bool, String)> {
    let rest = line.strip_prefix("define ")?;
    let at = rest.find('@')?;
    let bytes = rest.as_bytes();
    let start = at + 1;
    let name = if bytes.get(start) == Some(&b'"') {
        let mut j = start + 1;
        let mut escaped = false;
        while j < bytes.len() {
            let c = bytes[j];
            if escaped {
                escaped = false;
            } else if c == b'\\' {
                escaped = true;
            } else if c == b'"' {
                j += 1;
                break;
            }
            j += 1;
        }
        rest[start..j].to_string()
    } else {
        let mut j = start;
        while j < bytes.len() && is_ident_byte(bytes[j]) {
            j += 1;
        }
        if j == start {
            return None;
        }
        rest[start..j].to_string()
    };
    if name.is_empty() {
        return None;
    }
    let pre = &rest[..at];
    let internal = pre
        .split_whitespace()
        .any(|word| word == "internal" || word == "private");
    let static_init = crate::air_static_init::define_line_declares_static_initializer(line);
    Some((name, internal, static_init, implicit_entry_label(line)))
}

fn label_of(trimmed: &str) -> Option<&str> {
    let label = trimmed.strip_suffix(':')?;
    if label.is_empty() {
        return None;
    }
    if label.len() >= 2 && label.starts_with('"') && label.ends_with('"') {
        return Some(label);
    }
    if label
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'$' | b'-'))
    {
        Some(label)
    } else {
        None
    }
}

fn split_blocks(body: &[&str], entry_name: &str) -> Option<Vec<Block>> {
    struct Pending {
        name: String,
        start: usize,
        end: usize,
        switch: Option<(usize, usize, String)>,
    }
    let mut raw: Vec<Pending> = Vec::new();
    let mut cur_name = entry_name.to_string();
    let mut cur_start = 0usize;
    let mut cur_switch: Option<(usize, usize, String)> = None;
    let mut i = 0usize;
    let close_block = |raw: &mut Vec<Pending>,
                           name: String,
                           start: usize,
                           end: usize,
                           switch: Option<(usize, usize, String)>,
                           first: bool| {
        if first && start == 0 && switch.is_none() {
            let has_code = body[start..end]
                .iter()
                .any(|line| !strip_comment(line).trim().is_empty());
            if !has_code {
                return;
            }
        }
        raw.push(Pending {
            name,
            start,
            end,
            switch,
        });
    };
    let mut first = true;
    while i < body.len() {
        let stripped = strip_comment(body[i]);
        let trimmed = stripped.trim();
        if trimmed.is_empty() {
            i += 1;
            continue;
        }
        if let Some(label) = label_of(trimmed) {
            close_block(
                &mut raw,
                std::mem::replace(&mut cur_name, label.to_string()),
                cur_start,
                i,
                cur_switch.take(),
                first,
            );
            first = false;
            cur_start = i;
            i += 1;
            continue;
        }
        if trimmed.starts_with("switch ") && trimmed.ends_with('[') {
            if cur_switch.is_some() {
                return None;
            }
            let switch_start = i;
            let mut combined = String::from(trimmed);
            let mut j = i + 1;
            let mut closed = None;
            while j < body.len() {
                let t = strip_comment(body[j]).trim();
                if t.is_empty() {
                    j += 1;
                    continue;
                }
                combined.push(' ');
                combined.push_str(t);
                if t == "]" {
                    closed = Some(j);
                    j += 1;
                    break;
                }
                j += 1;
            }
            let switch_end = closed?;
            cur_switch = Some((switch_start, switch_end, combined));
            i = j;
            continue;
        }
        i += 1;
    }
    close_block(
        &mut raw,
        cur_name,
        cur_start,
        body.len(),
        cur_switch,
        first,
    );
    if raw.is_empty() {
        return None;
    }

    let mut blocks = Vec::with_capacity(raw.len());
    for pending in raw {
        let mut term = None;
        let mut term_line = None;
        let mut switch_lines = None;
        if let Some((switch_start, switch_end, combined)) = &pending.switch {
            let trailing_code = body[switch_end + 1..pending.end]
                .iter()
                .any(|line| !strip_comment(line).trim().is_empty());
            if trailing_code {
                return None;
            }
            if *switch_start < pending.start || *switch_end >= pending.end {
                return None;
            }
            term = Some(combined.clone());
            term_line = Some(*switch_start);
            switch_lines = Some((*switch_start, *switch_end));
        } else {
            for idx in (pending.start..pending.end).rev() {
                let trimmed = strip_comment(body[idx]).trim();
                if trimmed.is_empty() {
                    continue;
                }
                if idx == pending.start && label_of(trimmed).is_some() {
                    break;
                }
                term = Some(trimmed.to_string());
                term_line = Some(idx);
                break;
            }
        }
        let term = term?;
        let term_line = term_line?;
        blocks.push(Block {
            name: pending.name,
            start: pending.start,
            end: pending.end,
            term,
            term_line,
            switch_lines,
        });
    }
    Some(blocks)
}

fn eval_operand(value: &crate::native::ir::LlValue, bits: u32, env: &HashMap<String, Const>) -> Option<Const> {
    use crate::native::ir::LlValue;
    if bits == 0 || bits > 64 {
        return None;
    }
    match value {
        LlValue::Local(name) => env.get(name).copied().filter(|c| c.bits == bits),
        LlValue::Bool(flag) => (bits == 1).then_some(Const::new(*flag as u64, 1)),
        LlValue::Int(v) => Some(Const::new(*v, bits)),
        LlValue::SignedInt(v) => Some(Const::new(*v as u64, bits)),
        LlValue::Hex(v) => Some(Const::new(*v, bits)),
        LlValue::Zero => Some(Const::new(0, bits)),
        _ => None,
    }
}

fn int_bits(ty: &LlType) -> Option<u32> {
    match ty {
        LlType::Int(bits) if *bits >= 1 && *bits <= 64 => Some(*bits),
        _ => None,
    }
}

fn scalar_int_type(text: &str) -> Option<u32> {
    int_bits(&parse_type(text).ok()?)
}

fn eval_binary(op: &str, a: Const, b: Const) -> Option<Const> {
    if a.bits != b.bits {
        return None;
    }
    let bits = a.bits;
    let value = match op {
        "and" => a.value & b.value,
        "or" => a.value | b.value,
        "xor" => a.value ^ b.value,
        _ => return None,
    };
    Some(Const::new(value, bits))
}

fn eval_icmp(pred: &str, a: Const, b: Const) -> Option<Const> {
    if a.bits != b.bits {
        return None;
    }
    let (ua, ub) = (a.value, b.value);
    let (sa, sb) = (a.as_signed(), b.as_signed());
    let result = match pred {
        "eq" => ua == ub,
        "ne" => ua != ub,
        "ult" => ua < ub,
        "ule" => ua <= ub,
        "ugt" => ua > ub,
        "uge" => ua >= ub,
        "slt" => sa < sb,
        "sle" => sa <= sb,
        "sgt" => sa > sb,
        "sge" => sa >= sb,
        _ => return None,
    };
    Some(Const::new(result as u64, 1))
}

fn eval_instruction(
    rhs: &str,
    result: &str,
    globals: &HashMap<String, u32>,
    env: &HashMap<String, Const>,
) -> Option<Const> {
    use crate::native::ir::LlValue;
    let rhs = super::lex::instruction_without_attachments(rhs).trim();
    let opcode = rhs.split_whitespace().next()?;
    match opcode {
        "load" => {
            let rest = rhs.strip_prefix("load ")?;
            let fields = split_instruction_operands(rest);
            if fields.len() < 2 {
                return None;
            }
            let bits = scalar_int_type(fields[0].trim())?;
            let pointer = parse_typed_value(fields[1].trim()).ok()?;
            let LlValue::Global(name) = pointer.value else {
                return None;
            };
            let key = name.strip_prefix('@').unwrap_or(&name);
            let value = *globals.get(key)? as u64;
            Some(Const::new(value, bits))
        }
        "and" | "or" | "xor" => {
            let rest = rhs.strip_prefix(opcode)?.trim();
            let fields = split_instruction_operands(rest);
            if fields.len() != 2 {
                return None;
            }
            let first_tokens = split_top_level_whitespace(fields[0]);
            if first_tokens.len() < 2 {
                return None;
            }
            let bits = scalar_int_type(first_tokens[0])?;
            let lhs_text = first_tokens[1..].join(" ");
            let lhs = eval_operand(&parse_value(&lhs_text).ok()?, bits, env)?;
            let rhs_value = eval_operand(&parse_value(fields[1]).ok()?, bits, env)?;
            eval_binary(opcode, lhs, rhs_value)
        }
        "icmp" => {
            let rest = rhs.strip_prefix("icmp ")?.trim();
            let (pred, after_pred) = rest.split_once(char::is_whitespace)?;
            let after_pred = after_pred.trim();
            let fields = split_instruction_operands(after_pred);
            if fields.len() != 2 {
                return None;
            }
            let first_tokens = split_top_level_whitespace(fields[0]);
            if first_tokens.len() < 2 {
                return None;
            }
            let bits = scalar_int_type(first_tokens[0])?;
            let lhs_text = first_tokens[1..].join(" ");
            let lhs = eval_operand(&parse_value(&lhs_text).ok()?, bits, env)?;
            let rhs_value = eval_operand(&parse_value(fields[1]).ok()?, bits, env)?;
            eval_icmp(pred, lhs, rhs_value)
        }
        "select" => {
            let rest = rhs.strip_prefix("select ")?;
            let fields = split_instruction_operands(rest);
            if fields.len() != 3 {
                return None;
            }
            let cond = parse_typed_value(fields[0].trim()).ok()?;
            let cond_bits = int_bits(&cond.ty)?;
            if cond_bits != 1 {
                return None;
            }
            let condition = eval_operand(&cond.value, 1, env)?;
            let arm = if condition.value != 0 { fields[1] } else { fields[2] };
            let chosen = parse_typed_value(arm.trim()).ok()?;
            let bits = int_bits(&chosen.ty)?;
            eval_operand(&chosen.value, bits, env)
        }
        "phi" => {
            let rest = rhs.strip_prefix("phi ")?;
            let (ty, incoming) = parse_phi(rest).ok()?;
            let bits = int_bits(&ty)?;
            if incoming.is_empty() {
                return None;
            }
            let mut found: Option<Const> = None;
            let mut saw_value = false;
            for (value, _) in &incoming {
                if let LlValue::Local(name) = value {
                    if name == result {
                        continue;
                    }
                }
                let constant = eval_operand(value, bits, env)?;
                saw_value = true;
                match found {
                    None => found = Some(constant),
                    Some(existing) if existing == constant => {}
                    Some(_) => return None,
                }
            }
            saw_value.then_some(found?)
        }
        "zext" | "sext" | "trunc" => {
            let rest = rhs.strip_prefix(opcode)?.trim();
            let (source_text, dest_type) = rest.rsplit_once(" to ")?;
            let source = parse_typed_value(source_text.trim()).ok()?;
            let source_bits = int_bits(&source.ty)?;
            let dest_bits = int_bits(&parse_type(dest_type.trim()).ok()?)?;
            let value = eval_operand(&source.value, source_bits, env)?;
            let converted = match opcode {
                "zext" => value.value,
                "sext" => {
                    let signed = value.as_signed();
                    signed as u64
                }
                "trunc" => value.value,
                _ => return None,
            };
            Some(Const::new(converted, dest_bits))
        }
        _ => None,
    }
}

fn eval_function_constants(body: &[&str], blocks: &[Block], globals: &HashMap<String, u32>) -> HashMap<String, Const> {
    let mut env: HashMap<String, Const> = HashMap::default();
    for _ in 0..MAX_CONST_ROUNDS {
        let mut changed = false;
        for block in blocks {
            for idx in block.start..block.end {
                let stripped = strip_comment(body[idx]);
                let line = stripped.trim();
                if line.is_empty() || label_of(line).is_some() {
                    continue;
                }
                let Some((lhs, rhs)) = line.split_once(" = ") else {
                    continue;
                };
                let result = lhs.trim();
                if !result.starts_with('%') || result.contains(char::is_whitespace) {
                    continue;
                }
                if env.contains_key(result) {
                    continue;
                }
                if let Some(constant) = eval_instruction(rhs.trim(), result, globals, &env) {
                    env.insert(result.to_string(), constant);
                    changed = true;
                }
            }
        }
        if !changed {
            break;
        }
    }
    env
}

fn label_operand(text: &str) -> Option<String> {
    let raw = super::parse::parse_label_operand(text)?;
    Some(raw.strip_prefix('%').unwrap_or(&raw).to_string())
}

struct Successors {
    targets: Vec<String>,
    rewrite: Option<String>,
}

fn block_successors(block: &Block, env: &HashMap<String, Const>) -> Option<Successors> {
    let clean = super::lex::instruction_without_attachments(block.term.trim()).trim();
    if let Some(rest) = clean.strip_prefix("br label ") {
        let raw = rest.trim();
        let name = raw.strip_prefix('%').unwrap_or(raw).to_string();
        return Some(Successors {
            targets: vec![name],
            rewrite: None,
        });
    }
    if let Some(rest) = clean.strip_prefix("br i1 ") {
        let fields = split_top_level(rest, ',');
        if fields.len() != 3 {
            return None;
        }
        let condition = parse_value(fields[0]).ok()?;
        let true_label = label_operand(fields[1])?;
        let false_label = label_operand(fields[2])?;
        let resolved = eval_operand(&condition, 1, env);
        return Some(match resolved {
            Some(Const { value: 1, .. }) => Successors {
                targets: vec![true_label.clone()],
                rewrite: Some(true_label),
            },
            Some(_) => Successors {
                targets: vec![false_label.clone()],
                rewrite: Some(false_label),
            },
            None => Successors {
                targets: vec![true_label, false_label],
                rewrite: None,
            },
        });
    }
    if clean.starts_with("switch ") {
        let switch = parse_switch(clean).ok()?;
        let bits = int_bits(&switch.selector.ty)?;
        let default = switch
            .default_label
            .strip_prefix('%')
            .unwrap_or(&switch.default_label)
            .to_string();
        let selector = eval_operand(&switch.selector.value, bits, env);
        return Some(match selector {
            Some(selected) => {
                for (case, label) in &switch.cases {
                    if let Some(value) = eval_operand(case, bits, &HashMap::default()) {
                        if value == selected {
                            let name = label.strip_prefix('%').unwrap_or(label).to_string();
                            return Some(Successors {
                                targets: vec![name.clone()],
                                rewrite: Some(name),
                            });
                        }
                    }
                }
                Successors {
                    targets: vec![default.clone()],
                    rewrite: Some(default),
                }
            }
            None => {
                let mut targets = vec![default];
                for (_, label) in &switch.cases {
                    let name = label.strip_prefix('%').unwrap_or(label).to_string();
                    if !targets.contains(&name) {
                        targets.push(name);
                    }
                }
                Successors {
                    targets,
                    rewrite: None,
                }
            }
        });
    }
    if clean == "unreachable" || clean.starts_with("ret ") || clean == "ret void" {
        return Some(Successors {
            targets: Vec::new(),
            rewrite: None,
        });
    }
    None
}

fn phi_live_line(line: &str, predecessors: &HashSet<&str>) -> Result<Option<String>, ()> {
    let stripped = strip_comment(line);
    let trimmed = stripped.trim();
    let Some((lhs, rhs)) = trimmed.split_once(" = ") else {
        return Err(());
    };
    let lhs = lhs.trim();
    if !lhs.starts_with('%') {
        return Err(());
    }
    let rhs = rhs.trim();
    let Some(rest) = rhs.strip_prefix("phi ") else {
        return Err(());
    };
    let tokens = split_top_level_whitespace(rest);
    let mut type_text = None;
    let mut incoming_start = None;
    for index in 1..tokens.len() {
        if !tokens[index].starts_with('[') {
            continue;
        }
        let candidate = tokens[..index].join(" ");
        if parse_type(&candidate).is_ok() {
            type_text = Some(candidate);
            incoming_start = Some(index);
            break;
        }
    }
    let Some(type_text) = type_text else {
        return Err(());
    };
    let Some(index) = incoming_start else {
        return Err(());
    };
    let incoming_text = tokens[index..].join(" ");
    let parts = split_instruction_operands(&incoming_text);
    if parts.is_empty() {
        return Err(());
    }
    let mut kept: Vec<&str> = Vec::new();
    let mut dropped = false;
    for part in parts {
        let inner = part
            .trim()
            .strip_prefix('[')
            .and_then(|s| s.strip_suffix(']'))
            .ok_or(())?;
        let fields = split_top_level(inner, ',');
        if fields.len() != 2 {
            return Err(());
        }
        let predecessor = fields[1].trim();
        let name = predecessor.strip_prefix('%').unwrap_or(predecessor);
        if predecessors.contains(name) {
            kept.push(part.trim());
        } else {
            dropped = true;
        }
    }
    if !dropped {
        return Ok(None);
    }
    if kept.is_empty() {
        return Err(());
    }
    let indent = &line[..line.len() - line.trim_start().len()];
    let newline = if line.ends_with("\r\n") {
        "\r\n"
    } else if line.ends_with('\n') {
        "\n"
    } else {
        ""
    };
    Ok(Some(format!(
        "{indent}{lhs} = phi {type_text} {}{newline}",
        kept.join(", ")
    )))
}

fn is_phi_line(line: &str) -> bool {
    let stripped = strip_comment(line);
    let trimmed = stripped.trim();
    let Some((lhs, rhs)) = trimmed.split_once(" = ") else {
        return false;
    };
    lhs.trim().starts_with('%') && rhs.trim().starts_with("phi ")
}

fn line_refs(body: &[&str], start: usize, end: usize, out: &mut HashSet<String>) {
    for line in &body[start..end] {
        collect_at_refs(line, out);
    }
}

fn analyze_function(
    body: &[&str],
    entry_name: &str,
    globals: &HashMap<String, u32>,
) -> Analysis {
    let mut all_refs = HashSet::default();
    line_refs(body, 0, body.len(), &mut all_refs);
    let unanalyzable = || Analysis {
        refs: all_refs.clone(),
        plan: None,
    };
    if body
        .iter()
        .any(|line| line.contains("blockaddress") || line.contains("indirectbr"))
    {
        return unanalyzable();
    }
    let Some(blocks) = split_blocks(body, entry_name) else {
        return unanalyzable();
    };
    let env = eval_function_constants(body, &blocks, globals);
    let mut index: HashMap<&str, usize> = HashMap::default();
    for (block_index, block) in blocks.iter().enumerate() {
        if index.insert(block.name.as_str(), block_index).is_some() {
            return unanalyzable();
        }
    }
    let mut live = vec![false; blocks.len()];
    let mut resolved_targets: Vec<Vec<String>> = vec![Vec::new(); blocks.len()];
    let mut rewrites: Vec<Option<String>> = vec![None; blocks.len()];
    let mut stack = vec![0usize];
    while let Some(block_index) = stack.pop() {
        if live[block_index] {
            continue;
        }
        live[block_index] = true;
        let Some(successors) = block_successors(&blocks[block_index], &env) else {
            return unanalyzable();
        };
        rewrites[block_index] = successors.rewrite;
        for successor in &successors.targets {
            let Some(&target) = index.get(successor.as_str()) else {
                return unanalyzable();
            };
            if !live[target] {
                stack.push(target);
            }
        }
        resolved_targets[block_index] = successors.targets;
    }
    let live_count = live.iter().filter(|&&value| value).count();
    if live_count == blocks.len() {
        return Analysis {
            refs: all_refs,
            plan: None,
        };
    }
    // Actual predecessors after constant branches fold: a `phi` keeps exactly its entries from these edges.
    let mut predecessors: HashMap<&str, HashSet<&str>> = HashMap::default();
    for (block_index, block) in blocks.iter().enumerate() {
        if !live[block_index] {
            continue;
        }
        for target in &resolved_targets[block_index] {
            if let Some(&target_index) = index.get(target.as_str()) {
                if live[target_index] {
                    predecessors
                        .entry(blocks[target_index].name.as_str())
                        .or_default()
                        .insert(block.name.as_str());
                }
            }
        }
    }
    let mut phi_rewrites = HashMap::default();
    let mut term_rewrites = HashMap::default();
    for (block_index, block) in blocks.iter().enumerate() {
        if !live[block_index] {
            continue;
        }
        let block_predecessors = predecessors
            .get(block.name.as_str())
            .cloned()
            .unwrap_or_default();
        for idx in block.start..block.end {
            if !is_phi_line(body[idx]) {
                continue;
            }
            match phi_live_line(body[idx], &block_predecessors) {
                Ok(Some(rewritten)) => {
                    phi_rewrites.insert(idx, rewritten);
                }
                Ok(None) => {}
                Err(()) => return unanalyzable(),
            }
        }
        if let Some(target) = &rewrites[block_index] {
            let last_line = block
                .switch_lines
                .map(|(_, end)| end)
                .unwrap_or(block.term_line);
            let first = body[block.term_line];
            let indent = &first[..first.len() - first.trim_start().len()];
            let last = body[last_line];
            let newline = if last.ends_with("\r\n") {
                "\r\n"
            } else if last.ends_with('\n') {
                "\n"
            } else {
                ""
            };
            term_rewrites.insert(
                block.term_line,
                (
                    last_line,
                    format!("{indent}br label %{target}{newline}"),
                ),
            );
        }
    }
    let mut refs = HashSet::default();
    for (block_index, block) in blocks.iter().enumerate() {
        if live[block_index] {
            line_refs(body, block.start, block.end, &mut refs);
        }
    }
    Analysis {
        refs,
        plan: Some(BlockPlan {
            live,
            phi_rewrites,
            term_rewrites,
            blocks_snapshot: blocks
                .iter()
                .map(|block| (block.start, block.end))
                .collect(),
        }),
    }
}

pub(crate) fn prune_unreachable_air(ll: &str) -> Option<String> {
    if !ll.contains("define ") {
        return None;
    }
    let lines: Vec<&str> = ll.split_inclusive('\n').collect();
    let mut functions: Vec<Function> = Vec::new();
    let mut raw_refs: HashSet<String> = HashSet::default();
    let mut i = 0usize;
    while i < lines.len() {
        let line = lines[i];
        if line.starts_with("define ") {
            if !line.trim_end().ends_with('{') {
                return None;
            }
            let (name, internal, static_init, entry_label) = parse_header(line)?;
            let mut j = i + 1;
            let mut closed = false;
            while j < lines.len() {
                if strip_comment(lines[j]).trim() == "}" {
                    closed = true;
                    break;
                }
                j += 1;
            }
            if !closed {
                return None;
            }
            functions.push(Function {
                name,
                internal,
                static_init,
                entry_label,
                header_line: i,
                body: (i + 1)..j,
                close_line: j,
            });
            i = j + 1;
            continue;
        }
        collect_at_refs(line, &mut raw_refs);
        i += 1;
    }
    if functions.is_empty() {
        return None;
    }
    let function_index: HashMap<&str, usize> = functions
        .iter()
        .enumerate()
        .map(|(index, function)| (function.name.as_str(), index))
        .collect();
    if function_index.len() != functions.len() {
        return None;
    }
    let globals: HashMap<String, u32> = if ll.contains("air.static_init") {
        crate::meta::static_init_foldable_global_values(ll)
            .into_iter()
            .filter_map(|(name, value)| match value {
                crate::meta::StaticIntValue::Scalar(value) => {
                    Some((name.strip_prefix('@').unwrap_or(&name).to_string(), value))
                }
                crate::meta::StaticIntValue::Vector(_) => None,
            })
            .collect()
    } else {
        HashMap::default()
    };

    let mut analyses: Vec<Option<Analysis>> = (0..functions.len()).map(|_| None).collect();
    let mut live_functions = vec![false; functions.len()];
    let mut pending: Vec<usize> = Vec::new();
    for (index, function) in functions.iter().enumerate() {
        if !function.internal || function.static_init || raw_refs.contains(&function.name) {
            live_functions[index] = true;
            pending.push(index);
        }
    }
    while let Some(index) = pending.pop() {
        let analysis = analyses[index].get_or_insert_with(|| {
            let function = &functions[index];
            analyze_function(
                &lines[function.body.clone()],
                &function.entry_label,
                &globals,
            )
        });
        for reference in &analysis.refs {
            if let Some(&target) = function_index.get(reference.as_str()) {
                if !live_functions[target] {
                    live_functions[target] = true;
                    pending.push(target);
                }
            }
        }
    }

    let mut changed = false;
    for (index, function) in functions.iter().enumerate() {
        if !live_functions[index] && function.internal {
            changed = true;
        }
        if live_functions[index] {
            if analyses[index]
                .as_ref()
                .and_then(|analysis| analysis.plan.as_ref())
                .is_some()
            {
                changed = true;
            }
        }
    }
    if !changed {
        return None;
    }

    let mut out = String::with_capacity(ll.len());
    let mut next_function = 0usize;
    let mut line_index = 0usize;
    while line_index < lines.len() {
        if next_function < functions.len() && functions[next_function].header_line == line_index {
            let function = &functions[next_function];
            if live_functions[next_function] {
                let plan = analyses[next_function]
                    .as_ref()
                    .and_then(|analysis| analysis.plan.as_ref());
                match plan {
                    Some(plan) => {
                        let header = lines[function.header_line];
                        out.push_str(header);
                        if !header.ends_with('\n') {
                            out.push('\n');
                        }
                        let body = &lines[function.body.clone()];
                        for (block_index, (start, end)) in
                            plan.blocks_snapshot.iter().enumerate()
                        {
                            if !plan.live[block_index] {
                                continue;
                            }
                            let mut idx = *start;
                            while idx < *end {
                                if let Some((last, replacement)) =
                                    plan.term_rewrites.get(&idx)
                                {
                                    out.push_str(replacement);
                                    idx = (*last).max(idx) + 1;
                                } else if let Some(rewritten) = plan.phi_rewrites.get(&idx) {
                                    out.push_str(rewritten);
                                    idx += 1;
                                } else {
                                    out.push_str(body[idx]);
                                    idx += 1;
                                }
                            }
                        }
                        let close = lines[function.close_line];
                        out.push_str(close);
                        if !close.ends_with('\n') && function.close_line + 1 < lines.len() {
                            out.push('\n');
                        }
                    }
                    None => {
                        for idx in function.header_line..=function.close_line {
                            out.push_str(lines[idx]);
                        }
                    }
                }
            }
            line_index = function.close_line + 1;
            next_function += 1;
        } else {
            out.push_str(lines[line_index]);
            line_index += 1;
        }
    }
    Some(out)
}
