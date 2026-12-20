module Libyaml
  # The emitter: consumes events (`#emit`) and writes a YAML stream to an IO.
  #
  # ```
  # emitter = Libyaml::Emitter.new(STDOUT)
  # emitter.emit Libyaml::Event.stream_start
  # emitter.emit Libyaml::Event.document_start
  # emitter.emit Libyaml::Event.scalar("hello")
  # emitter.emit Libyaml::Event.document_end
  # emitter.emit Libyaml::Event.stream_end
  # ```
  class Emitter
    # The size of the output buffer.
    private OUTPUT_BUFFER_SIZE = 16384

    private enum State
      # Expect STREAM-START.
      StreamStart
      # Expect the first DOCUMENT-START or STREAM-END.
      FirstDocumentStart
      # Expect DOCUMENT-START or STREAM-END.
      DocumentStart
      # Expect the content of a document.
      DocumentContent
      # Expect DOCUMENT-END.
      DocumentEnd
      # Expect the first item of a flow sequence.
      FlowSequenceFirstItem
      # Expect an item of a flow sequence.
      FlowSequenceItem
      # Expect the first key of a flow mapping.
      FlowMappingFirstKey
      # Expect a key of a flow mapping.
      FlowMappingKey
      # Expect a value for a simple key of a flow mapping.
      FlowMappingSimpleValue
      # Expect a value of a flow mapping.
      FlowMappingValue
      # Expect the first item of a block sequence.
      BlockSequenceFirstItem
      # Expect an item of a block sequence.
      BlockSequenceItem
      # Expect the first key of a block mapping.
      BlockMappingFirstKey
      # Expect the key of a block mapping.
      BlockMappingKey
      # Expect a value for a simple key of a block mapping.
      BlockMappingSimpleValue
      # Expect a value of a block mapping.
      BlockMappingValue
      # Expect nothing.
      End
    end

    private DEFAULT_TAG_DIRECTIVES = [
      TagDirective.new("!", "!"),
      TagDirective.new("!!", "tag:yaml.org,2002:"),
    ]

    private EMPTY_BYTES = Bytes.empty

    # The stream encoding. Only effective when set before STREAM-START is
    # emitted. If it is `Encoding::Any`, the encoding of the STREAM-START
    # event is used; if that is `Encoding::Any` too, UTF-8 is used.
    property encoding : Encoding = Encoding::Any

    # If the output is in the canonical style.
    property? canonical : Bool = false

    # Allow unescaped non-ASCII characters?
    property? unicode : Bool = false

    # The preferred line break.
    property line_break : LineBreak = LineBreak::Any

    @output : IO

    # The working buffer (UTF-8) and the write position in it.
    @buffer : Bytes = Bytes.new(OUTPUT_BUFFER_SIZE)
    @buffer_pos : Int32 = 0

    # The number of spaces used for indentation.
    @best_indent : Int32 = 0
    # The preferred width of the output lines.
    @best_width : Int32 = 0

    @states : Array(State) = [] of State
    @state : State = State::StreamStart

    # The event queue.
    @events : Deque(Event) = Deque(Event).new

    # The stack of indentation levels.
    @indents : Array(Int32) = [] of Int32

    # The list of tag directives.
    @tag_directives : Array(TagDirective) = [] of TagDirective

    # The current indentation level.
    @indent : Int32 = 0
    # The current flow level.
    @flow_level : Int32 = 0

    @root_context : Bool = false
    @sequence_context : Bool = false
    @mapping_context : Bool = false
    @simple_key_context : Bool = false

    # The current line and column.
    @line : Int32 = 0
    @column : Int32 = 0
    # Is the last character written a whitespace?
    @whitespace : Bool = false
    # Is the last character written an indentation character (' ', '-', '?', ':')?
    @indention : Bool = false
    # Is an explicit document end required? (0: no, 1: implicit end, 2: open ended block scalar)
    @open_ended : Int32 = 0

    # Anchor analysis.
    @anchor : Bytes? = nil
    @anchor_is_alias : Bool = false

    # Tag analysis.
    @tag_handle : Bytes? = nil
    @tag_suffix : Bytes? = nil

    # Scalar analysis.
    @scalar_value : Bytes = EMPTY_BYTES
    @scalar_multiline : Bool = false
    @scalar_flow_plain_allowed : Bool = false
    @scalar_block_plain_allowed : Bool = false
    @scalar_single_quoted_allowed : Bool = false
    @scalar_block_allowed : Bool = false
    @scalar_style : ScalarStyle = ScalarStyle::Any

    def initialize(@output : IO)
    end

    # The indentation increment.
    def indent : Int32
      @best_indent
    end

    # Sets the indentation increment. Values outside of `2..9` select 2.
    def indent=(indent : Int32)
      @best_indent = (1 < indent < 10) ? indent : 2
    end

    # The preferred line width.
    def width : Int32
      @best_width
    end

    # Sets the preferred line width. A negative value means unlimited.
    def width=(width : Int32)
      @best_width = width >= 0 ? width : -1
      # Once the stream is started the value is used as is, so it has to be
      # normalized here (the C library leaves -1, which breaks every line).
      normalize_width unless @state.stream_start?
    end

    private def normalize_width : Nil
      @best_width = 80 if @best_width >= 0 && @best_width <= @best_indent * 2
      @best_width = Int32::MAX if @best_width < 0
    end

    # Emits an event.
    #
    # The emitter may accumulate a few events before it actually writes
    # anything, as it needs some lookahead.
    def emit(event : Event) : Nil
      @events.push(event)

      until need_more_events?
        head = @events.first
        begin
          analyze_event(head)
          state_machine(head)
        ensure
          # Unlike the C library, do not keep an event that failed: it would
          # fail again on every later call.
          @events.shift
        end
      end
    end

    private def emitter_error(problem : String) : NoReturn
      raise EmitterError.new(problem)
    end

    # Check if we need to accumulate more events before emitting.
    #
    # We accumulate extra
    #  - 1 event for DOCUMENT-START
    #  - 2 events for SEQUENCE-START
    #  - 3 events for MAPPING-START
    private def need_more_events? : Bool
      return true if @events.empty?

      accumulate = case @events.first.type
                   when .document_start? then 1
                   when .sequence_start? then 2
                   when .mapping_start?  then 3
                   else                       return false
                   end

      return false if @events.size > accumulate

      level = 0
      @events.each do |event|
        case event.type
        when .stream_start?, .document_start?, .sequence_start?, .mapping_start?
          level += 1
        when .stream_end?, .document_end?, .sequence_end?, .mapping_end?
          level -= 1
        else
          # nothing
        end
        return false if level == 0
      end

      true
    end

    # Append a directive to the directives stack.
    private def append_tag_directive(value : TagDirective, allow_duplicates : Bool) : Nil
      @tag_directives.each do |tag_directive|
        if c_string(value.handle) == c_string(tag_directive.handle)
          return if allow_duplicates
          emitter_error("duplicate %TAG directive")
        end
      end
      @tag_directives.push(value)
    end

    # Increase the indentation level.
    private def increase_indent(flow : Bool, indentless : Bool) : Nil
      @indents.push(@indent)

      if @indent < 0
        @indent = flow ? @best_indent : 0
      elsif !indentless
        @indent += @best_indent
      end
    end

    # State dispatcher.
    private def state_machine(event : Event) : Nil
      case @state
      in .stream_start?               then emit_stream_start(event)
      in .first_document_start?       then emit_document_start(event, true)
      in .document_start?             then emit_document_start(event, false)
      in .document_content?           then emit_document_content(event)
      in .document_end?               then emit_document_end(event)
      in .flow_sequence_first_item?   then emit_flow_sequence_item(event, true)
      in .flow_sequence_item?         then emit_flow_sequence_item(event, false)
      in .flow_mapping_first_key?     then emit_flow_mapping_key(event, true)
      in .flow_mapping_key?           then emit_flow_mapping_key(event, false)
      in .flow_mapping_simple_value?  then emit_flow_mapping_value(event, true)
      in .flow_mapping_value?         then emit_flow_mapping_value(event, false)
      in .block_sequence_first_item?  then emit_block_sequence_item(event, true)
      in .block_sequence_item?        then emit_block_sequence_item(event, false)
      in .block_mapping_first_key?    then emit_block_mapping_key(event, true)
      in .block_mapping_key?          then emit_block_mapping_key(event, false)
      in .block_mapping_simple_value? then emit_block_mapping_value(event, true)
      in .block_mapping_value?        then emit_block_mapping_value(event, false)
      in .end?
        emitter_error("expected nothing after STREAM-END")
      end
    end

    # Expect STREAM-START.
    private def emit_stream_start(event : Event) : Nil
      @open_ended = 0
      unless event.type.stream_start?
        emitter_error("expected STREAM-START")
      end

      @encoding = event.encoding if @encoding.any?
      @encoding = Encoding::UTF8 if @encoding.any?

      @best_indent = 2 if @best_indent < 2 || @best_indent > 9

      normalize_width

      @line_break = LineBreak::LN if @line_break.any?

      @indent = -1

      @line = 0
      @column = 0
      @whitespace = true
      @indention = true

      write_bom unless @encoding.utf8?

      @state = State::FirstDocumentStart
    end

    # Expect DOCUMENT-START or STREAM-END.
    private def emit_document_start(event : Event, first : Bool) : Nil
      if event.type.document_start?
        version_directive = event.version_directive
        tag_directives = event.tag_directives

        if version_directive
          analyze_version_directive(version_directive)
        end

        tag_directives.each do |tag_directive|
          analyze_tag_directive(tag_directive)
          append_tag_directive(tag_directive, false)
        end

        DEFAULT_TAG_DIRECTIVES.each do |tag_directive|
          append_tag_directive(tag_directive, true)
        end

        implicit = event.implicit?
        implicit = false if !first || @canonical

        if (version_directive || !tag_directives.empty?) && @open_ended != 0
          write_indicator("...", true, false, false)
          write_indent
        end
        @open_ended = 0

        if version_directive
          implicit = false
          write_indicator("%YAML", true, false, false)
          write_indicator("1.#{version_directive.minor}", true, false, false)
          write_indent
        end

        unless tag_directives.empty?
          implicit = false
          tag_directives.each do |tag_directive|
            write_indicator("%TAG", true, false, false)
            write_tag_handle(c_string(tag_directive.handle))
            write_tag_content(c_string(tag_directive.prefix), true)
            write_indent
          end
        end

        implicit = false if check_empty_document

        unless implicit
          write_indent
          write_indicator("---", true, false, false)
          write_indent if @canonical
        end

        @state = State::DocumentContent

        @open_ended = 0
      elsif event.type.stream_end?
        # This can happen if a block scalar with trailing empty lines
        # is at the end of the stream
        if @open_ended == 2
          write_indicator("...", true, false, false)
          @open_ended = 0
          write_indent
        end
        flush

        @state = State::End
      else
        emitter_error("expected DOCUMENT-START or STREAM-END")
      end
    end

    # Expect the root node.
    private def emit_document_content(event : Event) : Nil
      @states.push(State::DocumentEnd)

      emit_node(event, true, false, false, false)
    end

    # Expect DOCUMENT-END.
    private def emit_document_end(event : Event) : Nil
      unless event.type.document_end?
        emitter_error("expected DOCUMENT-END")
      end

      write_indent
      if !event.implicit?
        write_indicator("...", true, false, false)
        @open_ended = 0
        write_indent
      elsif @open_ended == 0
        @open_ended = 1
      end
      flush

      @state = State::DocumentStart

      @tag_directives.clear
    end

    # Expect a flow item node.
    private def emit_flow_sequence_item(event : Event, first : Bool) : Nil
      if first
        write_indicator("[", true, true, false)
        increase_indent(true, false)
        @flow_level += 1
      end

      if event.type.sequence_end?
        @flow_level -= 1
        @indent = @indents.pop
        if @canonical && !first
          write_indicator(",", false, false, false)
          write_indent
        end
        write_indicator("]", false, false, false)
        @state = @states.pop
        return
      end

      write_indicator(",", false, false, false) unless first

      write_indent if @canonical || @column > @best_width
      @states.push(State::FlowSequenceItem)

      emit_node(event, false, true, false, false)
    end

    # Expect a flow key node.
    private def emit_flow_mapping_key(event : Event, first : Bool) : Nil
      if first
        write_indicator("{", true, true, false)
        increase_indent(true, false)
        @flow_level += 1
      end

      if event.type.mapping_end?
        @flow_level -= 1
        @indent = @indents.pop
        if @canonical && !first
          write_indicator(",", false, false, false)
          write_indent
        end
        write_indicator("}", false, false, false)
        @state = @states.pop
        return
      end

      write_indicator(",", false, false, false) unless first
      write_indent if @canonical || @column > @best_width

      if !@canonical && check_simple_key
        @states.push(State::FlowMappingSimpleValue)

        emit_node(event, false, false, true, true)
      else
        write_indicator("?", true, false, false)
        @states.push(State::FlowMappingValue)

        emit_node(event, false, false, true, false)
      end
    end

    # Expect a flow value node.
    private def emit_flow_mapping_value(event : Event, simple : Bool) : Nil
      if simple
        write_indicator(":", false, false, false)
      else
        write_indent if @canonical || @column > @best_width
        write_indicator(":", true, false, false)
      end
      @states.push(State::FlowMappingKey)
      emit_node(event, false, false, true, false)
    end

    # Expect a block item node.
    private def emit_block_sequence_item(event : Event, first : Bool) : Nil
      if first
        increase_indent(false, @mapping_context && !@indention)
      end

      if event.type.sequence_end?
        @indent = @indents.pop
        @state = @states.pop
        return
      end

      write_indent
      write_indicator("-", true, false, true)
      @states.push(State::BlockSequenceItem)

      emit_node(event, false, true, false, false)
    end

    # Expect a block key node.
    private def emit_block_mapping_key(event : Event, first : Bool) : Nil
      if first
        increase_indent(false, false)
      end

      if event.type.mapping_end?
        @indent = @indents.pop
        @state = @states.pop
        return
      end

      write_indent

      if check_simple_key
        @states.push(State::BlockMappingSimpleValue)

        emit_node(event, false, false, true, true)
      else
        write_indicator("?", true, false, true)
        @states.push(State::BlockMappingValue)

        emit_node(event, false, false, true, false)
      end
    end

    # Expect a block value node.
    private def emit_block_mapping_value(event : Event, simple : Bool) : Nil
      if simple
        write_indicator(":", false, false, false)
      else
        write_indent
        write_indicator(":", true, false, true)
      end
      @states.push(State::BlockMappingKey)

      emit_node(event, false, false, true, false)
    end

    # Expect a node.
    private def emit_node(event : Event, root : Bool, sequence : Bool, mapping : Bool,
                          simple_key : Bool) : Nil
      @root_context = root
      @sequence_context = sequence
      @mapping_context = mapping
      @simple_key_context = simple_key

      case event.type
      when .alias?          then emit_alias(event)
      when .scalar?         then emit_scalar(event)
      when .sequence_start? then emit_sequence_start(event)
      when .mapping_start?  then emit_mapping_start(event)
      else
        emitter_error("expected SCALAR, SEQUENCE-START, MAPPING-START, or ALIAS")
      end
    end

    # Expect ALIAS.
    private def emit_alias(event : Event) : Nil
      process_anchor
      put(0x20_u8) if @simple_key_context
      @state = @states.pop
    end

    # Expect SCALAR.
    private def emit_scalar(event : Event) : Nil
      select_scalar_style(event)
      process_anchor
      process_tag
      increase_indent(true, false)
      process_scalar
      @indent = @indents.pop
      @state = @states.pop
    end

    # Expect SEQUENCE-START.
    private def emit_sequence_start(event : Event) : Nil
      process_anchor
      process_tag

      if @flow_level != 0 || @canonical || event.sequence_style.flow? || check_empty_sequence
        @state = State::FlowSequenceFirstItem
      else
        @state = State::BlockSequenceFirstItem
      end
    end

    # Expect MAPPING-START.
    private def emit_mapping_start(event : Event) : Nil
      process_anchor
      process_tag

      if @flow_level != 0 || @canonical || event.mapping_style.flow? || check_empty_mapping
        @state = State::FlowMappingFirstKey
      else
        @state = State::BlockMappingFirstKey
      end
    end

    # Check if the document content is an empty scalar.
    private def check_empty_document : Bool
      false
    end

    # Check if the next events represent an empty sequence.
    private def check_empty_sequence : Bool
      return false if @events.size < 2

      @events[0].type.sequence_start? && @events[1].type.sequence_end?
    end

    # Check if the next events represent an empty mapping.
    private def check_empty_mapping : Bool
      return false if @events.size < 2

      @events[0].type.mapping_start? && @events[1].type.mapping_end?
    end

    # Check if the next node can be expressed as a simple key.
    private def check_simple_key : Bool
      event = @events.first
      anchor_length = @anchor.try(&.size) || 0
      handle_length = @tag_handle.try(&.size) || 0
      suffix_length = @tag_suffix.try(&.size) || 0

      length = case event.type
               when .alias?
                 anchor_length
               when .scalar?
                 return false if @scalar_multiline
                 anchor_length + handle_length + suffix_length + @scalar_value.size
               when .sequence_start?
                 return false unless check_empty_sequence
                 anchor_length + handle_length + suffix_length
               when .mapping_start?
                 return false unless check_empty_mapping
                 anchor_length + handle_length + suffix_length
               else
                 return false
               end

      length <= 128
    end

    # Determine an acceptable scalar style.
    private def select_scalar_style(event : Event) : Nil
      style = event.scalar_style
      no_tag = @tag_handle.nil? && @tag_suffix.nil?

      if no_tag && !event.plain_implicit? && !event.quoted_implicit?
        emitter_error("neither tag nor implicit flags are specified")
      end

      style = ScalarStyle::Plain if style.any?

      style = ScalarStyle::DoubleQuoted if @canonical

      style = ScalarStyle::DoubleQuoted if @simple_key_context && @scalar_multiline

      if style.plain?
        if (@flow_level != 0 && !@scalar_flow_plain_allowed) ||
           (@flow_level == 0 && !@scalar_block_plain_allowed)
          style = ScalarStyle::SingleQuoted
        end
        if @scalar_value.empty? && (@flow_level != 0 || @simple_key_context)
          style = ScalarStyle::SingleQuoted
        end
        if no_tag && !event.plain_implicit?
          style = ScalarStyle::SingleQuoted
        end
      end

      if style.single_quoted?
        style = ScalarStyle::DoubleQuoted unless @scalar_single_quoted_allowed
      end

      if style.literal? || style.folded?
        if !@scalar_block_allowed || @flow_level != 0 || @simple_key_context
          style = ScalarStyle::DoubleQuoted
        end
      end

      if no_tag && !event.quoted_implicit? && !style.plain?
        @tag_handle = "!".to_slice
      end

      @scalar_style = style
    end

    # Write an anchor.
    private def process_anchor : Nil
      anchor = @anchor
      return unless anchor

      write_indicator(@anchor_is_alias ? "*" : "&", true, false, false)

      write_anchor(anchor)
    end

    # Write a tag.
    private def process_tag : Nil
      handle = @tag_handle
      suffix = @tag_suffix
      return if handle.nil? && suffix.nil?

      if handle
        write_tag_handle(handle)
        write_tag_content(suffix, false, shorthand: true) if suffix
      elsif suffix
        write_indicator("!<", true, false, false)
        write_tag_content(suffix, false)
        write_indicator(">", false, false, false)
      end
    end

    # Write a scalar.
    private def process_scalar : Nil
      case @scalar_style
      when .plain?
        write_plain_scalar(@scalar_value, !@simple_key_context)
      when .single_quoted?
        write_single_quoted_scalar(@scalar_value, !@simple_key_context)
      when .double_quoted?
        write_double_quoted_scalar(@scalar_value, !@simple_key_context)
      when .literal?
        write_literal_scalar(@scalar_value)
      when .folded?
        write_folded_scalar(@scalar_value)
      else
        # Impossible.
      end
    end

    # Check if a %YAML directive is valid.
    private def analyze_version_directive(version_directive : VersionDirective) : Nil
      # (Any 1.x version, as the parser; the C library only takes 1.1 and 1.2.)
      if version_directive.major != 1 || version_directive.minor < 0
        emitter_error("incompatible %YAML directive")
      end
    end

    # Check if a %TAG directive is valid.
    private def analyze_tag_directive(tag_directive : TagDirective) : Nil
      check_utf8(tag_directive.handle)
      check_utf8(tag_directive.prefix)

      handle = c_string(tag_directive.handle)
      prefix = c_string(tag_directive.prefix)

      if handle.empty?
        emitter_error("tag handle must not be empty")
      end

      if handle[0] != 0x21 # '!'
        emitter_error("tag handle must start with '!'")
      end

      if handle[handle.size - 1] != 0x21
        emitter_error("tag handle must end with '!'")
      end

      i = 1
      while i < handle.size - 1
        unless alpha?(handle, i)
          emitter_error("tag handle must contain alphanumerical characters only")
        end
        i += char_width(handle, i)
      end

      if prefix.empty?
        emitter_error("tag prefix must not be empty")
      end
    end

    # Check if an anchor is valid.
    private def analyze_anchor(anchor : String, is_alias : Bool) : Nil
      check_utf8(anchor)
      string = c_string(anchor)

      if string.empty?
        emitter_error(is_alias ? "alias value must not be empty" : "anchor value must not be empty")
      end

      i = 0
      while i < string.size
        unless alpha?(string, i)
          emitter_error(is_alias ? "alias value must contain alphanumerical characters only" : "anchor value must contain alphanumerical characters only")
        end
        i += char_width(string, i)
      end

      @anchor = string
      @anchor_is_alias = is_alias
    end

    # Check if a tag is valid.
    private def analyze_tag(tag : String) : Nil
      check_utf8(tag)
      string = c_string(tag)

      if string.empty?
        emitter_error("tag value must not be empty")
      end

      @tag_directives.each do |tag_directive|
        prefix = c_string(tag_directive.prefix)
        if prefix.size < string.size && string[0, prefix.size] == prefix
          @tag_handle = c_string(tag_directive.handle)
          @tag_suffix = string[prefix.size..]
          return
        end
      end

      @tag_suffix = string
    end

    # Check if a scalar is valid.
    private def analyze_scalar(value : String) : Nil
      check_utf8(value)
      string = value.to_slice

      block_indicators = false
      flow_indicators = false
      line_breaks = false
      special_characters = false

      leading_space = false
      leading_break = false
      trailing_space = false
      trailing_break = false
      break_space = false
      space_break = false

      preceded_by_whitespace = false
      followed_by_whitespace = false
      previous_space = false
      previous_break = false

      @scalar_value = string

      if string.empty?
        @scalar_multiline = false
        @scalar_flow_plain_allowed = false
        @scalar_block_plain_allowed = true
        @scalar_single_quoted_allowed = true
        @scalar_block_allowed = false
        return
      end

      if (byte_at(string, 0) == 0x2D && byte_at(string, 1) == 0x2D && byte_at(string, 2) == 0x2D) ||
         (byte_at(string, 0) == 0x2E && byte_at(string, 1) == 0x2E && byte_at(string, 2) == 0x2E)
        block_indicators = true
        flow_indicators = true
      end

      preceded_by_whitespace = true
      followed_by_whitespace = blankz?(string, char_width(string, 0))

      i = 0
      while i < string.size
        c = string.unsafe_fetch(i)
        if i == 0
          case c
          when '#', ',', '[', ']', '{', '}', '&', '*', '!', '|', '>', '\'', '"', '%', '@', '`'
            flow_indicators = true
            block_indicators = true
          when '?', ':'
            flow_indicators = true
            block_indicators = true if followed_by_whitespace
          when '-'
            if followed_by_whitespace
              flow_indicators = true
              block_indicators = true
            end
          else
            # nothing
          end
        else
          case c
          when ',', '?', '[', ']', '{', '}'
            flow_indicators = true
          when ':'
            flow_indicators = true
            block_indicators = true if followed_by_whitespace
          when '#'
            if preceded_by_whitespace
              flow_indicators = true
              block_indicators = true
            end
          else
            # nothing
          end
        end

        if !printable?(string, i) || (c > 0x7F && !@unicode)
          special_characters = true
        end

        is_break = break?(string, i)
        line_breaks = true if is_break

        width = char_width(string, i)

        if c == 0x20
          leading_space = true if i == 0
          trailing_space = true if i + width == string.size
          break_space = true if previous_break
          previous_space = true
          previous_break = false
        elsif is_break
          leading_break = true if i == 0
          trailing_break = true if i + width == string.size
          space_break = true if previous_space
          previous_space = false
          previous_break = true
        else
          previous_space = false
          previous_break = false
        end

        preceded_by_whitespace = blankz?(string, i)
        i += width
        if i < string.size
          followed_by_whitespace = blankz?(string, i + char_width(string, i))
        end
      end

      @scalar_multiline = line_breaks

      @scalar_flow_plain_allowed = true
      @scalar_block_plain_allowed = true
      @scalar_single_quoted_allowed = true
      @scalar_block_allowed = true

      if leading_space || leading_break || trailing_space || trailing_break
        @scalar_flow_plain_allowed = false
        @scalar_block_plain_allowed = false
      end

      if trailing_space
        @scalar_block_allowed = false
      end

      if break_space
        @scalar_flow_plain_allowed = false
        @scalar_block_plain_allowed = false
        @scalar_single_quoted_allowed = false
      end

      if space_break || special_characters
        @scalar_flow_plain_allowed = false
        @scalar_block_plain_allowed = false
        @scalar_single_quoted_allowed = false
        @scalar_block_allowed = false
      end

      if line_breaks
        @scalar_flow_plain_allowed = false
        @scalar_block_plain_allowed = false
      end

      if flow_indicators
        @scalar_flow_plain_allowed = false
      end

      if block_indicators
        @scalar_block_plain_allowed = false
      end
    end

    # Check if the event data is valid.
    private def analyze_event(event : Event) : Nil
      @anchor = nil
      @tag_handle = nil
      @tag_suffix = nil
      @scalar_value = EMPTY_BYTES

      case event.type
      when .alias?
        analyze_anchor(event.anchor || "", true)
      when .scalar?
        if anchor = event.anchor
          analyze_anchor(anchor, false)
        end
        tag = event.tag
        if tag && (@canonical || (!event.plain_implicit? && !event.quoted_implicit?))
          analyze_tag(tag)
        end
        analyze_scalar(event.value || "")
      when .sequence_start?, .mapping_start?
        if anchor = event.anchor
          analyze_anchor(anchor, false)
        end
        tag = event.tag
        if tag && (@canonical || !event.implicit?)
          analyze_tag(tag)
        end
      else
        # nothing
      end
    end

    # Write the BOM character.
    private def write_bom : Nil
      flush_if_needed

      @buffer[@buffer_pos] = 0xEF_u8
      @buffer[@buffer_pos + 1] = 0xBB_u8
      @buffer[@buffer_pos + 2] = 0xBF_u8
      @buffer_pos += 3
    end

    private def write_indent : Nil
      indent = @indent >= 0 ? @indent : 0

      if !@indention || @column > indent || (@column == indent && !@whitespace)
        put_break
      end

      while @column < indent
        put(0x20_u8)
      end

      @whitespace = true
      @indention = true
    end

    private def write_indicator(indicator : String, need_whitespace : Bool,
                                is_whitespace : Bool, is_indention : Bool) : Nil
      if need_whitespace && !@whitespace
        put(0x20_u8)
      end

      write_all(indicator.to_slice)

      @whitespace = is_whitespace
      @indention = @indention && is_indention
    end

    private def write_anchor(value : Bytes) : Nil
      write_all(value)

      @whitespace = false
      @indention = false
    end

    private def write_tag_handle(value : Bytes) : Nil
      put(0x20_u8) unless @whitespace

      write_all(value)

      @whitespace = false
      @indention = false
    end

    # In a *shorthand* tag (`!handle!suffix`) the flow indicators `,`, `[`
    # and `]` are not allowed and are URI-escaped. (The C library writes
    # them as is, which breaks the tag in a flow collection.)
    private def write_tag_content(value : Bytes, need_whitespace : Bool, shorthand : Bool = false) : Nil
      if need_whitespace && !@whitespace
        put(0x20_u8)
      end

      i = 0
      while i < value.size
        c = value.unsafe_fetch(i)
        safe = alpha?(value, i)
        unless safe
          case c
          when ';', '/', '?', ':', '@', '&', '=', '+', '$', '_', '.', '~', '*', '\'', '(', ')'
            safe = true
          when ',', '[', ']'
            safe = !shorthand
          else
            # nothing
          end
        end

        if safe
          i = write(value, i)
        else
          width = char_width(value, i)
          width.times do
            octet = byte_at(value, i)
            i += 1
            put(0x25_u8) # '%'
            put(hex_digit(octet >> 4))
            put(hex_digit(octet & 0x0F))
          end
        end
      end

      @whitespace = false
      @indention = false
    end

    private def write_plain_scalar(value : Bytes, allow_breaks : Bool) : Nil
      spaces = false
      breaks = false

      # Avoid trailing spaces for empty values in block mode.
      # In flow mode, we still want the space to prevent ambiguous things
      # like {a:}.
      # Currently, the emitter forbids any plain empty scalar in flow mode
      # (e.g. it outputs {a: ''} instead), so @flow_level will never be
      # non-zero here.
      if !@whitespace && (!value.empty? || @flow_level != 0)
        put(0x20_u8)
      end

      i = 0
      while i < value.size
        if space?(value, i)
          if allow_breaks && !spaces && @column > @best_width && !space?(value, i + 1)
            write_indent
            i += char_width(value, i)
          else
            i = write(value, i)
          end
          spaces = true
        elsif break?(value, i)
          if !breaks && value.unsafe_fetch(i) == 0x0A
            put_break
          end
          i = write_break(value, i)
          @indention = true
          breaks = true
        else
          write_indent if breaks
          i = write(value, i)
          @indention = false
          spaces = false
          breaks = false
        end
      end

      @whitespace = false
      @indention = false
    end

    private def write_single_quoted_scalar(value : Bytes, allow_breaks : Bool) : Nil
      spaces = false
      breaks = false

      write_indicator("'", true, false, false)

      i = 0
      while i < value.size
        if space?(value, i)
          if allow_breaks && !spaces && @column > @best_width &&
             i != 0 && i != value.size - 1 && !space?(value, i + 1)
            write_indent
            i += char_width(value, i)
          else
            i = write(value, i)
          end
          spaces = true
        elsif break?(value, i)
          if !breaks && value.unsafe_fetch(i) == 0x0A
            put_break
          end
          i = write_break(value, i)
          @indention = true
          breaks = true
        else
          write_indent if breaks
          if value.unsafe_fetch(i) == 0x27
            put(0x27_u8)
          end
          i = write(value, i)
          @indention = false
          spaces = false
          breaks = false
        end
      end

      write_indent if breaks

      write_indicator("'", false, false, false)

      @whitespace = false
      @indention = false
    end

    private def write_double_quoted_scalar(value : Bytes, allow_breaks : Bool) : Nil
      spaces = false

      write_indicator("\"", true, false, false)

      i = 0
      while i < value.size
        c = value.unsafe_fetch(i)
        if !printable?(value, i) || (!@unicode && c > 0x7F) || bom?(value, i) ||
           break?(value, i) || c == 0x22 || c == 0x5C
          width = char_width(value, i)
          code = case width
                 when 1 then (c & 0x7F).to_u32
                 when 2 then (c & 0x1F).to_u32
                 when 3 then (c & 0x0F).to_u32
                 when 4 then (c & 0x07).to_u32
                 else        0_u32
                 end
          k = 1
          while k < width
            code = (code << 6) + (byte_at(value, i + k) & 0x3F)
            k += 1
          end
          i += width

          put(0x5C_u8) # '\\'

          case code
          when   0x00 then put('0'.ord.to_u8)
          when   0x07 then put('a'.ord.to_u8)
          when   0x08 then put('b'.ord.to_u8)
          when   0x09 then put('t'.ord.to_u8)
          when   0x0A then put('n'.ord.to_u8)
          when   0x0B then put('v'.ord.to_u8)
          when   0x0C then put('f'.ord.to_u8)
          when   0x0D then put('r'.ord.to_u8)
          when   0x1B then put('e'.ord.to_u8)
          when   0x22 then put('"'.ord.to_u8)
          when   0x5C then put('\\'.ord.to_u8)
          when   0x85 then put('N'.ord.to_u8)
          when   0xA0 then put('_'.ord.to_u8)
          when 0x2028 then put('L'.ord.to_u8)
          when 0x2029 then put('P'.ord.to_u8)
          else
            if code <= 0xFF
              put('x'.ord.to_u8)
              digits = 2
            elsif code <= 0xFFFF
              put('u'.ord.to_u8)
              digits = 4
            else
              put('U'.ord.to_u8)
              digits = 8
            end
            shift = (digits - 1) * 4
            while shift >= 0
              put(hex_digit(((code >> shift) & 0x0F).to_u8))
              shift -= 4
            end
          end
          spaces = false
        elsif c == 0x20
          if allow_breaks && !spaces && @column > @best_width && i != 0 && i != value.size - 1
            write_indent
            if space?(value, i + 1)
              put(0x5C_u8)
            end
            i += char_width(value, i)
          else
            i = write(value, i)
          end
          spaces = true
        else
          i = write(value, i)
          spaces = false
        end
      end

      write_indicator("\"", false, false, false)

      @whitespace = false
      @indention = false
    end

    private def write_block_scalar_hints(string : Bytes) : Nil
      chomp_hint = nil

      if space?(string, 0) || break?(string, 0)
        indent_hint = ('0'.ord + @best_indent).unsafe_chr.to_s
        write_indicator(indent_hint, false, false, false)
      end

      @open_ended = 0

      i = string.size
      if i == 0
        chomp_hint = "-"
      else
        i -= 1
        while i > 0 && (string.unsafe_fetch(i) & 0xC0) == 0x80
          i -= 1
        end
        if !break?(string, i)
          chomp_hint = "-"
        elsif i == 0
          chomp_hint = "+"
          @open_ended = 2
        else
          i -= 1
          while i > 0 && (string.unsafe_fetch(i) & 0xC0) == 0x80
            i -= 1
          end
          if break?(string, i)
            chomp_hint = "+"
            @open_ended = 2
          end
        end
      end

      if chomp_hint
        write_indicator(chomp_hint, false, false, false)
      end
    end

    private def write_literal_scalar(value : Bytes) : Nil
      breaks = true

      write_indicator("|", true, false, false)
      write_block_scalar_hints(value)
      put_break
      @indention = true
      @whitespace = true

      i = 0
      while i < value.size
        if break?(value, i)
          i = write_break(value, i)
          @indention = true
          breaks = true
        else
          write_indent if breaks
          i = write(value, i)
          @indention = false
          breaks = false
        end
      end
    end

    private def write_folded_scalar(value : Bytes) : Nil
      breaks = true
      leading_spaces = true

      write_indicator(">", true, false, false)
      write_block_scalar_hints(value)
      put_break
      @indention = true
      @whitespace = true

      i = 0
      while i < value.size
        if break?(value, i)
          if !breaks && !leading_spaces && value.unsafe_fetch(i) == 0x0A
            k = 0
            while break?(value, i + k)
              k += char_width(value, i + k)
            end
            unless blankz?(value, i + k)
              put_break
            end
          end
          i = write_break(value, i)
          @indention = true
          breaks = true
        else
          if breaks
            write_indent
            leading_spaces = blank?(value, i)
          end
          # A line that starts with a space is "more indented": its breaks
          # are not folded, so it must not be wrapped. (The C library wraps
          # it, which turns a space into a line break.)
          if !breaks && !leading_spaces && space?(value, i) && !space?(value, i + 1) &&
             @column > @best_width
            write_indent
            i += char_width(value, i)
          else
            i = write(value, i)
          end
          @indention = false
          breaks = false
        end
      end
    end

    # --- Low level output -------------------------------------------------

    # Flush the buffer if needed.
    @[AlwaysInline]
    private def flush_if_needed : Nil
      flush unless @buffer_pos + 5 < OUTPUT_BUFFER_SIZE
    end

    # Put a character to the output buffer.
    @[AlwaysInline]
    private def put(value : UInt8) : Nil
      flush_if_needed
      @buffer.unsafe_put(@buffer_pos, value)
      @buffer_pos += 1
      @column += 1
    end

    # Put a line break to the output buffer.
    private def put_break : Nil
      flush_if_needed
      case @line_break
      when .cr?
        @buffer.unsafe_put(@buffer_pos, 0x0D_u8)
        @buffer_pos += 1
      when .ln?
        @buffer.unsafe_put(@buffer_pos, 0x0A_u8)
        @buffer_pos += 1
      when .crln?
        @buffer.unsafe_put(@buffer_pos, 0x0D_u8)
        @buffer.unsafe_put(@buffer_pos + 1, 0x0A_u8)
        @buffer_pos += 2
      else
        # nothing
      end
      @column = 0
      @line += 1
    end

    # Copy the bytes of the character at *index* of *string* into the buffer.
    @[AlwaysInline]
    private def copy_char(string : Bytes, index : Int32) : Int32
      width = char_width(string, index)
      # An invalid leading octet cannot occur (strings are checked), but
      # never loop forever on it.
      width = 1 if width == 0
      width.times do |k|
        @buffer.unsafe_put(@buffer_pos, byte_at(string, index + k))
        @buffer_pos += 1
      end
      index + width
    end

    # Copy a character from a string into the buffer. Returns the index of
    # the next character.
    @[AlwaysInline]
    private def write(string : Bytes, index : Int32) : Int32
      flush_if_needed
      index = copy_char(string, index)
      @column += 1
      index
    end

    # Copy a whole string into the buffer.
    private def write_all(string : Bytes) : Nil
      i = 0
      while i < string.size
        i = write(string, i)
      end
    end

    # Copy a line break character from a string into the buffer. Returns the
    # index of the next character.
    private def write_break(string : Bytes, index : Int32) : Int32
      flush_if_needed
      if string.unsafe_fetch(index) == 0x0A
        put_break
        index + 1
      else
        index = copy_char(string, index)
        @column = 0
        @line += 1
        index
      end
    end

    # --- Character classification ----------------------------------------

    # The octet at *index*, or NUL past the end (the C strings are NUL
    # terminated).
    @[AlwaysInline]
    private def byte_at(string : Bytes, index : Int32) : UInt8
      index < string.size ? string.unsafe_fetch(index) : 0_u8
    end

    # The width of the character at *index* (0 for an invalid leading octet).
    @[AlwaysInline]
    private def char_width(string : Bytes, index : Int32) : Int32
      octet = byte_at(string, index)
      if octet & 0x80 == 0x00
        1
      elsif octet & 0xE0 == 0xC0
        2
      elsif octet & 0xF0 == 0xE0
        3
      elsif octet & 0xF8 == 0xF0
        4
      else
        0
      end
    end

    # Is the character an alphabetical character, a digit, '_', or '-'?
    @[AlwaysInline]
    private def alpha?(string : Bytes, index : Int32) : Bool
      c = byte_at(string, index)
      (0x30 <= c <= 0x39) || (0x41 <= c <= 0x5A) || (0x61 <= c <= 0x7A) || c == 0x5F || c == 0x2D
    end

    # Can the character be printed unescaped?
    #
    # NEL (U+0085), LS (U+2028) and PS (U+2029) are not: they are line breaks
    # for a YAML 1.1 parser and plain characters for a YAML 1.2 one, so they
    # are always written as `\N`, `\L` and `\P` in a double quoted scalar.
    private def printable?(string : Bytes, index : Int32) : Bool
      c0 = byte_at(string, index)
      return true if c0 == 0x0A || (0x20 <= c0 <= 0x7E)
      return false if c0 < 0xC2
      c1 = byte_at(string, index + 1)
      return c1 >= 0xA0 if c0 == 0xC2
      if c0 == 0xE2 && c1 == 0x80
        c2 = byte_at(string, index + 2)
        return false if c2 == 0xA8 || c2 == 0xA9
      end
      return true if c0 < 0xED
      return c1 < 0xA0 if c0 == 0xED
      return true if c0 == 0xEE
      if c0 == 0xEF
        c2 = byte_at(string, index + 2)
        return !(c1 == 0xBB && c2 == 0xBF) && !(c1 == 0xBF && (c2 == 0xBE || c2 == 0xBF))
      end
      false
    end

    @[AlwaysInline]
    private def bom?(string : Bytes, index : Int32) : Bool
      byte_at(string, index) == 0xEF && byte_at(string, index + 1) == 0xBB &&
        byte_at(string, index + 2) == 0xBF
    end

    @[AlwaysInline]
    private def space?(string : Bytes, index : Int32) : Bool
      byte_at(string, index) == 0x20
    end

    @[AlwaysInline]
    private def blank?(string : Bytes, index : Int32) : Bool
      c = byte_at(string, index)
      c == 0x20 || c == 0x09
    end

    # Is the character a line break (CR or LF)? NEL, LS and PS are not line
    # breaks in YAML 1.2.
    @[AlwaysInline]
    private def break?(string : Bytes, index : Int32) : Bool
      c = byte_at(string, index)
      c == 0x0D || c == 0x0A
    end

    # Is the character a blank, a line break or NUL?
    @[AlwaysInline]
    private def blankz?(string : Bytes, index : Int32) : Bool
      blank?(string, index) || break?(string, index) || byte_at(string, index) == 0
    end

    @[AlwaysInline]
    private def hex_digit(value : UInt8) : UInt8
      value < 10 ? value + 0x30_u8 : value + 0x37_u8
    end

    # The bytes of an anchor, a tag or a tag directive. (The C library
    # cuts them at the first NUL; here a NUL is URI-escaped in a tag and
    # rejected in an anchor or a tag handle.)
    private def c_string(string : String) : Bytes
      string.to_slice
    end

    # Check that the string is valid UTF-8, like `yaml_check_utf8` which the
    # C library applies when an event is created (surrogates and values above
    # U+10FFFF, which it lets through, are rejected as well).
    private def check_utf8(string : String) : Nil
      bytes = string.to_slice
      i = 0
      size = bytes.size
      while i < size
        octet = bytes.unsafe_fetch(i)
        if octet & 0x80 == 0x00
          width = 1
          value = (octet & 0x7F).to_u32
        elsif octet & 0xE0 == 0xC0
          width = 2
          value = (octet & 0x1F).to_u32
        elsif octet & 0xF0 == 0xE0
          width = 3
          value = (octet & 0x0F).to_u32
        elsif octet & 0xF8 == 0xF0
          width = 4
          value = (octet & 0x07).to_u32
        else
          emitter_error("invalid UTF-8 sequence")
        end
        emitter_error("invalid UTF-8 sequence") if i + width > size
        k = 1
        while k < width
          octet = bytes.unsafe_fetch(i + k)
          emitter_error("invalid UTF-8 sequence") if octet & 0xC0 != 0x80
          value = (value << 6) + (octet & 0x3F)
          k += 1
        end
        unless width == 1 ||
               (width == 2 && value >= 0x80) ||
               (width == 3 && value >= 0x800) ||
               (width == 4 && value >= 0x10000)
          emitter_error("invalid UTF-8 sequence")
        end
        if 0xD800 <= value <= 0xDFFF || value > 0x10FFFF
          emitter_error("invalid UTF-8 sequence")
        end
        i += width
      end
    end
  end
end
