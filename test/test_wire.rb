# frozen_string_literal: true

require "minitest/autorun"
require "r2r_core"

# R2rCore::Wire: the shape text, the fingerprint it hashes to, the optional spellings, and the refusals.
class TestWire < Minitest::Test
  W = R2rCore::Wire

  def rec(name, *fields) = { "name" => name, "fields" => fields.map { |n, t, o| { "name" => n, "type" => t, "optional" => o }.compact } }

  NOTE = ["Note", ["id", "i64"], ["body", "string", true], ["tags", "string_list"]].freeze
  POINT = ["Point", ["x", "f64"], ["y", "f64"]].freeze
  FLAGS = ["Flags", ["on", "bool"], ["count", "i32"], ["ids", "i64_list", true], ["weights", "f64_list"]].freeze

  def test_shape_text
    assert_equal "r2r1;Note{id:i64,body:string?,tags:string_list}", W.shape(rec(*NOTE))
    assert_equal "r2r1;Flags{on:bool,count:i32,ids:i64_list?,weights:f64_list}", W.shape(rec(*FLAGS))
  end

  # Pinned: a change here is a wire-format change. Cross-checked with `printf %s SHAPE | sha256sum | cut -c1-16`.
  def test_golden_fingerprints
    assert_equal "e3cf9b4a644deccd", W.fingerprint(rec(*NOTE))
    assert_equal "04019de56aa363c7", W.fingerprint(rec(*POINT))
    assert_equal "6f1ab1b4f384eab1", W.fingerprint(rec(*FLAGS))
  end

  def test_every_shape_change_moves_the_fingerprint
    base = W.fingerprint(rec(*NOTE))
    renamed_field = W.fingerprint(rec("Note", ["ident", "i64"], ["body", "string", true], ["tags", "string_list"]))
    renamed_record = W.fingerprint(rec("Memo", *NOTE.drop(1)))
    reordered = W.fingerprint(rec("Note", ["body", "string", true], ["id", "i64"], ["tags", "string_list"]))
    retyped = W.fingerprint(rec("Note", ["id", "i32"], ["body", "string", true], ["tags", "string_list"]))
    optioned = W.fingerprint(rec("Note", ["id", "i64"], ["body", "string"], ["tags", "string_list"]))
    all = [base, renamed_field, renamed_record, reordered, retyped, optioned]
    assert_equal all.size, all.uniq.size
  end

  def test_constraints_and_defaults_stay_out_of_the_shape
    plain = rec(*NOTE)
    rich = { "name" => "Note", "fields" => [{ "name" => "id", "type" => "i64", "min" => 0, "default" => 1 },
                                            { "name" => "body", "type" => "string", "optional" => true, "max_length" => 9 },
                                            { "name" => "tags", "type" => "string_list", "max_items" => 3 }] }
    assert_equal W.fingerprint(plain), W.fingerprint(rich)
  end

  def test_the_three_optional_spellings_agree
    a = { "name" => "N", "fields" => [{ "name" => "b", "type" => "string", "optional" => true }] }
    b = { "name" => "N", "fields" => [{ "name" => "b", "type" => "string?" }] }
    c = { "name" => "N", "fields" => [{ "name" => "b", "type" => "opt<string>" }] }
    assert_equal "r2r1;N{b:string?}", W.shape(a)
    [b, c].each do |other|
      assert_equal W.shape(a), W.shape(other)
      assert_equal W.fingerprint(a), W.fingerprint(other)
      assert_equal W.emit(a), W.emit(other)
    end
  end

  def test_a_doubly_optional_type_is_refused
    e = assert_raises(ArgumentError) { W.shape(rec("N", ["b", "opt<string?>"])) }
    assert_includes e.message, "not on the wire yet"
  end

  # Every name in the type tables this project can reach, as on the wire or not. R2rCore may not require a dialect or
  # r2r-laws, so Laws::Domain::TYPES and AxumDsl::Db::SCALARS are not reachable from here: their names are listed by hand
  # below (the laws project checks the same set against Laws::Domain in its own test).
  def test_every_type_table_name_is_on_the_wire_or_not_yet
    reachable = R2rCore::CompositeTypes::VALUES.keys
    assert_equal %w[string i64 f64 bool string_list i64_list f64_list], reachable
    reachable.each { |t| assert W.on_wire?(t), "#{t} (CompositeTypes::VALUES) should be on the wire" }
    # KE2: map(V) is on the wire for a scalar, list or record V; a record name only once the record is known.
    %w[map(i64) map(string_list) map(string)].each { |t| assert W.on_wire?(t), "#{t} should be on the wire" }
    assert W.on_wire?("list(Address)", "Address" => {})
    assert W.on_wire?("map(Address)", "Address" => {})
    %w[i32].each { |t| assert W.on_wire?(t), "#{t} (Laws::Domain::TYPES, by hand) should be on the wire" }
    # AxumDsl::Db::SCALARS (by hand) and the composite and opaque field forms: not on the wire yet.
    %w[time datetime date text json uuid map(map(i64)) map(Address) list(Address) Address Json::Value
       list(Html::Row) list(i64) map(list(Address))].each do |t|
      refute W.on_wire?(t), "#{t} is not on the wire yet"
    end
  end

  def test_unsupported_types_are_refused_by_name
    %w[time Mod::Name map(time) string_set].each do |t|
      e = assert_raises(ArgumentError) { W.shape(rec("Bad", ["when", t])) }
      assert_includes e.message, "Bad.when"
      assert_includes e.message, "`#{t}`"
      assert_includes e.message, "not on the wire yet"
    end
    assert_raises(ArgumentError) { W.shape(rec("Empty")) }
  end

  def test_emit_has_the_struct_and_the_codec
    rust = W.emit(rec(*NOTE))
    assert_includes rust, "pub struct Note {"
    assert_includes rust, "pub body: Option<String>,"
    assert_includes rust, "pub tags: Vec<String>,"
    assert_includes rust, "pub const FINGERPRINT: [u8; 8] = [0xe3, 0xcf, 0x9b, 0x4a, 0x64, 0x4d, 0xec, 0xcd];"
    assert_includes rust, "pub fn wire_eq(&self, other: &Self) -> bool {"
    %w[encode decode to_frame from_frame].each { |fn| assert_includes rust, "pub fn #{fn}(" }
    assert_includes rust, "wire::put_i64(o, *&self.id);"
  end

  # ---- KE2: nested records, list(Record), map(V), constraints on decode (proposed rules, not owner decisions) ----

  USER = { "name" => "User", "fields" => [{ "name" => "name", "type" => "string" }] }.freeze
  NESTED = ["Note", ["id", "i64"], ["author", "User"]].freeze

  def test_nested_shape_text_includes_the_nested_record_in_full
    assert_equal "r2r1;Note{id:i64,author:User{name:string}}", W.shape(rec(*NESTED), "User" => USER)
    assert_equal "8cb15ae451e95f9b", W.fingerprint(rec(*NESTED), "User" => USER) # printf %s SHAPE | sha256sum | cut -c1-16
    post = rec("Post", ["author", "User"], ["replies", "list(User)", true], ["meta", "map(i64)"], ["by", "map(User)"])
    assert_equal "r2r1;Post{author:User{name:string},replies:list(User{name:string})?,meta:map(i64),by:map(User{name:string})}",
                 W.shape(post, "User" => USER)
  end

  def test_a_nested_shape_change_moves_the_parent_fingerprint
    base = W.fingerprint(rec(*NESTED), "User" => USER)
    grown = rec("User", ["name", "string"], ["age", "i32"])
    renamed = rec("User", ["nick", "string"])
    moved = [W.fingerprint(rec(*NESTED), "User" => grown), W.fingerprint(rec(*NESTED), "User" => renamed)]
    assert_equal "bfbf7a1f7ce08fdb", moved[0]
    assert_equal 3, (moved + [base]).uniq.size
    as_list = W.fingerprint(rec("Note", ["id", "i64"], ["author", "list(User)"]), "User" => USER)
    as_map = W.fingerprint(rec("Note", ["id", "i64"], ["author", "map(User)"]), "User" => USER)
    assert_equal 3, [base, as_list, as_map].uniq.size
  end

  def test_unknown_nested_record_is_refused_by_name
    e = assert_raises(ArgumentError) { W.shape(rec(*NESTED)) }
    assert_includes e.message, "Note.author"
    assert_includes e.message, "not on the wire yet"
  end

  def test_recursion_and_depth_are_refused_by_name
    a = rec("A", ["b", "B"])
    b = rec("B", ["a", "A"])
    e = assert_raises(ArgumentError) { W.shape(a, "A" => a, "B" => b) }
    assert_includes e.message, "recursive"
    assert_includes e.message, "A > B > A"
    chain = (1..W::MAX_DEPTH + 1).to_h { |i| ["R#{i}", rec("R#{i}", ["n", i > W::MAX_DEPTH ? "i64" : "R#{i + 1}"])] }
    e = assert_raises(ArgumentError) { W.shape(chain["R1"], chain) }
    assert_includes e.message, "nesting depth limit"
    ok = chain.first(W::MAX_DEPTH).to_h
    ok["R#{W::MAX_DEPTH}"] = rec("R#{W::MAX_DEPTH}", ["n", "i64"])
    assert W.shape(ok["R1"], ok).start_with?("r2r1;R1{")
  end

  def keyed(extra = {}) = { "name" => "Key", "fields" => [{ "name" => "name", "type" => "string" },
                                                            { "name" => "next", "type" => "Key?" }.merge(extra)] }

  def two_cycle
    a = { "name" => "A", "fields" => [{ "name" => "name", "type" => "string" }, { "name" => "b", "type" => "B?" }] }
    b = { "name" => "B", "fields" => [{ "name" => "a", "type" => "A?", "max_depth" => 4 }] }
    [a, { "A" => a, "B" => b }]
  end

  def test_recursion_needs_max_depth_on_the_cycle
    key = keyed
    e = assert_raises(ArgumentError) { W.shape(key, "Key" => key) }
    assert_includes e.message, "Key is recursive (Key > Key)"
    assert_includes e.message, "add `max_depth:` to a field on the cycle"
    a = rec("A", ["b", "B"])
    e = assert_raises(ArgumentError) { W.shape(a, "A" => a, "B" => rec("B", ["a", "A", true])) }
    assert_includes e.message, "A > B > A"
  end

  def test_max_depth_is_refused_off_a_cycle
    e = assert_raises(ArgumentError) { W.shape({ "name" => "N", "fields" => [{ "name" => "id", "type" => "i64", "max_depth" => 3 }] }) }
    assert_includes e.message, "N.id"
    assert_includes e.message, "reaches a record on a cycle"
    n = { "name" => "N", "fields" => [{ "name" => "u", "type" => "User", "max_depth" => 3 }] }
    e = assert_raises(ArgumentError) { W.shape(n, "User" => USER) }
    assert_includes e.message, "N.u"
    e = assert_raises(ArgumentError) { W.shape(keyed("max_depth" => 0), "Key" => keyed("max_depth" => 0)) }
    assert_includes e.message, "1 to 1024"
  end

  def test_a_cycle_with_nothing_optional_is_uninhabitable
    key = { "name" => "Key", "fields" => [{ "name" => "next", "type" => "Key", "max_depth" => 4 }] }
    e = assert_raises(ArgumentError) { W.shape(key, "Key" => key) }
    assert_includes e.message, "Key > Key"
    assert_includes e.message, "cannot hold a finite value"
  end

  def test_recursive_shape_text
    key = keyed("max_depth" => 8)
    assert_equal "r2r1;Key{name:string,next:^1?@8}", W.shape(key, "Key" => key)
    a, records = two_cycle
    assert_equal "r2r1;A{name:string,b:B{a:^2?@4}?}", W.shape(a, records)
    assert_equal W.fingerprint(key, "Key" => key), W.fingerprint(keyed("max_depth" => 8), "Key" => keyed("max_depth" => 8))
    refute_equal W.fingerprint(key, "Key" => key), W.fingerprint(keyed("max_depth" => 9), "Key" => keyed("max_depth" => 9))
    tree = { "name" => "Tree", "fields" => [{ "name" => "kids", "type" => "list(Tree)", "max_depth" => 3 }] }
    assert_equal "r2r1;Tree{kids:list(^1)@3}", W.shape(tree, "Tree" => tree)
  end

  def test_emit_recursive_record_boxes_and_checks_depth
    key = keyed("max_depth" => 8)
    rust = W.emit(key, "Key" => key)
    assert_includes rust, "pub next: Option<Box<Key>>,"
    assert_includes rust, "Box::new("
    assert_includes rust, 'dp.enter("Key.next", 8)'
    assert_includes rust, "nested deeper than max_depth 8"
    tree = { "name" => "Tree", "fields" => [{ "name" => "kids", "type" => "list(Tree)", "max_depth" => 3 }] }
    rust = W.emit(tree, "Tree" => tree)
    assert_includes rust, "pub kids: Vec<Tree>,"
    refute_includes rust, "Box<"
    a, records = two_cycle
    rust = W.emit(a, records)
    assert_includes rust, "pub b: Option<Box<B>>,"
    assert_includes rust, 'dp.enter("B.a", 4)'
  end

  def test_emit_nested_list_and_map
    post = rec("Post", ["author", "User"], ["replies", "list(User)"], ["meta", "map(i64)"])
    rust = W.emit(post, "User" => USER)
    assert rust.index("pub struct User {") < rust.index("pub struct Post {"), "nested records are emitted first"
    assert_includes rust, "pub author: User,"
    assert_includes rust, "pub replies: Vec<User>,"
    assert_includes rust, "pub meta: std::collections::BTreeMap<String, i64>,"
    assert_includes rust, "pub fn put_into(&self, o: &mut Vec<u8>)"
    assert_includes rust, "pub fn read_from(r: &mut wire::Reader, p: &str)"
    assert_includes rust, "map keys are not in sorted order"
    assert_includes rust, "duplicate map key"
    refute_includes rust, "unsafe"
  end

  def test_constraints_are_checked_on_decode
    note = { "name" => "Note", "fields" => [
      { "name" => "id", "type" => "i64", "min" => 0, "max" => 9 },
      { "name" => "tag", "type" => "string?", "min_length" => 1, "max_length" => 8, "enum" => %w[a bb] },
      { "name" => "ids", "type" => "i64_list", "min_items" => 1, "max_items" => 3, "max" => 5 },
      { "name" => "ratio", "type" => "f64", "min" => 0.5 }
    ] }
    rust = W.emit(note)
    assert_includes rust, "wire::in_range(x, Some(0i64), Some(9i64))"
    assert_includes rust, "wire::chars_between(&x, Some(1), Some(8))"
    assert_includes rust, 'wire::one_of(&x, &["a", "bb"])'
    assert_includes rust, "wire::items(n, Some(1), Some(3))"
    assert_includes rust, "wire::in_range(x, Some(0.5f64), None)"
    assert_includes rust, "wire::Fault::at(wire::join(p, \"id\"), w)"
  end

  def test_constraints_that_do_not_apply_are_refused_by_name
    bad = ->(f) { assert_raises(ArgumentError) { W.shape({ "name" => "N", "fields" => [f] }) }.message }
    assert_includes bad.({ "name" => "s", "type" => "string", "min" => 1 }), "N.s: `min:`"
    assert_includes bad.({ "name" => "n", "type" => "i64", "max_length" => 1 }), "N.n: `max_length:`"
    assert_includes bad.({ "name" => "n", "type" => "i64", "max_items" => 1 }), "N.n: `max_items:`"
    assert_includes bad.({ "name" => "s", "type" => "string", "pattern" => "a+" }), "no regex"
  end

  def test_runtime_is_the_rust_file

    rt = W.runtime
    assert_includes rt, "pub mod wire {"
    refute_includes rt, "unsafe"
  end
end
