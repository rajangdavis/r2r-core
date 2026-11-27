# frozen_string_literal: true

module R2rCore
  # Rust text shared by the dialects that emit integer arithmetic and String#to_i / Integer(): one copy, included
  # by rmcp_dsl and clap_dsl in their Emit modules. No dialect dependency, so no host binding.
  module RustSnippets

    # Overflow-checked integer arithmetic. Ruby integers never overflow, so rather than panic
    # (debug) or wrap (release), a failing operation returns text that says what went wrong,
    # where, and how to fix it. Only the operations a server actually uses are emitted (one small
    # function per operation and type), so generated code has no unused items and rustc's
    # dead-code warning stays a real check on this generator.
    ARITH_ERROR = <<~'RS'
      fn arith_error(op: &str, a: impl std::fmt::Display, b: impl std::fmt::Display, b_is_zero: bool, ty: &str, min: i128, max: i128, at: &str) -> String {
          if b_is_zero && (op == "/" || op == "%") {
              format!("error: division by zero at {at}: {a} {op} 0. Fix: check that the divisor is not zero before dividing, or reject that input.")
          } else {
              let fix = if ty == "i64" {
                  "i64 is already the widest integer type here, so limit the input range before this operation"
              } else {
                  "declare the field as :i64 for a wider range, or limit the input range before this operation"
              };
              format!("error: integer overflow at {at}: {a} {op} {b} does not fit in {ty} ({min}..={max}). Fix: {fix}.")
          }
      }
    RS

    # kind => [operator shown in messages, Rust expression over a and b returning an Option].
    # fdiv / fmod round down like Ruby; div / rem truncate like Rust (Rust::Int32 operands).
    CHECKED_BIN = {
      "add" => ["+", "a.checked_add(b)"],
      "sub" => ["-", "a.checked_sub(b)"],
      "mul" => ["*", "a.checked_mul(b)"],
      "div" => ["/", "a.checked_div(b)"],
      "rem" => ["%", "a.checked_rem(b)"],
      "fdiv" => ["/", "a.checked_div(b).and_then(|q| { let r = a % b; if r != 0 && ((r < 0) != (b < 0)) { q.checked_sub(1) } else { Some(q) } })"],
      "fmod" => ["%", "a.checked_rem(b).and_then(|r| if r != 0 && ((r < 0) != (b < 0)) { r.checked_add(b) } else { Some(r) })"]
    }.freeze

    # String#to_i with Ruby's rules (leading whitespace, optional sign, digits with single underscores
    # between them, stop at anything else, no digits is 0), returning an i64. A value that does not
    # fit is an error: Ruby would return a bignum, and a silent wrong number is worse. The shim catalog
    # test (bin/gen_shim_tests) pastes this same text, so Ruby and Rust are compared on its examples.
    STR_TO_I = <<~'RS'
      fn str_to_i(s: &str, at: &str) -> Result<i64, String> {
          let mut chars = s
              .trim_start_matches(|c: char| matches!(c, ' ' | '\t' | '\n' | '\u{b}' | '\u{c}' | '\r'))
              .chars()
              .peekable();
          let negative = match chars.peek() {
              Some('-') => {
                  chars.next();
                  true
              }
              Some('+') => {
                  chars.next();
                  false
              }
              _ => false,
          };
          let mut value: i128 = 0;
          let mut overflow = false;
          let mut after_digit = false;
          while let Some(&c) = chars.peek() {
              if c.is_ascii_digit() {
                  chars.next();
                  after_digit = true;
                  if !overflow {
                      match value.checked_mul(10).and_then(|v| v.checked_add(c as i128 - '0' as i128)) {
                          Some(v) if v <= i64::MAX as i128 + 1 => value = v,
                          _ => overflow = true,
                      }
                  }
              } else if c == '_' && after_digit {
                  chars.next();
                  match chars.peek() {
                      Some(d) if d.is_ascii_digit() => {}
                      _ => break,
                  }
              } else {
                  break;
              }
          }
          let signed = if negative { -value } else { value };
          if overflow || signed > i64::MAX as i128 || signed < i64::MIN as i128 {
              return Err(format!(
                  "error: integer overflow at {at}: {s:?} does not fit in i64 ({}..={}). Fix: check the length of the input before converting it.",
                  i64::MIN,
                  i64::MAX
              ));
          }
          Ok(signed as i64)
      }
    RS

    # Integer(text, 10): strict decimal parsing. Surrounding whitespace, a sign and single underscores
    # between digits are accepted; anything else is an error, as Ruby raises ArgumentError. i64 result,
    # with an overflow error instead of a bignum. Pasted into the shim test file like STR_TO_I.
    STR_TO_INT = <<~'RS'
      fn str_to_int(s: &str, at: &str) -> Result<i64, String> {
          let t = s.trim_matches(|c: char| matches!(c, ' ' | '\t' | '\n' | '\u{b}' | '\u{c}' | '\r'));
          let (negative, digits) = match t.as_bytes().first() {
              Some(b'-') => (true, &t[1..]),
              Some(b'+') => (false, &t[1..]),
              _ => (false, t),
          };
          let well_formed = !digits.is_empty()
              && !digits.starts_with('_')
              && !digits.ends_with('_')
              && !digits.contains("__")
              && digits.chars().all(|c| c.is_ascii_digit() || c == '_');
          if !well_formed {
              return Err(format!("error: invalid value for Integer(): {s:?} at {at}"));
          }
          let mut value: i128 = 0;
          for c in digits.chars().filter(|c| *c != '_') {
              match value.checked_mul(10).and_then(|v| v.checked_add(c as i128 - '0' as i128)) {
                  Some(v) if v <= i64::MAX as i128 + 1 => value = v,
                  _ => {
                      return Err(format!(
                          "error: integer overflow at {at}: {s:?} does not fit in i64 ({}..={}). Fix: check the length of the input before converting it.",
                          i64::MIN,
                          i64::MAX
                      ))
                  }
              }
          }
          let signed = if negative { -value } else { value };
          if signed > i64::MAX as i128 || signed < i64::MIN as i128 {
              return Err(format!(
                  "error: integer overflow at {at}: {s:?} does not fit in i64 ({}..={}). Fix: check the length of the input before converting it.",
                  i64::MIN,
                  i64::MAX
              ));
          }
          Ok(signed as i64)
      }
    RS
  end
end
