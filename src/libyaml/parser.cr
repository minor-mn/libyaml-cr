module Libyaml
  # The parser: reads a YAML stream and produces tokens (`#scan`), events
  # (`#parse`) or documents (`#load`).
  #
  # The three levels must not be mixed on the same parser object.
  #
  # The grammar implemented by `#parse` is the LL(1) grammar of LibYAML:
  #
  # ```text
  # stream               ::= STREAM-START implicit_document? explicit_document* STREAM-END
  # implicit_document    ::= block_node DOCUMENT-END*
  # explicit_document    ::= DIRECTIVE* DOCUMENT-START block_node? DOCUMENT-END*
  # block_node_or_indentless_sequence    ::=
  #                          ALIAS
  #                          | properties (block_content | indentless_block_sequence)?
  #                          | block_content
  #                          | indentless_block_sequence
  # block_node           ::= ALIAS
  #                          | properties block_content?
  #                          | block_content
  # flow_node            ::= ALIAS
  #                          | properties flow_content?
  #                          | flow_content
  # properties           ::= TAG ANCHOR? | ANCHOR TAG?
  # block_content        ::= block_collection | flow_collection | SCALAR
  # flow_content         ::= flow_collection | SCALAR
  # block_collection     ::= block_sequence | block_mapping
  # flow_collection      ::= flow_sequence | flow_mapping
  # block_sequence       ::= BLOCK-SEQUENCE-START (BLOCK-ENTRY block_node?)* BLOCK-END
  # indentless_sequence  ::= (BLOCK-ENTRY block_node?)+
  # block_mapping        ::= BLOCK-MAPPING_START
  #                          ((KEY block_node_or_indentless_sequence?)?
  #                          (VALUE block_node_or_indentless_sequence?)?)*
  #                          BLOCK-END
  # flow_sequence        ::= FLOW-SEQUENCE-START
  #                          (flow_sequence_entry FLOW-ENTRY)*
  #                          flow_sequence_entry?
  #                          FLOW-SEQUENCE-END
  # flow_sequence_entry  ::= flow_node | KEY flow_node? (VALUE flow_node?)?
  # flow_mapping         ::= FLOW-MAPPING-START
  #                          (flow_mapping_entry FLOW-ENTRY)*
  #                          flow_mapping_entry?
  #                          FLOW-MAPPING-END
  # flow_mapping_entry   ::= flow_node | KEY flow_node? (VALUE flow_node?)?
  # ```
  class Parser
    # The states of the parser.
    private enum State
      # Expect STREAM-START.
      StreamStart
      # Expect the beginning of an implicit document.
      ImplicitDocumentStart
      # Expect DOCUMENT-START.
      DocumentStart
      # Expect the content of a document.
      DocumentContent
      # Expect DOCUMENT-END.
      DocumentEnd
      # Expect a block node.
      BlockNode
      # Expect a block node or indentless sequence.
      BlockNodeOrIndentlessSequence
      # Expect a flow node.
      FlowNode
      # Expect the first entry of a block sequence.
      BlockSequenceFirstEntry
      # Expect an entry of a block sequence.
      BlockSequenceEntry
      # Expect an entry of an indentless sequence.
      IndentlessSequenceEntry
      # Expect the first key of a block mapping.
      BlockMappingFirstKey
      # Expect a block mapping key.
      BlockMappingKey
      # Expect a block mapping value.
      BlockMappingValue
      # Expect the first entry of a flow sequence.
      FlowSequenceFirstEntry
      # Expect an entry of a flow sequence.
      FlowSequenceEntry
      # Expect a key of an ordered mapping.
      FlowSequenceEntryMappingKey
      # Expect a value of an ordered mapping.
      FlowSequenceEntryMappingValue
      # Expect the and of an ordered mapping entry.
      FlowSequenceEntryMappingEnd
      # Expect the first key of a flow mapping.
      FlowMappingFirstKey
      # Expect a key of a flow mapping.
      FlowMappingKey
      # Expect a value of a flow mapping.
      FlowMappingValue
      # Expect an empty value of a flow mapping.
      FlowMappingEmptyValue
      # Expect nothing.
      End
    end

    DEFAULT_TAG_DIRECTIVES = [
      TagDirective.new("!", "!"),
      TagDirective.new("!!", "tag:yaml.org,2002:"),
    ]

    # The stream encoding. `Encoding::Any` until it is detected.
    getter encoding : Encoding

    @state : State = State::StreamStart
    @states = [] of State
    @parse_marks = [] of Mark
    @tag_directives = [] of TagDirective
    @parse_failed = false
    @document_end_explicit = false

    # Creates a parser reading from *input*.
    #
    # If *encoding* is `Encoding::Any` the encoding is detected from the
    # byte order mark (UTF-8 is assumed when there is none).
    def initialize(@input : IO, @encoding : Encoding = Encoding::Any)
    end

    def self.new(input : String, encoding : Encoding = Encoding::Any)
      new(IO::Memory.new(input), encoding)
    end

    def self.new(input : Bytes, encoding : Encoding = Encoding::Any)
      new(IO::Memory.new(input, false), encoding)
    end

    # Parses the input stream and produces the next parsing event.
    #
    # The initial event is `EventType::StreamStart` and the final one is
    # `EventType::StreamEnd`. Returns `nil` once the stream end has been
    # produced, or after an error has been raised.
    #
    # Raises `ReaderError`, `ScannerError` or `ParserError`.
    def parse : Event?
      # No events after the end of the stream or error.
      return nil if @stream_end_produced || @parse_failed || @state.end?

      begin
        state_machine
      rescue ex : Error
        @parse_failed = true
        raise ex
      end
    end

    # Yields every remaining event of the stream.
    def each_event(& : Event ->) : Nil
      while event = parse
        yield event
      end
    end

    # State dispatcher.
    private def state_machine : Event
      case @state
      in .stream_start?                      then parse_stream_start
      in .implicit_document_start?           then parse_document_start(implicit: true)
      in .document_start?                    then parse_document_start(implicit: false)
      in .document_content?                  then parse_document_content
      in .document_end?                      then parse_document_end
      in .block_node?                        then parse_node(block: true, indentless_sequence: false)
      in .block_node_or_indentless_sequence? then parse_node(block: true, indentless_sequence: true)
      in .flow_node?                         then parse_node(block: false, indentless_sequence: false)
      in .block_sequence_first_entry?        then parse_block_sequence_entry(first: true)
      in .block_sequence_entry?              then parse_block_sequence_entry(first: false)
      in .indentless_sequence_entry?         then parse_indentless_sequence_entry
      in .block_mapping_first_key?           then parse_block_mapping_key(first: true)
      in .block_mapping_key?                 then parse_block_mapping_key(first: false)
      in .block_mapping_value?               then parse_block_mapping_value
      in .flow_sequence_first_entry?         then parse_flow_sequence_entry(first: true)
      in .flow_sequence_entry?               then parse_flow_sequence_entry(first: false)
      in .flow_sequence_entry_mapping_key?   then parse_flow_sequence_entry_mapping_key
      in .flow_sequence_entry_mapping_value? then parse_flow_sequence_entry_mapping_value
      in .flow_sequence_entry_mapping_end?   then parse_flow_sequence_entry_mapping_end
      in .flow_mapping_first_key?            then parse_flow_mapping_key(first: true)
      in .flow_mapping_key?                  then parse_flow_mapping_key(first: false)
      in .flow_mapping_value?                then parse_flow_mapping_value(empty: false)
      in .flow_mapping_empty_value?          then parse_flow_mapping_value(empty: true)
      in .end?                               then raise "BUG: invalid parser state"
      end
    end

    # stream ::= STREAM-START implicit_document? explicit_document* STREAM-END
    #            ************
    private def parse_stream_start : Event
      token = peek_token

      unless token.type.stream_start?
        raise ParserError.new("did not find expected <stream-start>", token.start_mark)
      end

      @state = State::ImplicitDocumentStart
      event = Event.stream_start(token.encoding, token.start_mark, token.start_mark)
      skip_token
      event
    end

    # implicit_document ::= block_node DOCUMENT-END*
    #                       *
    # explicit_document ::= DIRECTIVE* DOCUMENT-START block_node? DOCUMENT-END*
    #                       *************************
    private def parse_document_start(implicit : Bool) : Event
      token = peek_token

      # Parse extra document end indicators.
      while token.type.document_end?
        skip_token
        token = peek_token
      end

      # A directive may only follow a document that is explicitly ended.
      # (Not checked by the C library.)
      if !implicit && !@document_end_explicit &&
         (token.type.version_directive? || token.type.tag_directive?)
        raise ParserError.new("did not find expected <document end>", token.start_mark)
      end

      if implicit && !token.type.version_directive? && !token.type.tag_directive? &&
         !token.type.document_start? && !token.type.stream_end?
        # Parse an implicit document.
        process_directives
        @states.push State::DocumentEnd
        @state = State::BlockNode
        Event.document_start(nil, nil, true, token.start_mark, token.start_mark)
      elsif !token.type.stream_end?
        # Parse an explicit document.
        start_mark = token.start_mark
        version_directive, tag_directives = process_directives
        token = peek_token
        unless token.type.document_start?
          raise ParserError.new("did not find expected <document start>", token.start_mark)
        end
        @states.push State::DocumentEnd
        @state = State::DocumentContent
        event = Event.document_start(version_directive, tag_directives, false, start_mark, token.end_mark)
        skip_token
        event
      else
        # Parse the stream end.
        @state = State::End
        event = Event.stream_end(token.start_mark, token.end_mark)
        skip_token
        event
      end
    end

    # explicit_document ::= DIRECTIVE* DOCUMENT-START block_node? DOCUMENT-END*
    #                                                 ***********
    private def parse_document_content : Event
      token = peek_token

      case token.type
      when .version_directive?, .tag_directive?, .document_start?, .document_end?, .stream_end?
        @state = @states.pop
        process_empty_scalar(token.start_mark)
      else
        parse_node(block: true, indentless_sequence: false)
      end
    end

    # implicit_document ::= block_node DOCUMENT-END*
    #                                  *************
    # explicit_document ::= DIRECTIVE* DOCUMENT-START block_node? DOCUMENT-END*
    #                                                             *************
    private def parse_document_end : Event
      token = peek_token

      start_mark = end_mark = token.start_mark
      implicit = true

      if token.type.document_end?
        end_mark = token.end_mark
        skip_token
        implicit = false
      end

      @tag_directives.clear

      # After an explicit document end a bare document may follow. (The C
      # library always requires `---` for the documents after the first.)
      @document_end_explicit = !implicit
      @state = implicit ? State::DocumentStart : State::ImplicitDocumentStart
      Event.document_end(implicit, start_mark, end_mark)
    end

    # block_node_or_indentless_sequence ::=
    #                       ALIAS
    #                       *****
    #                       | properties (block_content | indentless_block_sequence)?
    #                         **********  *
    #                       | block_content | indentless_block_sequence
    #                         *
    # block_node        ::= ALIAS
    #                       *****
    #                       | properties block_content?
    #                         ********** *
    #                       | block_content
    #                         *
    # flow_node         ::= ALIAS
    #                       *****
    #                       | properties flow_content?
    #                         ********** *
    #                       | flow_content
    #                         *
    # properties        ::= TAG ANCHOR? | ANCHOR TAG?
    #                       *************************
    # block_content     ::= block_collection | flow_collection | SCALAR
    #                                                            ******
    # flow_content      ::= flow_collection | SCALAR
    #                                         ******
    private def parse_node(block : Bool, indentless_sequence : Bool) : Event
      token = peek_token

      if token.type.alias?
        @state = @states.pop
        event = Event.alias(token.value.not_nil!, token.start_mark, token.end_mark)
        skip_token
        return event
      end

      anchor : String? = nil
      tag_handle : String? = nil
      tag_suffix : String? = nil
      tag : String? = nil
      start_mark = end_mark = tag_mark = token.start_mark

      if token.type.anchor?
        anchor = token.value
        start_mark = token.start_mark
        end_mark = token.end_mark
        skip_token
        token = peek_token
        if token.type.tag?
          tag_handle = token.handle
          tag_suffix = token.suffix
          tag_mark = token.start_mark
          end_mark = token.end_mark
          skip_token
          token = peek_token
        end
      elsif token.type.tag?
        tag_handle = token.handle
        tag_suffix = token.suffix
        start_mark = tag_mark = token.start_mark
        end_mark = token.end_mark
        skip_token
        token = peek_token
        if token.type.anchor?
          anchor = token.value
          end_mark = token.end_mark
          skip_token
          token = peek_token
        end
      end

      if tag_handle
        if tag_handle.empty?
          tag = tag_suffix
        else
          if directive = @tag_directives.find { |d| d.handle == tag_handle }
            tag = "#{directive.prefix}#{tag_suffix}"
          else
            raise ParserError.new("found undefined tag handle", tag_mark,
              "while parsing a node", start_mark)
          end
        end
      end

      implicit = tag.nil? || tag.empty?

      if indentless_sequence && token.type.block_entry?
        @state = State::IndentlessSequenceEntry
        return Event.sequence_start(anchor, tag, implicit, SequenceStyle::Block,
          start_mark, token.end_mark)
      end

      case
      when token.type.scalar?
        plain_implicit = false
        quoted_implicit = false
        if (token.style.plain? && tag.nil?) || tag == "!"
          plain_implicit = true
        elsif tag.nil?
          quoted_implicit = true
        end
        @state = @states.pop
        event = Event.scalar(token.value.not_nil!, anchor, tag, plain_implicit, quoted_implicit,
          token.style, start_mark, token.end_mark)
        skip_token
        event
      when token.type.flow_sequence_start?
        @state = State::FlowSequenceFirstEntry
        Event.sequence_start(anchor, tag, implicit, SequenceStyle::Flow, start_mark, token.end_mark)
      when token.type.flow_mapping_start?
        @state = State::FlowMappingFirstKey
        Event.mapping_start(anchor, tag, implicit, MappingStyle::Flow, start_mark, token.end_mark)
      when block && token.type.block_sequence_start?
        @state = State::BlockSequenceFirstEntry
        Event.sequence_start(anchor, tag, implicit, SequenceStyle::Block, start_mark, token.end_mark)
      when block && token.type.block_mapping_start?
        @state = State::BlockMappingFirstKey
        Event.mapping_start(anchor, tag, implicit, MappingStyle::Block, start_mark, token.end_mark)
      when anchor || tag
        @state = @states.pop
        Event.scalar("", anchor, tag, implicit, false, ScalarStyle::Plain, start_mark, end_mark)
      else
        raise ParserError.new("did not find expected node content", token.start_mark,
          block ? "while parsing a block node" : "while parsing a flow node", start_mark)
      end
    end

    # block_sequence ::= BLOCK-SEQUENCE-START (BLOCK-ENTRY block_node?)* BLOCK-END
    #                    ********************  *********** *             *********
    private def parse_block_sequence_entry(first : Bool) : Event
      if first
        token = peek_token
        @parse_marks.push token.start_mark
        skip_token
      end

      token = peek_token

      if token.type.block_entry?
        mark = token.end_mark
        skip_token
        token = peek_token
        if !token.type.block_entry? && !token.type.block_end?
          @states.push State::BlockSequenceEntry
          parse_node(block: true, indentless_sequence: false)
        else
          @state = State::BlockSequenceEntry
          process_empty_scalar(mark)
        end
      elsif token.type.block_end?
        @state = @states.pop
        @parse_marks.pop
        event = Event.sequence_end(token.start_mark, token.end_mark)
        skip_token
        event
      else
        raise ParserError.new("did not find expected '-' indicator", token.start_mark,
          "while parsing a block collection", @parse_marks.pop)
      end
    end

    # indentless_sequence ::= (BLOCK-ENTRY block_node?)+
    #                          *********** *
    private def parse_indentless_sequence_entry : Event
      token = peek_token

      if token.type.block_entry?
        mark = token.end_mark
        skip_token
        token = peek_token
        if !token.type.block_entry? && !token.type.key? &&
           !token.type.value? && !token.type.block_end?
          @states.push State::IndentlessSequenceEntry
          parse_node(block: true, indentless_sequence: false)
        else
          @state = State::IndentlessSequenceEntry
          process_empty_scalar(mark)
        end
      else
        @state = @states.pop
        Event.sequence_end(token.start_mark, token.start_mark)
      end
    end

    # block_mapping ::= BLOCK-MAPPING_START
    #                   *******************
    #                   ((KEY block_node_or_indentless_sequence?)?
    #                     *** *
    #                   (VALUE block_node_or_indentless_sequence?)?)*
    #
    #                   BLOCK-END
    #                   *********
    private def parse_block_mapping_key(first : Bool) : Event
      if first
        token = peek_token
        @parse_marks.push token.start_mark
        skip_token
      end

      token = peek_token

      if token.type.key?
        mark = token.end_mark
        skip_token
        token = peek_token
        if !token.type.key? && !token.type.value? && !token.type.block_end?
          @states.push State::BlockMappingValue
          parse_node(block: true, indentless_sequence: true)
        else
          @state = State::BlockMappingValue
          process_empty_scalar(mark)
        end
      elsif token.type.value?
        # A value without a key: the key is empty. (The C library reports
        # an error.)
        @state = State::BlockMappingValue
        process_empty_scalar(token.start_mark)
      elsif token.type.block_end?
        @state = @states.pop
        @parse_marks.pop
        event = Event.mapping_end(token.start_mark, token.end_mark)
        skip_token
        event
      else
        raise ParserError.new("did not find expected key", token.start_mark,
          "while parsing a block mapping", @parse_marks.pop)
      end
    end

    # block_mapping ::= BLOCK-MAPPING_START
    #
    #                   ((KEY block_node_or_indentless_sequence?)?
    #
    #                   (VALUE block_node_or_indentless_sequence?)?)*
    #                    ***** *
    #                   BLOCK-END
    private def parse_block_mapping_value : Event
      token = peek_token

      if token.type.value?
        mark = token.end_mark
        skip_token
        token = peek_token
        if !token.type.key? && !token.type.value? && !token.type.block_end?
          @states.push State::BlockMappingKey
          parse_node(block: true, indentless_sequence: true)
        else
          @state = State::BlockMappingKey
          process_empty_scalar(mark)
        end
      else
        @state = State::BlockMappingKey
        process_empty_scalar(token.start_mark)
      end
    end

    # flow_sequence       ::= FLOW-SEQUENCE-START
    #                         *******************
    #                         (flow_sequence_entry FLOW-ENTRY)*
    #                          *                   **********
    #                         flow_sequence_entry?
    #                         *
    #                         FLOW-SEQUENCE-END
    #                         *****************
    # flow_sequence_entry ::= flow_node | KEY flow_node? (VALUE flow_node?)?
    #                         *
    private def parse_flow_sequence_entry(first : Bool) : Event
      if first
        token = peek_token
        @parse_marks.push token.start_mark
        skip_token
      end

      token = peek_token

      unless token.type.flow_sequence_end?
        unless first
          if token.type.flow_entry?
            skip_token
            token = peek_token
          else
            raise ParserError.new("did not find expected ',' or ']'", token.start_mark,
              "while parsing a flow sequence", @parse_marks.pop)
          end
        end

        if token.type.key?
          @state = State::FlowSequenceEntryMappingKey
          event = Event.mapping_start(nil, nil, true, MappingStyle::Flow,
            token.start_mark, token.end_mark)
          skip_token
          return event
        elsif token.type.value?
          # A single pair with an empty key (`[: v]`).
          @state = State::FlowSequenceEntryMappingKey
          return Event.mapping_start(nil, nil, true, MappingStyle::Flow,
            token.start_mark, token.start_mark)
        elsif !token.type.flow_sequence_end?
          @states.push State::FlowSequenceEntry
          return parse_node(block: false, indentless_sequence: false)
        end
      end

      @state = @states.pop
      @parse_marks.pop
      event = Event.sequence_end(token.start_mark, token.end_mark)
      skip_token
      event
    end

    # flow_sequence_entry ::= flow_node | KEY flow_node? (VALUE flow_node?)?
    #                                     *** *
    private def parse_flow_sequence_entry_mapping_key : Event
      token = peek_token

      if !token.type.value? && !token.type.flow_entry? && !token.type.flow_sequence_end?
        @states.push State::FlowSequenceEntryMappingValue
        parse_node(block: false, indentless_sequence: false)
      else
        # The KEY token is already consumed; the current token belongs to the
        # next state. (The C library skips it, so it rejects `[?]` and
        # `[? : v]` and accepts `[? ] ]`.)
        @state = State::FlowSequenceEntryMappingValue
        process_empty_scalar(token.start_mark)
      end
    end

    # flow_sequence_entry ::= flow_node | KEY flow_node? (VALUE flow_node?)?
    #                                                     ***** *
    private def parse_flow_sequence_entry_mapping_value : Event
      token = peek_token

      if token.type.value?
        skip_token
        token = peek_token
        if !token.type.flow_entry? && !token.type.flow_sequence_end?
          @states.push State::FlowSequenceEntryMappingEnd
          return parse_node(block: false, indentless_sequence: false)
        end
      end
      @state = State::FlowSequenceEntryMappingEnd
      process_empty_scalar(token.start_mark)
    end

    # flow_sequence_entry ::= flow_node | KEY flow_node? (VALUE flow_node?)?
    #                                                                      *
    private def parse_flow_sequence_entry_mapping_end : Event
      token = peek_token
      @state = State::FlowSequenceEntry
      Event.mapping_end(token.start_mark, token.start_mark)
    end

    # flow_mapping       ::= FLOW-MAPPING-START
    #                        ******************
    #                        (flow_mapping_entry FLOW-ENTRY)*
    #                         *                  **********
    #                        flow_mapping_entry?
    #                        ******************
    #                        FLOW-MAPPING-END
    #                        ****************
    # flow_mapping_entry ::= flow_node | KEY flow_node? (VALUE flow_node?)?
    #                        *           *** *
    private def parse_flow_mapping_key(first : Bool) : Event
      if first
        token = peek_token
        @parse_marks.push token.start_mark
        skip_token
      end

      token = peek_token

      unless token.type.flow_mapping_end?
        unless first
          if token.type.flow_entry?
            skip_token
            token = peek_token
          else
            raise ParserError.new("did not find expected ',' or '}'", token.start_mark,
              "while parsing a flow mapping", @parse_marks.pop)
          end
        end

        if token.type.key?
          skip_token
          token = peek_token
          if !token.type.value? && !token.type.flow_entry? && !token.type.flow_mapping_end?
            @states.push State::FlowMappingValue
            return parse_node(block: false, indentless_sequence: false)
          else
            @state = State::FlowMappingValue
            return process_empty_scalar(token.start_mark)
          end
        elsif token.type.value?
          # A value without a key: the key is empty (`{: v}`).
          @state = State::FlowMappingValue
          return process_empty_scalar(token.start_mark)
        elsif !token.type.flow_mapping_end?
          @states.push State::FlowMappingEmptyValue
          return parse_node(block: false, indentless_sequence: false)
        end
      end

      @state = @states.pop
      @parse_marks.pop
      event = Event.mapping_end(token.start_mark, token.end_mark)
      skip_token
      event
    end

    # flow_mapping_entry ::= flow_node | KEY flow_node? (VALUE flow_node?)?
    #                                  *                  ***** *
    private def parse_flow_mapping_value(empty : Bool) : Event
      token = peek_token

      if empty
        @state = State::FlowMappingKey
        return process_empty_scalar(token.start_mark)
      end

      if token.type.value?
        skip_token
        token = peek_token
        if !token.type.flow_entry? && !token.type.flow_mapping_end?
          @states.push State::FlowMappingKey
          return parse_node(block: false, indentless_sequence: false)
        end
      end

      @state = State::FlowMappingKey
      process_empty_scalar(token.start_mark)
    end

    # Generates an empty scalar event.
    private def process_empty_scalar(mark : Mark) : Event
      Event.scalar("", nil, nil, true, false, ScalarStyle::Plain, mark, mark)
    end

    # Parses directives. Returns the `%YAML` directive (if any) and the
    # `%TAG` directives found in the document prologue.
    private def process_directives : {VersionDirective?, Array(TagDirective)?}
      version_directive : VersionDirective? = nil
      tag_directives = [] of TagDirective

      token = peek_token

      while token.type.version_directive? || token.type.tag_directive?
        if token.type.version_directive?
          if version_directive
            raise ParserError.new("found duplicate %YAML directive", token.start_mark)
          end
          # A YAML 1.2 processor accepts every 1.x document (a higher minor
          # version is processed as 1.2) and rejects other major versions.
          # The C library only accepts 1.1 and 1.2.
          if token.major != 1
            raise ParserError.new("found incompatible YAML document", token.start_mark)
          end
          version_directive = VersionDirective.new(token.major, token.minor)
        else
          value = TagDirective.new(token.handle.not_nil!, token.prefix.not_nil!)
          append_tag_directive(value, false, token.start_mark)
          tag_directives << value
        end

        skip_token
        token = peek_token
      end

      DEFAULT_TAG_DIRECTIVES.each do |directive|
        append_tag_directive(directive, true, token.start_mark)
      end

      {version_directive, tag_directives.empty? ? nil : tag_directives}
    end

    # Appends a tag directive to the directives stack.
    private def append_tag_directive(value : TagDirective, allow_duplicates : Bool, mark : Mark) : Nil
      if @tag_directives.any? { |d| d.handle == value.handle }
        return if allow_duplicates
        raise ParserError.new("found duplicate %TAG directive", mark)
      end
      @tag_directives << value
    end
  end
end
