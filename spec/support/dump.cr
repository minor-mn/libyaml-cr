require "../../src/libyaml"

# Textual dumps of events and documents, in the format of the reference
# outputs stored in `spec/fixtures` (which were produced by the C LibYAML
# 0.2.5 with an equivalent C program).
module Libyaml::SpecSupport
  extend self

  def escape(io : IO, s : String) : Nil
    s.each_byte do |c|
      if c == 0x5c
        io << "\\\\"
      elsif c == 0x0a
        io << "\\n"
      elsif c < 0x20 || c == 0x7f
        io << "\\x" << c.to_s(16, upcase: true).rjust(2, '0')
      else
        io.write_byte c
      end
    end
  end

  private def str(io, name, s : String?)
    if s
      io << " " << name << "=["
      escape(io, s)
      io << "]"
    end
  end

  private def flag(value : Bool) : Int32
    value ? 1 : 0
  end

  private def marks(io, a : Mark, b : Mark)
    io << " @" << a.index << ":" << a.line << ":" << a.column
    io << "-" << b.index << ":" << b.line << ":" << b.column
  end

  def dump_error(io : IO, ex : Libyaml::Error) : Nil
    type = case ex
           when ReaderError   then 2
           when ScannerError  then 3
           when ParserError   then 4
           when ComposerError then 5
           when WriterError   then 6
           else                    7
           end
    io << "ERROR type=" << type << " problem=[" << ex.problem << "]"
    if ex.is_a?(ReaderError)
      io << " offset=" << ex.offset << " value=" << ex.value
    else
      m = ex.problem_mark || Mark.new
      io << " pmark=" << m.index << ":" << m.line << ":" << m.column
      if context = ex.context
        cm = ex.context_mark || Mark.new
        io << " context=[" << context << "] cmark=" << cm.index << ":" << cm.line << ":" << cm.column
      end
    end
    io << "\n"
  end

  def dump_event(io : IO, e : Event) : Nil
    case e.type
    in .stream_start? then io << "+STR enc=" << e.encoding.value
    in .stream_end?   then io << "-STR"
    in .document_start?
      io << "+DOC implicit=" << flag(e.implicit?)
      if v = e.version_directive
        io << " version=" << v.major << "." << v.minor
      end
      e.tag_directives.each do |t|
        str(io, "handle", t.handle)
        str(io, "prefix", t.prefix)
      end
    in .document_end? then io << "-DOC implicit=" << flag(e.implicit?)
    in .alias?
      io << "=ALI"
      str(io, "anchor", e.anchor)
    in .scalar?
      io << "=VAL style=" << e.scalar_style.value
      io << " pi=" << flag(e.plain_implicit?) << " qi=" << flag(e.quoted_implicit?)
      str(io, "anchor", e.anchor)
      str(io, "tag", e.tag)
      str(io, "value", e.value)
    in .sequence_start?
      io << "+SEQ style=" << e.sequence_style.value << " implicit=" << flag(e.implicit?)
      str(io, "anchor", e.anchor)
      str(io, "tag", e.tag)
    in .sequence_end? then io << "-SEQ"
    in .mapping_start?
      io << "+MAP style=" << e.mapping_style.value << " implicit=" << flag(e.implicit?)
      str(io, "anchor", e.anchor)
      str(io, "tag", e.tag)
    in .mapping_end? then io << "-MAP"
    end
    marks(io, e.start_mark, e.end_mark)
    io << "\n"
  end

  # Parses *input* and dumps every event (and the error, if any).
  def dump_events(input : Bytes) : Bytes
    io = IO::Memory.new
    parser = Parser.new(input)
    begin
      parser.each_event { |event| dump_event(io, event) }
    rescue ex : Libyaml::Error
      dump_error(io, ex)
    end
    io.to_slice
  end

  def dump_document(io : IO, doc : Document) : Nil
    io << "DOC si=" << flag(doc.start_implicit?) << " ei=" << flag(doc.end_implicit?)
    if v = doc.version_directive
      io << " version=" << v.major << "." << v.minor
    end
    doc.tag_directives.each do |t|
      str(io, "handle", t.handle)
      str(io, "prefix", t.prefix)
    end
    marks(io, doc.start_mark, doc.end_mark)
    io << "\n"
    doc.nodes.each_with_index(1) do |n, i|
      io << "  " << i << " "
      case n
      when ScalarNode
        io << "SCALAR style=" << n.style.value
        str(io, "tag", n.tag)
        str(io, "value", n.value)
      when SequenceNode
        io << "SEQ style=" << n.style.value
        str(io, "tag", n.tag)
        io << " items="
        n.items.each { |item| io << item << "," }
      when MappingNode
        io << "MAP style=" << n.style.value
        str(io, "tag", n.tag)
        io << " pairs="
        n.pairs.each { |pair| io << pair.key << ":" << pair.value << "," }
      end
      marks(io, n.start_mark, n.end_mark)
      io << "\n"
    end
  end

  # Loads every document of *input*; dumps its nodes and then the document
  # itself as emitted by `Emitter#dump`.
  def dump_documents(input : Bytes, canonical : Bool = false) : Bytes
    io = IO::Memory.new
    parser = Parser.new(input)
    emitter = Emitter.new(io)
    emitter.canonical = canonical
    begin
      loop do
        doc = parser.load
        unless doc
          io << "END\n"
          break
        end
        dump_document(io, doc)
        begin
          emitter.dump(doc)
        rescue ex : EmitterError
          io << "EMITTER ERROR [" << ex.problem << "]\n"
          return io.to_slice
        end
        emitter.flush
        io << "<<<\n"
      end
      if emitter.opened?
        emitter.close
        emitter.flush
      end
    rescue ex : Libyaml::Error
      dump_error(io, ex)
    end
    io.to_slice
  end

  # The events of *input* in the format of the `test.event` files of the YAML
  # test suite, or `nil` if the input is rejected.
  def suite_events(input : Bytes) : String?
    String.build do |io|
      Parser.new(input).each_event do |e|
        case e.type
        in .stream_start?   then io << "+STR"
        in .stream_end?     then io << "-STR"
        in .document_start? then io << "+DOC" << (e.implicit? ? "" : " ---")
        in .document_end?   then io << "-DOC" << (e.implicit? ? "" : " ...")
        in .alias?          then io << "=ALI *" << e.anchor
        in .sequence_end?   then io << "-SEQ"
        in .mapping_end?    then io << "-MAP"
        in .sequence_start?, .mapping_start?
          io << (e.type.sequence_start? ? "+SEQ" : "+MAP")
          io << " []" if e.sequence_style.flow?
          io << " {}" if e.mapping_style.flow?
          io << " &" << e.anchor if e.anchor
          io << " <" << e.tag << ">" if e.tag
        in .scalar?
          io << "=VAL"
          io << " &" << e.anchor if e.anchor
          io << " <" << e.tag << ">" if e.tag
          io << " " << {":", ":", "'", "\"", "|", ">"}[e.scalar_style.value]
          e.value.not_nil!.each_char do |c|
            case c
            when '\\' then io << "\\\\"
            when '\0' then io << "\\0"
            when '\b' then io << "\\b"
            when '\n' then io << "\\n"
            when '\r' then io << "\\r"
            when '\t' then io << "\\t"
            else           io << c
            end
          end
        end
        io << "\n"
      end
    end
  rescue Libyaml::Error
    nil
  end
end
