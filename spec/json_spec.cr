require "./spec_helper"

describe Libyaml::JsonConverter do
  it "resolves YAML 1.2.2 Core Schema scalars" do
    yaml = <<-YAML
      null1:
      null2: ~
      null3: null
      null4: Null
      null5: NULL
      bool_t: true
      bool_T: True
      bool_f: false
      bool_F: FALSE
      yn_yes: yes
      yn_no: no
      yn_on: on
      yn_off: off
      dec: 42
      neg: -7
      leading_zero: 0123
      oct: 0o123
      hex: 0x1f
      flt: 3.14
      sci: 1.5e2
      quoted_num: "42"
      quoted_bool: "true"
      quoted_null: "null"
      explicit_str: !!str 123
      sexagesimal: 12:34
      arr: [1, 2, 3]
    YAML

    any = Libyaml.to_json_any(yaml)
    any["null1"].raw.should be_nil
    any["null2"].raw.should be_nil
    any["null3"].raw.should be_nil
    any["null4"].raw.should be_nil
    any["null5"].raw.should be_nil
    any["bool_t"].raw.should eq(true)
    any["bool_T"].raw.should eq(true)
    any["bool_f"].raw.should eq(false)
    any["bool_F"].raw.should eq(false)
    any["yn_yes"].raw.should eq("yes")
    any["yn_no"].raw.should eq("no")
    any["yn_on"].raw.should eq("on")
    any["yn_off"].raw.should eq("off")
    any["dec"].raw.should eq(42_i64)
    any["neg"].raw.should eq(-7_i64)
    any["leading_zero"].raw.should eq(123_i64)
    any["oct"].raw.should eq(83_i64)
    any["hex"].raw.should eq(31_i64)
    any["flt"].raw.should eq(3.14)
    any["sci"].raw.should eq(150.0)
    any["quoted_num"].raw.should eq("42")
    any["quoted_bool"].raw.should eq("true")
    any["quoted_null"].raw.should eq("null")
    any["explicit_str"].raw.should eq("123")
    any["sexagesimal"].raw.should eq("12:34")
    any["arr"].as_a.map(&.as_i64).should eq([1_i64, 2_i64, 3_i64])

    # Round-trips cleanly as valid JSON
    JSON.parse(Libyaml.to_json(yaml))["dec"].as_i.should eq(42)
  end

  it "returns null JSON for empty input" do
    Libyaml.to_json("").should eq("null")
    Libyaml.to_json_any("   \n# comment\n").raw.should be_nil
  end

  it "rejects cyclic aliases and alias bombs" do
    expect_raises(Libyaml::Error, /undefined alias/) do
      Libyaml.to_json_any("a: &a [*a]\n")
    end

    expect_raises(Libyaml::Error, /cyclic/) do
      doc = Libyaml::Document.new
      seq = doc.add_sequence
      doc.nodes[seq - 1].as(Libyaml::SequenceNode).items << seq
      Libyaml::JsonConverter.to_json_any(doc)
    end

    bomb = <<-YAML
      a: &a ["x", "x", "x", "x", "x"]
      b: &b [*a, *a, *a, *a, *a]
      c: &c [*b, *b, *b, *b, *b]
      d: &d [*c, *c, *c, *c, *c]
    YAML
    expect_raises(Libyaml::Error, /limit/) do
      Libyaml.to_json_any(bomb, max_nodes: 200)
    end
  end
end
