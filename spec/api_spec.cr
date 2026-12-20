require "./spec_helper"

describe Libyaml do
  describe "Parser#scan" do
    it "produces tokens and then nil" do
      parser = Libyaml::Parser.new("a: [1, &x 'two']\n")
      types = [] of Libyaml::TokenType
      while token = parser.scan
        types << token.type
      end
      types.should eq([
        Libyaml::TokenType::StreamStart, Libyaml::TokenType::BlockMappingStart,
        Libyaml::TokenType::Key, Libyaml::TokenType::Scalar, Libyaml::TokenType::Value,
        Libyaml::TokenType::FlowSequenceStart, Libyaml::TokenType::Scalar,
        Libyaml::TokenType::FlowEntry, Libyaml::TokenType::Anchor, Libyaml::TokenType::Scalar,
        Libyaml::TokenType::FlowSequenceEnd, Libyaml::TokenType::BlockEnd,
        Libyaml::TokenType::StreamEnd,
      ])
      parser.scan.should be_nil
    end
  end

  describe "Parser#parse" do
    it "reads from String, Bytes and IO" do
      expected = Libyaml.parse("- a\n").map(&.type)
      Libyaml.parse("- a\n".to_slice).map(&.type).should eq(expected)
      Libyaml.parse(IO::Memory.new("- a\n")).map(&.type).should eq(expected)
      expected.should eq([
        Libyaml::EventType::StreamStart, Libyaml::EventType::DocumentStart,
        Libyaml::EventType::SequenceStart, Libyaml::EventType::Scalar,
        Libyaml::EventType::SequenceEnd, Libyaml::EventType::DocumentEnd,
        Libyaml::EventType::StreamEnd,
      ])
    end

    it "resolves tag handles and reports styles" do
      events = Libyaml.parse("%TAG !e! tag:example.com,2000:\n--- !e!foo \"bar\"\n")
      events[1].tag_directives.should eq([Libyaml::TagDirective.new("!e!", "tag:example.com,2000:")])
      scalar = events[2]
      scalar.tag.should eq("tag:example.com,2000:foo")
      scalar.value.should eq("bar")
      scalar.scalar_style.should eq(Libyaml::ScalarStyle::DoubleQuoted)
    end

    it "detects UTF-16" do
      input = "\uFEFFa: é\n".encode("UTF-16LE")
      parser = Libyaml::Parser.new(input)
      values = [] of String
      parser.each_event { |e| values << e.value.not_nil! if e.type.scalar? }
      values.should eq(["a", "é"])
      parser.encoding.should eq(Libyaml::Encoding::UTF16LE)
    end

    it "raises a ScannerError with marks, then returns nil" do
      parser = Libyaml::Parser.new("a: 'b\n")
      error = expect_raises(Libyaml::ScannerError) do
        parser.each_event { }
      end
      error.problem.should eq("found unexpected end of stream")
      error.context.should eq("while scanning a quoted scalar")
      error.context_mark.should eq(Libyaml::Mark.new(3, 0, 3))
      error.message.should eq("while scanning a quoted scalar at line 1, column 4: " \
                              "found unexpected end of stream at line 2, column 1")
      parser.parse.should be_nil
    end

    it "raises a ParserError" do
      error = expect_raises(Libyaml::ParserError) { Libyaml.parse("[a, b") }
      error.context.should eq("while parsing a flow sequence")
    end

    it "scans deeply nested flow collections in linear time" do
      depth = 50_000
      events = Libyaml.parse("[" * depth + "]" * depth)
      events.count(&.type.sequence_start?).should eq(depth)
    end

    it "does not share the tag directives of events" do
      Libyaml::Event.document_start.tag_directives << Libyaml::TagDirective.new("!a!", "b")
      Libyaml::Event.document_start.tag_directives.should be_empty
    end

    it "raises a ReaderError on invalid UTF-8" do
      error = expect_raises(Libyaml::ReaderError) { Libyaml.parse(Bytes[0x61, 0xff, 0x0a]) }
      error.offset.should eq(1)
      error.value.should eq(0xff)
    end
  end

  describe "Parser#load" do
    it "composes documents" do
      docs = Libyaml.load_all("a: &x [1, 2]\nb: *x\n--- second\n")
      docs.size.should eq(2)

      root = docs[0].root.as(Libyaml::MappingNode)
      root.tag.should eq(Libyaml::MAP_TAG)
      root.pairs.size.should eq(2)
      seq = docs[0].node(root.pairs[0].value).as(Libyaml::SequenceNode)
      seq.items.map { |id| docs[0].node(id).as(Libyaml::ScalarNode).value }.should eq(["1", "2"])
      # The alias refers to the very same node.
      root.pairs[1].value.should eq(root.pairs[0].value)

      docs[1].root.as(Libyaml::ScalarNode).value.should eq("second")
      docs[1].start_implicit?.should be_false
    end

    it "returns nil for an empty stream" do
      Libyaml.load("").should be_nil
    end

    it "raises a ComposerError on an undefined alias" do
      error = expect_raises(Libyaml::ComposerError) { Libyaml.load("a: *nope\n") }
      error.problem.should eq("found undefined alias")
    end

    it "returns nil after a ComposerError" do
      parser = Libyaml::Parser.new("---\n*missing\n---\nok\n")
      expect_raises(Libyaml::ComposerError) { parser.load }
      parser.load.should be_nil
      parser.parse.should be_nil
    end
  end

  describe "Emitter" do
    it "emits events" do
      events = [
        Libyaml::Event.stream_start,
        Libyaml::Event.document_start,
        Libyaml::Event.mapping_start,
        Libyaml::Event.scalar("key"),
        Libyaml::Event.sequence_start(style: Libyaml::SequenceStyle::Flow),
        Libyaml::Event.scalar("1"),
        Libyaml::Event.scalar("multi\nline", style: Libyaml::ScalarStyle::Literal),
        Libyaml::Event.sequence_end,
        Libyaml::Event.mapping_end,
        Libyaml::Event.document_end,
        Libyaml::Event.stream_end,
      ]
      Libyaml.emit(events).should eq("key: [1, \"multi\\nline\"]\n")
    end

    it "round-trips through the parser" do
      source = "- a\n- b: c\n  d:\n  - e\n  - 'f g'\n- |\n  literal\n  text\n"
      Libyaml.emit(Libyaml.parse(source)).should eq(source)
    end

    it "raises an EmitterError on an unexpected event" do
      emitter = Libyaml::Emitter.new(IO::Memory.new)
      error = expect_raises(Libyaml::EmitterError) do
        # The emitter looks one event ahead after DOCUMENT-START.
        emitter.emit(Libyaml::Event.document_start)
        emitter.emit(Libyaml::Event.scalar("x"))
      end
      error.problem.should eq("expected STREAM-START")
    end

    it "dumps documents, generating anchors for shared nodes" do
      doc = Libyaml::Document.new
      root = doc.add_mapping
      shared = doc.add_sequence(style: Libyaml::SequenceStyle::Flow)
      doc.append_sequence_item(shared, doc.add_scalar("x"))
      doc.append_mapping_pair(root, doc.add_scalar("a"), shared)
      doc.append_mapping_pair(root, doc.add_scalar("b"), shared)
      doc.append_mapping_pair(root, doc.add_scalar("n"), doc.add_scalar("1", Libyaml::INT_TAG))

      Libyaml.dump(doc).should eq("a: &id001 [x]\nb: *id001\nn: !!int 1\n")
    end

    it "rejects a document referring to a nonexistent node" do
      doc = Libyaml::Document.new
      seq = doc.add_sequence
      doc.nodes[seq - 1].as(Libyaml::SequenceNode).items << 0
      error = expect_raises(Libyaml::EmitterError) { Libyaml.dump(doc) }
      error.problem.should eq("document refers to a nonexistent node (id 0)")
    end

    it "honours the settings" do
      doc = Libyaml.load("a: [1, 2]\n").not_nil!
      output = String.build do |io|
        Libyaml.dump(doc, io) { |emitter| emitter.canonical = true }
      end
      output.should eq("---\n!!map {\n  ? !!str \"a\"\n  : !!seq [\n    !!str \"1\",\n    !!str \"2\",\n  ],\n}\n")
    end
  end

  describe "Document" do
    it "validates node ids" do
      doc = Libyaml::Document.new
      scalar = doc.add_scalar("x")
      expect_raises(ArgumentError) { doc.append_sequence_item(scalar, scalar) }
      doc.node(0).should be_nil
      doc.node(2).should be_nil
    end
  end

  # Bugs of the C LibYAML 0.2.5 that the port does not reproduce.
  describe "fixes over the C library" do
    it "parses an empty key in a flow sequence" do
      {"[?]" => ["", ""], "[? : v]" => ["", "v"], "[? , a]" => ["", "", "a"]}.each do |source, values|
        scalars = Libyaml.parse(source).select(&.type.scalar?).map(&.value)
        scalars.should eq(values)
      end
      expect_raises(Libyaml::ParserError) { Libyaml.parse("[? ] ]") }
    end

    it "escapes flow indicators in shorthand tags" do
      events = [
        Libyaml::Event.stream_start,
        Libyaml::Event.document_start,
        Libyaml::Event.sequence_start(style: Libyaml::SequenceStyle::Flow),
        Libyaml::Event.scalar("x", tag: "tag:yaml.org,2002:a,b]c", plain_implicit: false, quoted_implicit: false),
        Libyaml::Event.sequence_end,
        Libyaml::Event.document_end,
        Libyaml::Event.stream_end,
      ]
      output = Libyaml.emit(events)
      output.should eq("[!!a%2Cb%5Dc x]\n")
      scalars = Libyaml.parse(output).select(&.type.scalar?)
      scalars.map(&.tag).should eq(["tag:yaml.org,2002:a,b]c"])
    end

    it "does not wrap the more-indented lines of a folded scalar" do
      value = " " + "a" * 81 + " b"
      events = [
        Libyaml::Event.stream_start,
        Libyaml::Event.document_start,
        Libyaml::Event.scalar(value, style: Libyaml::ScalarStyle::Folded),
        Libyaml::Event.document_end,
        Libyaml::Event.stream_end,
      ]
      Libyaml.parse(Libyaml.emit(events)).find!(&.type.scalar?).value.should eq(value)
    end

    it "keeps a NUL in a tag" do
      events = Libyaml.parse("!<a%00b> c\n")
      events.find!(&.type.scalar?).tag.should eq("a\0b")
      Libyaml.emit(events).should eq("!<a%00b> c\n")
    end

    it "rejects URI escapes that are not valid UTF-8" do
      {"!<%C0%80> c"       => "found an invalid length of a UTF-8 sequence",
       "!<%ED%A0%80> c"    => "found an invalid Unicode character",
       "!<%F4%90%80%80> c" => "found an invalid Unicode character"}.each do |source, problem|
        error = expect_raises(Libyaml::ScannerError) { Libyaml.parse(source) }
        error.problem.should eq(problem)
      end
      Libyaml.parse("!<%C3%A9> c").find!(&.type.scalar?).tag.should eq("é")
    end

    it "rejects surrogates handed to the emitter" do
      emitter = Libyaml::Emitter.new(IO::Memory.new)
      emitter.emit(Libyaml::Event.stream_start)
      emitter.emit(Libyaml::Event.document_start)
      error = expect_raises(Libyaml::EmitterError) do
        emitter.emit(Libyaml::Event.scalar(String.new(Bytes[0xED, 0xA0, 0x80])))
        emitter.emit(Libyaml::Event.document_end)
      end
      error.problem.should eq("invalid UTF-8 sequence")
    end

    it "does not keep a failed event in the emitter queue" do
      io = IO::Memory.new
      emitter = Libyaml::Emitter.new(io)
      emitter.emit(Libyaml::Event.stream_start)
      emitter.emit(Libyaml::Event.document_start)
      expect_raises(Libyaml::EmitterError) do
        emitter.emit(Libyaml::Event.scalar("x", anchor: "not valid"))
      end
      emitter.emit(Libyaml::Event.scalar("unused"))
      emitter.emit(Libyaml::Event.document_end)
      emitter.emit(Libyaml::Event.stream_end)
      io.to_s.should eq("unused\n")
    end

    it "accepts an unlimited width after the stream is started" do
      io = IO::Memory.new
      emitter = Libyaml::Emitter.new(io)
      emitter.emit(Libyaml::Event.stream_start)
      emitter.width = -1
      emitter.emit(Libyaml::Event.document_start)
      emitter.emit(Libyaml::Event.scalar("a b c"))
      emitter.emit(Libyaml::Event.document_end)
      emitter.emit(Libyaml::Event.stream_end)
      io.to_s.should eq("a b c\n")
    end

    it "returns nil from #scan after an error" do
      parser = Libyaml::Parser.new("'a")
      expect_raises(Libyaml::ScannerError) { while parser.scan; end }
      parser.scan.should be_nil
    end

    it "loads deeply nested documents" do
      depth = 100_000
      doc = Libyaml.load("[" * depth + "]" * depth).not_nil!
      doc.nodes.size.should eq(depth)
    end

    it "dumps nested documents" do
      # The output grows quadratically with the depth (indentation), so the
      # depth is kept moderate here.
      depth = 2_000
      doc = Libyaml.load("[" * depth + "]" * depth).not_nil!
      Libyaml.load(Libyaml.dump(doc)).not_nil!.nodes.size.should eq(depth)
    end
  end

  describe "YAML 1.2" do
    it "does not treat NEL, LS and PS as line breaks" do
      values = Libyaml.parse("a\u0085b: c\u2028d\u2029e\n").select(&.type.scalar?).map(&.value)
      values.should eq(["a\u0085b", "c\u2028d\u2029e"])
    end

    it "always escapes NEL, LS and PS on output" do
      events = [
        Libyaml::Event.stream_start,
        Libyaml::Event.document_start,
        Libyaml::Event.scalar("a\u0085b\u2028c\u2029d"),
        Libyaml::Event.document_end,
        Libyaml::Event.stream_end,
      ]
      output = String.build do |io|
        Libyaml.emit(events, io) { |emitter| emitter.unicode = true }
      end
      output.should eq(%("a\\Nb\\Lc\\Pd"\n))
      Libyaml.parse(output).find!(&.type.scalar?).value.should eq("a\u0085b\u2028c\u2029d")
    end

    it "accepts any %YAML 1.x directive and rejects other major versions" do
      event = Libyaml.parse("%YAML 1.3\n--- a\n")[1]
      event.version_directive.should eq(Libyaml::VersionDirective.new(1, 3))
      expect_raises(Libyaml::ParserError, "found incompatible YAML document") do
        Libyaml.parse("%YAML 2.0\n--- a\n")
      end
    end

    it "ignores reserved directives" do
      Libyaml.parse("%FOO bar baz # comment\n--- a\n").find!(&.type.scalar?).value.should eq("a")
    end

    it "requires a document end marker before a directive" do
      expect_raises(Libyaml::ParserError) { Libyaml.parse(%("a"\n%YAML 1.2\n--- b\n)) }
      Libyaml.parse("a\n...\n%YAML 1.2\n--- b\n").count(&.type.scalar?).should eq(2)
    end

    it "accepts a bare document after a document end marker" do
      Libyaml.parse("a\n...\nb\n").select(&.type.scalar?).map(&.value).should eq(["a", "b"])
    end

    it "parses JSON" do
      source = %({"a":1,"b":[true,null,{"c":"d"}],"e":{}})
      values = Libyaml.parse(source).select(&.type.scalar?).map(&.value)
      values.should eq(["a", "1", "b", "true", "null", "c", "d", "e"])
    end

    it "accepts plain scalars starting with ':' or '?' in flow collections" do
      Libyaml.parse("[:x, ?y, ::z]").select(&.type.scalar?).map(&.value).should eq([":x", "?y", "::z"])
    end

    it "accepts multi-line implicit keys in flow mappings only" do
      Libyaml.parse("{ a\n  b: c }").select(&.type.scalar?).map(&.value).should eq(["a b", "c"])
      expect_raises(Libyaml::Error) { Libyaml.parse("[ a\n  b: c ]") }
    end

    it "accepts empty keys" do
      Libyaml.parse(": a\n").select(&.type.scalar?).map(&.value).should eq(["", "a"])
      Libyaml.parse("{: a}").select(&.type.scalar?).map(&.value).should eq(["", "a"])
    end

    it "accepts any non-space, non-flow-indicator character in anchors" do
      events = Libyaml.parse("- &a:b! x\n- *a:b!\n")
      events.find!(&.type.scalar?).anchor.should eq("a:b!")
      events.find!(&.type.alias?).anchor.should eq("a:b!")
    end

    it "accepts tabs as separators but not as indentation" do
      Libyaml.parse("a:\tb\n").select(&.type.scalar?).map(&.value).should eq(["a", "b"])
      expect_raises(Libyaml::ScannerError) { Libyaml.parse("a:\n\tb: c\n") }
    end

    it "requires white space before a comment" do
      expect_raises(Libyaml::ScannerError) { Libyaml.parse(%(a: "b"# c\n)) }
      Libyaml.parse(%(a: "b" # c\n)).count(&.type.scalar?).should eq(2)
    end

    it "accepts a top level block scalar without indentation" do
      Libyaml.parse("--- |\ntext\n...\n").find!(&.type.scalar?).value.should eq("text\n")
    end

    it "terminates on an unclosed flow mapping" do
      expect_raises(Libyaml::ParserError) { Libyaml.parse("{{&a") }
      expect_raises(Libyaml::ParserError) { Libyaml.parse("{a: [b") }
    end
  end
end
