module Libyaml
  # The scanner: transforms the input stream into a sequence of tokens.
  # A port of `scanner.c`.
  class Parser
    # The maximum number of digits of a `%YAML` directive version number.
    private MAX_NUMBER_LENGTH = 9

    # A potential simple key.
    private record SimpleKey,
      # Is a simple key possible?
      possible : Bool = false,
      # Is a simple key required?
      required : Bool = false,
      # The number of the token.
      token_number : Int32 = 0,
      # The position mark.
      mark : Mark = Mark.new,
      # Does the key follow a tab used as indentation?
      tabbed : Bool = false

    # The current position (split into three ivars to avoid rebuilding a
    # `Mark` for every character).
    @mark_index : Int32 = 0
    @mark_line : Int32 = 0
    @mark_column : Int32 = 0

    # Have we started to scan the input stream?
    @stream_start_produced : Bool = false
    # Have we reached the end of the input stream?
    @stream_end_produced : Bool = false
    # The number of unclosed '[' and '{' indicators.
    @flow_level : Int32 = 0
    # The tokens queue.
    @tokens : Deque(Token) = Deque(Token).new(16)
    # The number of tokens fetched from the queue.
    @tokens_parsed : Int32 = 0
    # Does the tokens queue contain a token ready for dequeueing?
    @token_available : Bool = false
    # The indentation levels stack.
    @indents : Array(Int32) = Array(Int32).new(16)
    # The current indentation level.
    @indent : Int32 = 0
    # May a simple key occur at the current position?
    @simple_key_allowed : Bool = false
    # The stack of simple keys.
    @simple_keys : Array(SimpleKey) = Array(SimpleKey).new(16)
    # Every simple key below this index of `@simple_keys` is known to be
    # impossible.
    #
    # A potential simple key is only ever saved at the top of the stack, so
    # the positions and the token numbers of the possible keys strictly
    # increase with the flow level. Hence, if a key is stale, the keys of the
    # lower levels are stale as well, and only the lowest possible key can
    # occupy the head position of the token queue. This lets the checks below
    # stop at the first live key instead of walking the whole stack for every
    # token as the C library does (which is quadratic in the nesting depth).
    @simple_keys_low : Int32 = 0
    # For each flow level (the index 0 is the block context): is the flow
    # collection a mapping? Parallel to `@simple_keys`.
    @flow_mappings : Array(Bool) = Array(Bool).new(16)
    # Is the previous token the end of a JSON-like node (a quoted scalar or
    # a flow collection)? In the flow context a ':' that follows such a node
    # is a value indicator whatever comes next (`{"a":1}`).
    @after_json_node : Bool = false
    # Did the previous token end by consuming white space? ('#' starts a
    # comment only at the beginning of a line or after white space.)
    @space_before : Bool = false
    @block_scalar_eof_line : Bool = false
    # In the block context: was a tab found in the white space before the
    # current token, where it stands for indentation (at the beginning of a
    # line or after '-', '?' or ':')? A tab may separate tokens anywhere, but
    # a block collection cannot start after one: indentation is made of
    # spaces only. (The C library rejects such tabs altogether.)
    @tab_before : Bool = false
    # The number of spaces before the first tab of the current line if the
    # current token is the first of its line and follows a tab, else -1.
    @tab_column : Int32 = -1
    # The same, handed over by a plain scalar that consumed the white space
    # at the beginning of the line of the next token.
    @tab_carry : Bool = false
    @tab_carry_column : Int32 = -1
    # The error that stopped the scanner (re-raised on further use).
    @scanner_failure : Error? = nil

    # Scratch buffers reused by the token scanners.
    @scan_string : IO::Memory = IO::Memory.new(64)
    @scan_leading_break : IO::Memory = IO::Memory.new(8)
    @scan_trailing_breaks : IO::Memory = IO::Memory.new(8)
    @scan_whitespaces : IO::Memory = IO::Memory.new(16)

    # The current position in the input stream.
    def mark : Mark
      Mark.new(@mark_index, @mark_line, @mark_column)
    end

    # Scans the input stream and returns the next token, or `nil` once the
    # `StreamEnd` token has been returned.
    #
    # Mixing calls to `#scan` with `#parse` or `#load` on the same parser
    # corrupts it.
    def scan : Token?
      # No tokens after STREAM-END or an error.
      return nil if @stream_end_produced || @scanner_failure

      # Ensure that the tokens queue contains enough tokens.
      fetch_more_tokens unless @token_available

      # Fetch the next token from the queue.
      token = @tokens.shift
      @token_available = false
      @tokens_parsed += 1

      @stream_end_produced = true if token.type.stream_end?

      token
    end

    # Returns the next token without removing it from the queue.
    protected def peek_token : Token
      fetch_more_tokens unless @token_available
      @tokens.first
    end

    # Removes the next token from the queue.
    protected def skip_token : Nil
      @token_available = false
      @tokens_parsed += 1
      token = @tokens.shift
      @stream_end_produced = token.type.stream_end?
    end

    # ------------------------------------------------------------------
    # Buffer access helpers (the macros of yaml_private.h and scanner.c).
    # ------------------------------------------------------------------

    # Ensures that the buffer contains the required number of characters.
    @[AlwaysInline]
    private def cache(length : Int32) : Nil
      update_buffer(length) if @unread < length
    end

    # The octet at the specified offset from the current position.
    @[AlwaysInline]
    private def octet(offset : Int32 = 0) : UInt8
      @buffer.unsafe_fetch(@buffer_pos + offset)
    end

    @[AlwaysInline]
    private def check?(char : Char, offset : Int32 = 0) : Bool
      octet(offset) == char.ord
    end

    # Is it an alphabetical character, a digit, '_', or '-'?
    @[AlwaysInline]
    private def alpha?(offset : Int32 = 0) : Bool
      c = octet(offset)
      (0x30_u8 <= c <= 0x39_u8) || (0x41_u8 <= c <= 0x5A_u8) || (0x61_u8 <= c <= 0x7A_u8) ||
        c == 0x5F_u8 || c == 0x2D_u8
    end

    @[AlwaysInline]
    private def digit?(offset : Int32 = 0) : Bool
      0x30_u8 <= octet(offset) <= 0x39_u8
    end

    @[AlwaysInline]
    private def as_digit(offset : Int32 = 0) : Int32
      octet(offset).to_i32 - 0x30
    end

    @[AlwaysInline]
    private def hex?(offset : Int32 = 0) : Bool
      c = octet(offset)
      (0x30_u8 <= c <= 0x39_u8) || (0x41_u8 <= c <= 0x46_u8) || (0x61_u8 <= c <= 0x66_u8)
    end

    @[AlwaysInline]
    private def as_hex(offset : Int32 = 0) : Int32
      c = octet(offset).to_i32
      if 0x41 <= c <= 0x46
        c - 0x41 + 10
      elsif 0x61 <= c <= 0x66
        c - 0x61 + 10
      else
        c - 0x30
      end
    end

    # Is it NUL (the end of the stream)?
    @[AlwaysInline]
    private def z?(offset : Int32 = 0) : Bool
      octet(offset) == 0_u8
    end

    @[AlwaysInline]
    private def bom?(offset : Int32 = 0) : Bool
      octet(offset) == 0xEF_u8 && octet(offset + 1) == 0xBB_u8 && octet(offset + 2) == 0xBF_u8
    end

    @[AlwaysInline]
    private def space?(offset : Int32 = 0) : Bool
      octet(offset) == 0x20_u8
    end

    @[AlwaysInline]
    private def tab?(offset : Int32 = 0) : Bool
      octet(offset) == 0x09_u8
    end

    @[AlwaysInline]
    private def blank?(offset : Int32 = 0) : Bool
      c = octet(offset)
      c == 0x20_u8 || c == 0x09_u8
    end

    # Is it a line break (CR or LF)?
    #
    # YAML 1.2 dropped NEL (U+0085), LS (U+2028) and PS (U+2029), which were
    # line breaks in YAML 1.1 (and are in the C library): they are ordinary
    # characters here.
    @[AlwaysInline]
    private def break?(offset : Int32 = 0) : Bool
      c = octet(offset)
      c == 0x0D_u8 || c == 0x0A_u8
    end

    @[AlwaysInline]
    private def crlf?(offset : Int32 = 0) : Bool
      octet(offset) == 0x0D_u8 && octet(offset + 1) == 0x0A_u8
    end

    @[AlwaysInline]
    private def breakz?(offset : Int32 = 0) : Bool
      break?(offset) || z?(offset)
    end

    @[AlwaysInline]
    private def blankz?(offset : Int32 = 0) : Bool
      blank?(offset) || breakz?(offset)
    end

    # The width in bytes of the character at the current position.
    @[AlwaysInline]
    private def char_width : Int32
      c = octet
      if c & 0x80 == 0x00
        1
      elsif c & 0xE0 == 0xC0
        2
      elsif c & 0xF0 == 0xE0
        3
      elsif c & 0xF8 == 0xF0
        4
      else
        0
      end
    end

    # Advances the buffer pointer by one character.
    @[AlwaysInline]
    private def skip_char : Nil
      @mark_index += 1
      @mark_column += 1
      @unread -= 1
      @buffer_pos += char_width
    end

    # Advances the buffer pointer over a line break.
    private def skip_line : Nil
      if crlf?
        @mark_index += 2
        @mark_column = 0
        @mark_line += 1
        @unread -= 2
        @buffer_pos += 2
      elsif break?
        @mark_index += 1
        @mark_column = 0
        @mark_line += 1
        @unread -= 1
        @buffer_pos += char_width
      end
    end

    # Copies a character to *string* and advances the buffer pointer.
    @[AlwaysInline]
    private def read_char(string : IO::Memory) : Nil
      width = char_width
      if width == 1
        string.write_byte(octet)
      else
        string.write(@buffer[@buffer_pos, width])
      end
      @buffer_pos += width
      @mark_index += 1
      @mark_column += 1
      @unread -= 1
    end

    # Copies a line break to *string* (normalizing CR LF, CR, LF and NEL to
    # LF) and advances the buffer pointer.
    private def read_line(string : IO::Memory) : Nil
      c = octet
      if c == 0x0D_u8 && octet(1) == 0x0A_u8
        # CR LF -> LF
        string.write_byte(0x0A_u8)
        @buffer_pos += 2
        @mark_index += 2
        @mark_column = 0
        @mark_line += 1
        @unread -= 2
      elsif c == 0x0D_u8 || c == 0x0A_u8
        # CR|LF -> LF
        string.write_byte(0x0A_u8)
        @buffer_pos += 1
        @mark_index += 1
        @mark_column = 0
        @mark_line += 1
        @unread -= 1
      end
    end

    # Does *string* start with the given octet? (An empty string starts
    # with NUL, as the zero-filled C strings do.)
    @[AlwaysInline]
    private def first_octet(string : IO::Memory) : UInt8
      string.bytesize == 0 ? 0_u8 : string.to_slice.unsafe_fetch(0)
    end

    # Appends the UTF-8 encoding of *value* to *string*.
    private def write_code_point(string : IO::Memory, value : UInt32) : Nil
      if value <= 0x7F
        string.write_byte(value.to_u8!)
      elsif value <= 0x7FF
        string.write_byte((0xC0_u32 + (value >> 6)).to_u8!)
        string.write_byte((0x80_u32 + (value & 0x3F)).to_u8!)
      elsif value <= 0xFFFF
        string.write_byte((0xE0_u32 + (value >> 12)).to_u8!)
        string.write_byte((0x80_u32 + ((value >> 6) & 0x3F)).to_u8!)
        string.write_byte((0x80_u32 + (value & 0x3F)).to_u8!)
      else
        string.write_byte((0xF0_u32 + (value >> 18)).to_u8!)
        string.write_byte((0x80_u32 + ((value >> 12) & 0x3F)).to_u8!)
        string.write_byte((0x80_u32 + ((value >> 6) & 0x3F)).to_u8!)
        string.write_byte((0x80_u32 + (value & 0x3F)).to_u8!)
      end
    end

    # Builds the String of a tag URI. (The C library cuts it at the first
    # NUL, which `%00` can produce; here the NUL is kept.)
    private def c_string(string : IO::Memory) : String
      String.new(string.to_slice)
    end

    # Raises a scanner error at the current position.
    private def scanner_error(context : String?, context_mark : Mark, problem : String) : NoReturn
      raise ScannerError.new(problem, mark, context, context_mark)
    end

    # ------------------------------------------------------------------
    # High-level token API.
    # ------------------------------------------------------------------

    # Ensures that the tokens queue contains at least one token which can be
    # returned to the parser.
    protected def fetch_more_tokens : Nil
      if failure = @scanner_failure
        raise failure
      end

      begin
        # While we need more tokens to fetch, do it.
        loop do
          # Check if we really need to fetch more tokens.
          need_more_tokens = false

          if @tokens.empty?
            # Queue is empty.
            need_more_tokens = true
          else
            # Check if any potential simple key may occupy the head position.
            stale_simple_keys

            # After the call above, `@simple_keys_low` is the lowest possible
            # key (if any); the keys above it have greater token numbers.
            if (simple_key = @simple_keys[@simple_keys_low]?) &&
               simple_key.token_number == @tokens_parsed
              need_more_tokens = true
            end
          end

          # We are finished.
          break unless need_more_tokens

          # Fetch the next token.
          fetch_next_token
        end
      rescue ex : Error
        @scanner_failure = ex
        raise ex
      end

      @token_available = true
    end

    # The dispatcher for token fetchers.
    private def fetch_next_token : Nil
      # Ensure that the buffer is initialized.
      cache(1)

      # Check if we just started scanning. Fetch STREAM-START then.
      return fetch_stream_start unless @stream_start_produced

      # Eat whitespaces and comments until we reach the next token.
      scan_to_next_token

      # Remove obsolete potential simple keys.
      stale_simple_keys

      # Check the indentation level against the current column.
      unroll_indent(@mark_column)

      # Ensure that the buffer contains at least 4 characters. 4 is the
      # length of the longest indicators ('--- ' and '... ').
      cache(4)

      c = octet

      after_json_node = @after_json_node
      @after_json_node = false
      flow = @flow_level != 0

      # The lines of a flow collection must be indented more than the block
      # collection that contains it. (Not checked by the C library. The
      # closing bracket is tolerated at any column, as it is commonly put
      # under the key.)
      if flow && (@tab_column >= 0 ? @tab_column : @mark_column) <= @indent &&
         c != 0_u8 && c != 0x5D_u8 && c != 0x7D_u8
        scanner_error("while scanning a flow collection", mark,
          "found a line that is not indented enough")
      end

      # Is it the end of the stream?
      return fetch_stream_end if c == 0_u8

      # Is it a directive?
      return fetch_directive if @mark_column == 0 && c == 0x25_u8 # '%'

      # Is it the document start indicator?
      if @mark_column == 0 && check?('-', 0) && check?('-', 1) && check?('-', 2) && blankz?(3)
        return fetch_document_indicator(TokenType::DocumentStart)
      end

      # Is it the document end indicator?
      if @mark_column == 0 && check?('.', 0) && check?('.', 1) && check?('.', 2) && blankz?(3)
        return fetch_document_indicator(TokenType::DocumentEnd)
      end

      # Is it the flow sequence start indicator?
      return fetch_flow_collection_start(TokenType::FlowSequenceStart) if c == 0x5B_u8 # '['

      # Is it the flow mapping start indicator?
      return fetch_flow_collection_start(TokenType::FlowMappingStart) if c == 0x7B_u8 # '{'

      # Is it the flow sequence end indicator?
      return fetch_flow_collection_end(TokenType::FlowSequenceEnd) if c == 0x5D_u8 # ']'

      # Is it the flow mapping end indicator?
      return fetch_flow_collection_end(TokenType::FlowMappingEnd) if c == 0x7D_u8 # '}'

      # Is it the flow entry indicator?
      return fetch_flow_entry if c == 0x2C_u8 # ','

      # Is it the block entry indicator?
      return fetch_block_entry if c == 0x2D_u8 && blankz?(1) # '-'

      # Is it the key indicator? ('?' followed by a character that may be
      # part of a plain scalar starts a plain scalar, in the flow context too.)
      return fetch_key if c == 0x3F_u8 && (blankz?(1) || (flow && flow_indicator?(1))) # '?'

      # Is it the value indicator? In the flow context it also is one right
      # after a JSON-like key.
      if c == 0x3A_u8 && (blankz?(1) || (flow && (flow_indicator?(1) || after_json_node))) # ':'
        return fetch_value
      end

      # Is it an alias?
      return fetch_anchor(TokenType::Alias) if c == 0x2A_u8 # '*'

      # Is it an anchor?
      return fetch_anchor(TokenType::Anchor) if c == 0x26_u8 # '&'

      # Is it a tag?
      return fetch_tag if c == 0x21_u8 # '!'

      # Is it a literal scalar?
      return fetch_block_scalar(literal: true) if c == 0x7C_u8 && @flow_level == 0 # '|'

      # Is it a folded scalar?
      return fetch_block_scalar(literal: false) if c == 0x3E_u8 && @flow_level == 0 # '>'

      # Is it a single-quoted scalar?
      return fetch_flow_scalar(single: true) if c == 0x27_u8 # '\''

      # Is it a double-quoted scalar?
      return fetch_flow_scalar(single: false) if c == 0x22_u8 # '"'

      # Is it a plain scalar?
      #
      # A plain scalar may start with any non-blank characters except
      #
      #      '-', '?', ':', ',', '[', ']', '{', '}',
      #      '#', '&', '*', '!', '|', '>', '\'', '\"',
      #      '%', '@', '`'.
      #
      # In the block context (and, for the '-' indicator, in the flow context
      # too), it may also start with the characters
      #
      #      '-', '?', ':'
      #
      # if it is followed by a non-space character.
      #
      # The last rule is more restrictive than the specification requires.
      if !(blankz? || check?('-') || check?('?') || check?(':') ||
         check?(',') || check?('[') || check?(']') || check?('{') ||
         check?('}') || check?('#') || check?('&') || check?('*') ||
         check?('!') || check?('|') || check?('>') || check?('\'') ||
         check?('"') || check?('%') || check?('@') || check?('`')) ||
         ((check?('-') || check?('?') || check?(':')) && !blankz?(1) &&
         !(flow && flow_indicator?(1)))
        return fetch_plain_scalar
      end

      # If we don't determine the token type so far, it is an error.
      scanner_error("while scanning for the next token", mark,
        "found character that cannot start any token")
    end

    # ------------------------------------------------------------------
    # Potential simple keys.
    # ------------------------------------------------------------------

    # Is it a document indicator (`---` or `...` followed by white space)?
    # Only meaningful in the first column; needs 4 cached characters.
    private def document_indicator? : Bool
      ((check?('-', 0) && check?('-', 1) && check?('-', 2)) ||
        (check?('.', 0) && check?('.', 1) && check?('.', 2))) && blankz?(3)
    end

    # Is it one of the flow indicators ',', '[', ']', '{' and '}'?
    @[AlwaysInline]
    private def flow_indicator?(offset : Int32 = 0) : Bool
      c = octet(offset)
      c == 0x2C_u8 || c == 0x5B_u8 || c == 0x5D_u8 || c == 0x7B_u8 || c == 0x7D_u8
    end

    # Can the potential simple key of the given flow level no longer be a
    # simple key?
    #
    # An implicit key is limited to a single line and to 1024 characters,
    # except in a flow mapping (YAML 1.2; the C library applies the limits
    # there too).
    @[AlwaysInline]
    private def simple_key_stale?(simple_key : SimpleKey, level : Int32) : Bool
      return false if @flow_mappings.unsafe_fetch(level)
      simple_key.mark.line < @mark_line || simple_key.mark.index + 1024 < @mark_index
    end

    # Checks the list of potential simple keys and removes the positions
    # that cannot contain simple keys anymore.
    #
    # A key above the first live one may be stale and not yet marked: the
    # users of the top key (`fetch_value`) check it themselves.
    private def stale_simple_keys : Nil
      # Check for a potential simple key for each flow level, from the
      # lowest level that may still hold one up to the first live key.
      i = @simple_keys_low
      while i < @simple_keys.size
        simple_key = @simple_keys.unsafe_fetch(i)

        if simple_key.possible
          # The specification requires that a simple key
          #
          #  - is limited to a single line,
          #  - is shorter than 1024 characters.
          #
          break unless simple_key_stale?(simple_key, i)

          # Check if the potential simple key to be removed is required.
          if simple_key.required
            @simple_keys_low = i
            scanner_error("while scanning a simple key", simple_key.mark,
              "could not find expected ':'")
          end

          @simple_keys[i] = simple_key.copy_with(possible: false)
        end

        i += 1
      end
      @simple_keys_low = i
    end

    # Checks if a simple key may start at the current position and adds it
    # if needed.
    private def save_simple_key : Nil
      # A simple key is required at the current position if the scanner is
      # in the block context and the current column coincides with the
      # indentation level.
      required = @flow_level == 0 && @indent == @mark_column

      # If the current position may start a simple key, save it.
      if @simple_key_allowed
        simple_key = SimpleKey.new(
          possible: true,
          required: required,
          token_number: @tokens_parsed + @tokens.size,
          mark: mark,
          tabbed: @flow_level == 0 && @tab_before)

        remove_simple_key

        @simple_keys[-1] = simple_key
        @simple_keys_low = Math.min(@simple_keys_low, @simple_keys.size - 1)
      end
    end

    # Removes a potential simple key at the current flow level.
    private def remove_simple_key : Nil
      simple_key = @simple_keys.last

      if simple_key.possible
        # If the key is required, it is an error.
        if simple_key.required
          scanner_error("while scanning a simple key", simple_key.mark,
            "could not find expected ':'")
        end

        # Remove the key from the stack.
        @simple_keys[-1] = simple_key.copy_with(possible: false)
      end
    end

    # Increases the flow level and resizes the simple key list.
    private def increase_flow_level(mapping : Bool) : Nil
      # Reset the simple key on the next level.
      @simple_keys.push(SimpleKey.new)
      @flow_mappings.push(mapping)

      # Increase the flow level.
      @flow_level += 1
    end

    # Decreases the flow level.
    private def decrease_flow_level : Nil
      if @flow_level != 0
        @flow_level -= 1
        @simple_keys.pop
        @flow_mappings.pop
        @simple_keys_low = Math.min(@simple_keys_low, @simple_keys.size)
      end
    end

    # ------------------------------------------------------------------
    # Indentation treatment.
    # ------------------------------------------------------------------

    # Pushes the current indentation level to the stack and sets the new
    # level if the current column is greater than the indentation level. In
    # this case, appends or inserts the specified token into the token queue
    # (*number* is the token number to insert at, `-1` to append).
    private def roll_indent(column : Int32, number : Int32, type : TokenType, mark : Mark) : Nil
      # In the flow context, do nothing.
      return if @flow_level != 0

      if @indent < column
        # Push the current indentation level to the stack and set the new
        # indentation level.
        @indents.push(@indent)
        @indent = column

        # Create a token and insert it into the queue.
        token = Token.new(type, mark, mark)

        if number == -1
          @tokens.push(token)
        else
          @tokens.insert(number - @tokens_parsed, token)
        end
      end
    end

    # Pops indentation levels from the indents stack until the current level
    # becomes less or equal to the column. For each indentation level,
    # appends the BLOCK-END token.
    private def unroll_indent(column : Int32) : Nil
      # In the flow context, do nothing.
      return if @flow_level != 0

      # Loop through the indentation levels in the stack.
      while @indent > column
        # Create a token and append it to the queue.
        here = mark
        @tokens.push(Token.new(TokenType::BlockEnd, here, here))

        # Pop the indentation level.
        @indent = @indents.pop
      end
    end

    # ------------------------------------------------------------------
    # Token fetchers.
    # ------------------------------------------------------------------

    # Initializes the scanner and produces the STREAM-START token.
    private def fetch_stream_start : Nil
      # Set the initial indentation.
      @indent = -1

      # Initialize the simple key stack.
      @simple_keys.push(SimpleKey.new)
      @flow_mappings.push(false)

      # A simple key is allowed at the beginning of the stream.
      @simple_key_allowed = true

      # We have started.
      @stream_start_produced = true

      # Create the STREAM-START token and append it to the queue.
      here = mark
      @tokens.push(Token.new(TokenType::StreamStart, here, here, encoding: @encoding))
    end

    # Produces the STREAM-END token and shuts down the scanner.
    private def fetch_stream_end : Nil
      # Force new line.
      if @mark_column != 0
        @mark_column = 0
        @mark_line += 1
      end

      # Reset the indentation level.
      unroll_indent(-1)

      # Reset simple keys. No key of any flow level can be completed anymore
      # (the keys of the flow mappings never get stale by themselves).
      remove_simple_key
      @simple_keys.each_with_index do |simple_key, i|
        next unless simple_key.possible
        if simple_key.required
          scanner_error("while scanning a simple key", simple_key.mark,
            "could not find expected ':'")
        end
        @simple_keys[i] = simple_key.copy_with(possible: false)
      end
      @simple_keys_low = @simple_keys.size

      @simple_key_allowed = false

      # Create the STREAM-END token and append it to the queue.
      here = mark
      @tokens.push(Token.new(TokenType::StreamEnd, here, here))
    end

    # Produces a VERSION-DIRECTIVE or TAG-DIRECTIVE token.
    private def fetch_directive : Nil
      # Reset the indentation level.
      unroll_indent(-1)

      # Reset simple keys.
      remove_simple_key

      @simple_key_allowed = false

      # Create the YAML-DIRECTIVE or TAG-DIRECTIVE token and append it to
      # the queue.
      if token = scan_directive
        @tokens.push(token)
      end
    end

    # Produces the DOCUMENT-START or DOCUMENT-END token.
    private def fetch_document_indicator(type : TokenType) : Nil
      # Reset the indentation level.
      unroll_indent(-1)

      # Reset simple keys.
      remove_simple_key

      @simple_key_allowed = false

      # Consume the token.
      start_mark = mark

      skip_char
      skip_char
      skip_char

      end_mark = mark

      # Only a comment may follow the document end indicator on its line.
      # (Not checked by the C library.)
      if type.document_end?
        cache(1)
        blanks = false
        while blank?
          skip_char
          cache(1)
          blanks = true
        end
        unless breakz? || (blanks && check?('#'))
          scanner_error("while scanning a document end indicator", start_mark,
            "did not find expected comment or line break")
        end
        @space_before = blanks
      end

      # Create the DOCUMENT-START or DOCUMENT-END token and append it to
      # the queue.
      @tokens.push(Token.new(type, start_mark, end_mark))
    end

    # Produces the FLOW-SEQUENCE-START or FLOW-MAPPING-START token.
    private def fetch_flow_collection_start(type : TokenType) : Nil
      # The indicators '[' and '{' may start a simple key.
      save_simple_key

      # Increase the flow level.
      increase_flow_level(type.flow_mapping_start?)

      # A simple key may follow the indicators '[' and '{'.
      @simple_key_allowed = true

      # Consume the token.
      start_mark = mark
      skip_char
      end_mark = mark

      # Create the FLOW-SEQUENCE-START of FLOW-MAPPING-START token and
      # append it to the queue.
      @tokens.push(Token.new(type, start_mark, end_mark))
    end

    # Produces the FLOW-SEQUENCE-END or FLOW-MAPPING-END token.
    private def fetch_flow_collection_end(type : TokenType) : Nil
      # Reset any potential simple key on the current flow level.
      remove_simple_key

      # Decrease the flow level.
      decrease_flow_level

      # No simple keys after the indicators ']' and '}'.
      @simple_key_allowed = false

      # Consume the token.
      start_mark = mark
      skip_char
      end_mark = mark

      # Create the FLOW-SEQUENCE-END of FLOW-MAPPING-END token and append
      # it to the queue.
      @tokens.push(Token.new(type, start_mark, end_mark))
      @after_json_node = true
    end

    # Produces the FLOW-ENTRY token.
    private def fetch_flow_entry : Nil
      # Reset any potential simple keys on the current flow level.
      remove_simple_key

      # Simple keys are allowed after ','.
      @simple_key_allowed = true

      # Consume the token.
      start_mark = mark
      skip_char
      end_mark = mark

      # Create the FLOW-ENTRY token and append it to the queue.
      @tokens.push(Token.new(TokenType::FlowEntry, start_mark, end_mark))
    end

    # Produces the BLOCK-ENTRY token.
    private def fetch_block_entry : Nil
      # Check if the scanner is in the block context.
      if @flow_level == 0
        # Check if we are allowed to start a new entry.
        unless @simple_key_allowed
          scanner_error(nil, mark, "block sequence entries are not allowed in this context")
        end
        scanner_error(nil, mark, "found a tab character that violates indentation") if @tab_before

        # Add the BLOCK-SEQUENCE-START token if needed.
        roll_indent(@mark_column, -1, TokenType::BlockSequenceStart, mark)
      else
        # It is an error for the '-' indicator to occur in the flow context,
        # but we let the Parser detect and report about it because the Parser
        # is able to point to the context.
      end

      # Reset any potential simple keys on the current flow level.
      remove_simple_key

      # Simple keys are allowed after '-'.
      @simple_key_allowed = true

      # Consume the token.
      start_mark = mark
      skip_char
      end_mark = mark

      # Create the BLOCK-ENTRY token and append it to the queue.
      @tokens.push(Token.new(TokenType::BlockEntry, start_mark, end_mark))
    end

    # Produces the KEY token.
    private def fetch_key : Nil
      # In the block context, additional checks are required.
      if @flow_level == 0
        # Check if we are allowed to start a new key (not necessary simple).
        unless @simple_key_allowed
          scanner_error(nil, mark, "mapping keys are not allowed in this context")
        end
        scanner_error(nil, mark, "found a tab character that violates indentation") if @tab_before

        # Add the BLOCK-MAPPING-START token if needed.
        roll_indent(@mark_column, -1, TokenType::BlockMappingStart, mark)
      end

      # Reset any potential simple keys on the current flow level.
      remove_simple_key

      # Simple keys are allowed after '?' in the block context.
      @simple_key_allowed = @flow_level == 0

      # Consume the token.
      start_mark = mark
      skip_char
      end_mark = mark

      # Create the KEY token and append it to the queue.
      @tokens.push(Token.new(TokenType::Key, start_mark, end_mark))
    end

    # Produces the VALUE token.
    private def fetch_value : Nil
      simple_key = @simple_keys.last

      # Have we found a simple key?
      if simple_key.possible && !simple_key_stale?(simple_key, @simple_keys.size - 1)
        if simple_key.tabbed
          scanner_error(nil, simple_key.mark, "found a tab character that violates indentation")
        end

        # Create the KEY token and insert it into the queue.
        token = Token.new(TokenType::Key, simple_key.mark, simple_key.mark)
        @tokens.insert(simple_key.token_number - @tokens_parsed, token)

        # In the block context, we may need to add the BLOCK-MAPPING-START
        # token.
        roll_indent(simple_key.mark.column, simple_key.token_number,
          TokenType::BlockMappingStart, simple_key.mark)

        # Remove the simple key.
        @simple_keys[-1] = simple_key.copy_with(possible: false)

        # A simple key cannot follow another simple key.
        @simple_key_allowed = false
      else
        # The ':' indicator follows a complex key.

        # In the block context, extra checks are required.
        if @flow_level == 0
          # Check if we are allowed to start a complex value.
          unless @simple_key_allowed
            scanner_error(nil, mark, "mapping values are not allowed in this context")
          end
          scanner_error(nil, mark, "found a tab character that violates indentation") if @tab_before

          # Add the BLOCK-MAPPING-START token if needed.
          roll_indent(@mark_column, -1, TokenType::BlockMappingStart, mark)
        end

        # Simple keys after ':' are allowed in the block context.
        @simple_key_allowed = @flow_level == 0
      end

      # Consume the token.
      start_mark = mark
      skip_char
      end_mark = mark

      # Create the VALUE token and append it to the queue.
      @tokens.push(Token.new(TokenType::Value, start_mark, end_mark))
    end

    # Produces the ALIAS or ANCHOR token.
    private def fetch_anchor(type : TokenType) : Nil
      # An anchor or an alias could be a simple key.
      save_simple_key

      # A simple key cannot follow an anchor or an alias.
      @simple_key_allowed = false

      # Create the ALIAS or ANCHOR token and append it to the queue.
      @tokens.push(scan_anchor(type))
    end

    # Produces the TAG token.
    private def fetch_tag : Nil
      # A tag could be a simple key.
      save_simple_key

      # A simple key cannot follow a tag.
      @simple_key_allowed = false

      # Create the TAG token and append it to the queue.
      @tokens.push(scan_tag)
    end

    # Produces the SCALAR(...,literal) or SCALAR(...,folded) tokens.
    private def fetch_block_scalar(literal : Bool) : Nil
      # Remove any potential simple keys.
      remove_simple_key

      # A simple key may follow a block scalar.
      @simple_key_allowed = true

      # Create the SCALAR token and append it to the queue.
      @tokens.push(scan_block_scalar(literal))
    end

    # Produces the SCALAR(...,single-quoted) or SCALAR(...,double-quoted)
    # tokens.
    private def fetch_flow_scalar(single : Bool) : Nil
      # A plain scalar could be a simple key.
      save_simple_key

      # A simple key cannot follow a flow scalar.
      @simple_key_allowed = false

      # Create the SCALAR token and append it to the queue.
      @tokens.push(scan_flow_scalar(single))
      @after_json_node = true
    end

    # Produces the SCALAR(...,plain) token.
    private def fetch_plain_scalar : Nil
      # A plain scalar could be a simple key.
      save_simple_key

      # A simple key cannot follow a flow scalar.
      @simple_key_allowed = false

      # Create the SCALAR token and append it to the queue.
      @tokens.push(scan_plain_scalar)
    end

    # ------------------------------------------------------------------
    # Token scanners.
    # ------------------------------------------------------------------

    # Eats whitespaces and comments until the next token is found.
    private def scan_to_next_token : Nil
      # A comment must be separated from what precedes it.
      separated = @space_before || @mark_column == 0
      @space_before = false

      # (A plain scalar may have consumed the white space of the line.)
      tab_before = @tab_carry
      tab_column = @tab_carry ? @tab_carry_column : -1
      @tab_carry = false
      line_start = @mark_column == 0

      # Until the next token is not found.
      loop do
        # Allow the BOM mark to start a line.
        cache(1)

        skip_char if @mark_column == 0 && bom?

        # Eat whitespaces.
        #
        # Tabs are allowed:
        #
        #  - in the flow context;
        #  - in the block context, but not at the beginning of the line or
        #  after '-', '?', or ':' (complex value).
        cache(1)

        # (YAML 1.2 allows tabs wherever white space separates tokens. What
        # they cannot do is indent a block collection: see `@tab_before`.)
        while blank?
          if tab?
            tab_before = true if @flow_level == 0 && @simple_key_allowed
            tab_column = @mark_column if line_start && tab_column < 0
          end
          skip_char
          cache(1)
          separated = true
        end

        # Eat a comment until a line break. (A '#' that does not follow white
        # space is left alone: it cannot start a token.)
        if separated && check?('#')
          until breakz?
            skip_char
            cache(1)
          end
        end

        # If it is a line break, eat it.
        if break?
          cache(2)
          skip_line
          separated = true
          tab_before = false
          tab_column = -1
          line_start = true

          # In the block context, a new line may start a simple key.
          @simple_key_allowed = true if @flow_level == 0
        else
          # We have found a token.
          break
        end
      end

      @tab_before = tab_before
      @tab_column = tab_column
    end

    # Scans a YAML-DIRECTIVE or TAG-DIRECTIVE token.
    #
    # Scope:
    #      %YAML    1.1    # a comment \n
    #      ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
    #      %TAG    !yaml!  tag:yaml.org,2002:  \n
    #      ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
    #
    # Returns `nil` for a reserved directive (any name but `YAML` and `TAG`),
    # which is ignored as the specification requires. (The C library reports
    # an error.)
    private def scan_directive : Token?
      # Eat '%'.
      start_mark = mark

      skip_char

      # Scan the directive name.
      name = scan_directive_name(start_mark)

      if name == "YAML"
        # Scan the VERSION directive value.
        major, minor = scan_version_directive_value(start_mark)

        # Create a VERSION-DIRECTIVE token.
        token = Token.new(TokenType::VersionDirective, start_mark, mark, major: major, minor: minor)
      elsif name == "TAG"
        # Scan the TAG directive value.
        handle, prefix = scan_tag_directive_value(start_mark)

        # Create a TAG-DIRECTIVE token.
        token = Token.new(TokenType::TagDirective, start_mark, mark, handle: handle, prefix: prefix)
      else
        # A reserved directive: skip its parameters.
        token = nil
        cache(1)
        loop do
          blanks = false
          while blank?
            skip_char
            cache(1)
            blanks = true
          end
          break if breakz? || (blanks && check?('#'))
          skip_char
          cache(1)
        end
      end

      # Eat the rest of the line including any comments.
      cache(1)

      blanks = token.nil?
      while blank?
        skip_char
        cache(1)
        blanks = true
      end

      if blanks && check?('#')
        until breakz?
          skip_char
          cache(1)
        end
      end

      # Check if we are at the end of the line.
      unless breakz?
        scanner_error("while scanning a directive", start_mark,
          "did not find expected comment or line break")
      end

      # Eat a line break.
      if break?
        cache(2)
        skip_line
      end

      token
    end

    # Scans the directive name.
    #
    # Scope:
    #      %YAML   1.1     # a comment \n
    #       ^^^^
    #      %TAG    !yaml!  tag:yaml.org,2002:  \n
    #       ^^^
    private def scan_directive_name(start_mark : Mark) : String
      string = @scan_string
      string.clear

      # Consume the directive name.
      cache(1)

      # (Any non-space character; the C library only accepts alphanumerical
      # ones.)
      until blankz?
        read_char(string)
        cache(1)
      end

      # Check if the name is empty.
      if string.bytesize == 0
        scanner_error("while scanning a directive", start_mark,
          "could not find expected directive name")
      end

      String.new(string.to_slice)
    end

    # Scans the value of VERSION-DIRECTIVE.
    #
    # Scope:
    #      %YAML   1.1     # a comment \n
    #           ^^^^^^
    private def scan_version_directive_value(start_mark : Mark) : {Int32, Int32}
      # Eat whitespaces.
      cache(1)

      while blank?
        skip_char
        cache(1)
      end

      # Consume the major version number.
      major = scan_version_directive_number(start_mark)

      # Eat '.'.
      unless check?('.')
        scanner_error("while scanning a %YAML directive", start_mark,
          "did not find expected digit or '.' character")
      end

      skip_char

      # Consume the minor version number.
      minor = scan_version_directive_number(start_mark)

      {major, minor}
    end

    # Scans the version number of VERSION-DIRECTIVE.
    #
    # Scope:
    #      %YAML   1.1     # a comment \n
    #              ^
    #      %YAML   1.1     # a comment \n
    #                ^
    private def scan_version_directive_number(start_mark : Mark) : Int32
      value = 0
      length = 0

      # Repeat while the next character is digit.
      cache(1)

      while digit?
        # Check if the number is too long.
        length += 1
        if length > MAX_NUMBER_LENGTH
          scanner_error("while scanning a %YAML directive", start_mark,
            "found extremely long version number")
        end

        value = value * 10 + as_digit

        skip_char

        cache(1)
      end

      # Check if the number was present.
      if length == 0
        scanner_error("while scanning a %YAML directive", start_mark,
          "did not find expected version number")
      end

      value
    end

    # Scans the value of a TAG-DIRECTIVE token.
    #
    # Scope:
    #      %TAG    !yaml!  tag:yaml.org,2002:  \n
    #          ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
    private def scan_tag_directive_value(start_mark : Mark) : {String, String}
      # Eat whitespaces.
      cache(1)

      while blank?
        skip_char
        cache(1)
      end

      # Scan a handle.
      handle = scan_tag_handle(true, start_mark)

      # Expect a whitespace.
      cache(1)

      unless blank?
        scanner_error("while scanning a %TAG directive", start_mark,
          "did not find expected whitespace")
      end

      # Eat whitespaces.
      while blank?
        skip_char
        cache(1)
      end

      # Scan a prefix.
      prefix = scan_tag_uri(true, true, nil, start_mark)

      # Expect a whitespace or line break.
      cache(1)

      unless blankz?
        scanner_error("while scanning a %TAG directive", start_mark,
          "did not find expected whitespace or line break")
      end

      {handle, prefix}
    end

    # Scans an ANCHOR or ALIAS token.
    private def scan_anchor(type : TokenType) : Token
      length = 0
      string = @scan_string
      string.clear

      # Eat the indicator character.
      start_mark = mark

      skip_char

      # Consume the value.
      cache(1)

      # An anchor name is made of any characters but white space and the
      # flow indicators (YAML 1.2; the C library only accepts alphanumerical
      # characters). Note that it includes ':': `*a: b` is the alias `a:`.
      until blankz? || flow_indicator?
        read_char(string)
        cache(1)
        length += 1
      end

      end_mark = mark

      # Check if length of the anchor is greater than 0.
      if length == 0
        scanner_error(type.anchor? ? "while scanning an anchor" : "while scanning an alias",
          start_mark, "did not find expected alphabetic or numeric character")
      end

      # Create a token.
      Token.new(type, start_mark, end_mark, value: String.new(string.to_slice))
    end

    # Scans a TAG token.
    private def scan_tag : Token
      start_mark = mark

      # Check if the tag is in the canonical form.
      cache(2)

      if check?('<', 1)
        # Set the handle to ''.
        handle = ""

        # Eat '!<'.
        skip_char
        skip_char

        # Consume the tag value.
        suffix = scan_tag_uri(true, false, nil, start_mark)

        # Check for '>' and eat it.
        unless check?('>')
          scanner_error("while scanning a tag", start_mark, "did not find the expected '>'")
        end

        skip_char
      else
        # The tag has either the '!suffix' or the '!handle!suffix' form.

        # First, try to scan a handle.
        handle = scan_tag_handle(false, start_mark)

        # Check if it is, indeed, handle.
        if handle.bytesize > 1 && handle.to_unsafe[0] == 0x21_u8 &&
           handle.to_unsafe[handle.bytesize - 1] == 0x21_u8
          # Scan the suffix now.
          suffix = scan_tag_uri(false, false, nil, start_mark)
        else
          # It wasn't a handle after all. Scan the rest of the tag.
          suffix = scan_tag_uri(false, false, handle, start_mark)

          # Set the handle to '!'.
          handle = "!"

          # A special case: the '!' tag. Set the handle to '' and the
          # suffix to '!'.
          if suffix.empty?
            handle, suffix = suffix, handle
          end
        end
      end

      # Check the character which ends the tag.
      cache(1)

      unless blankz?
        if @flow_level == 0 || !check?(',')
          scanner_error("while scanning a tag", start_mark,
            "did not find expected whitespace or line break")
        end
      end

      end_mark = mark

      # Create a token.
      Token.new(TokenType::Tag, start_mark, end_mark, handle: handle, suffix: suffix)
    end

    # Scans a tag handle.
    private def scan_tag_handle(directive : Bool, start_mark : Mark) : String
      string = @scan_string
      string.clear

      # Check the initial '!' character.
      cache(1)

      unless check?('!')
        scanner_error(directive ? "while scanning a tag directive" : "while scanning a tag",
          start_mark, "did not find expected '!'")
      end

      # Copy the '!' character.
      read_char(string)

      # Copy all subsequent alphabetical and numerical characters.
      cache(1)

      while alpha?
        read_char(string)
        cache(1)
      end

      # Check if the trailing character is '!' and copy it.
      if check?('!')
        read_char(string)
      else
        # It's either the '!' tag or not really a tag handle. If it's a %TAG
        # directive, it's an error. If it's a tag token, it must be a part
        # of URI.
        if directive && string.bytesize != 1
          scanner_error("while parsing a tag directive", start_mark, "did not find expected '!'")
        end
      end

      String.new(string.to_slice)
    end

    # Scans a tag URI (a tag suffix or a tag directive prefix).
    private def scan_tag_uri(uri_char : Bool, directive : Bool, head : String?, start_mark : Mark) : String
      length = head ? head.bytesize : 0
      string = @scan_string
      string.clear

      # Copy the head if needed.
      #
      # Note that we don't copy the leading '!' character.
      if head && length > 1
        string.write(head.to_slice[1, length - 1])
      end

      # Scan the tag.
      cache(1)

      # The set of characters that may appear in URI is as follows:
      #
      #      '0'-'9', 'A'-'Z', 'a'-'z', '_', '-', ';', '/', '?', ':', '@', '&',
      #      '=', '+', '$', '.', '!', '~', '*', '\'', '(', ')', '%'.
      #
      # If we are inside a verbatim tag <...> (parameter uri_char is true)
      # then also the following flow indicators are allowed:
      #      ',', '[', ']'
      while alpha? || check?(';') || check?('/') || check?('?') ||
            check?(':') || check?('@') || check?('&') || check?('=') ||
            check?('+') || check?('$') || check?('.') || check?('%') ||
            check?('!') || check?('~') || check?('*') || check?('\'') ||
            check?('(') || check?(')') ||
            (uri_char && (check?(',') || check?('[') || check?(']')))
        # Check if it is a URI-escape sequence.
        if check?('%')
          scan_uri_escapes(directive, start_mark, string)
        else
          read_char(string)
        end

        length += 1
        cache(1)
      end

      # Check if the tag is non-empty.
      if length == 0
        scanner_error(directive ? "while parsing a %TAG directive" : "while parsing a tag",
          start_mark, "did not find expected tag URI")
      end

      c_string(string)
    end

    # Decodes an URI-escape sequence corresponding to a single UTF-8
    # character.
    private def scan_uri_escapes(directive : Bool, start_mark : Mark, string : IO::Memory) : Nil
      width = 0
      length = 0
      code_point = 0_u32
      context = directive ? "while parsing a %TAG directive" : "while parsing a tag"

      # Decode the required number of characters.
      loop do
        # Check for a URI-escaped octet.
        cache(3)

        unless check?('%') && hex?(1) && hex?(2)
          scanner_error(context, start_mark, "did not find URI escaped octet")
        end

        # Get the octet.
        value = ((as_hex(1) << 4) + as_hex(2)).to_u8!

        # If it is the leading octet, determine the length of the UTF-8
        # sequence.
        if width == 0
          width = if value & 0x80 == 0x00
                    1
                  elsif value & 0xE0 == 0xC0
                    2
                  elsif value & 0xF0 == 0xE0
                    3
                  elsif value & 0xF8 == 0xF0
                    4
                  else
                    0
                  end
          if width == 0
            scanner_error(context, start_mark, "found an incorrect leading UTF-8 octet")
          end
          length = width
          code_point = case width
                       when 1 then (value & 0x7F).to_u32
                       when 2 then (value & 0x1F).to_u32
                       when 3 then (value & 0x0F).to_u32
                       else        (value & 0x07).to_u32
                       end
        else
          # Check if the trailing octet is correct.
          if value & 0xC0 != 0x80
            scanner_error(context, start_mark, "found an incorrect trailing UTF-8 octet")
          end
          code_point = (code_point << 6) | (value & 0x3F)
        end

        # Copy the octet and move the pointers.
        string.write_byte(value)
        skip_char
        skip_char
        skip_char

        width -= 1
        break if width == 0
      end

      # Check the decoded character, as the reader does for the raw input.
      # (The C library does not, and lets invalid UTF-8 into the tag.)
      unless length == 1 ||
             (length == 2 && code_point >= 0x80) ||
             (length == 3 && code_point >= 0x800) ||
             (length == 4 && code_point >= 0x10000)
        scanner_error(context, start_mark, "found an invalid length of a UTF-8 sequence")
      end
      if 0xD800 <= code_point <= 0xDFFF || code_point > 0x10FFFF
        scanner_error(context, start_mark, "found an invalid Unicode character")
      end
    end

    # Scans a block scalar.
    private def scan_block_scalar(literal : Bool) : Token
      string = @scan_string
      leading_break = @scan_leading_break
      trailing_breaks = @scan_trailing_breaks
      string.clear
      leading_break.clear
      trailing_breaks.clear

      chomping = 0
      increment = 0
      indent = 0
      leading_blank = false
      trailing_blank = false
      @block_scalar_eof_line = false

      # Eat the indicator '|' or '>'.
      start_mark = mark

      skip_char

      # Scan the additional block scalar indicators.
      cache(1)

      # Check for a chomping indicator.
      if check?('+') || check?('-')
        # Set the chomping method and eat the indicator.
        chomping = check?('+') ? +1 : -1

        skip_char

        # Check for an indentation indicator.
        cache(1)

        if digit?
          # Check that the indentation is greater than 0.
          if check?('0')
            scanner_error("while scanning a block scalar", start_mark,
              "found an indentation indicator equal to 0")
          end

          # Get the indentation level and eat the indicator.
          increment = as_digit

          skip_char
        end
      elsif digit?
        # Do the same as above, but in the opposite order.
        if check?('0')
          scanner_error("while scanning a block scalar", start_mark,
            "found an indentation indicator equal to 0")
        end

        increment = as_digit

        skip_char

        cache(1)

        if check?('+') || check?('-')
          chomping = check?('+') ? +1 : -1

          skip_char
        end
      end

      # Eat whitespaces and comments to the end of the line.
      cache(1)

      blanks = false
      while blank?
        skip_char
        cache(1)
        blanks = true
      end

      if blanks && check?('#')
        until breakz?
          skip_char
          cache(1)
        end
      end

      # Check if we are at the end of the line.
      unless breakz?
        scanner_error("while scanning a block scalar", start_mark,
          "did not find expected comment or line break")
      end

      # Eat a line break.
      if break?
        cache(2)
        skip_line
      end

      # Set the indentation level if it was specified.
      if increment != 0
        indent = @indent >= 0 ? @indent + increment : increment
      end

      # Scan the leading line breaks and determine the indentation level if
      # needed.
      indent, end_mark = scan_block_scalar_breaks(indent, increment == 0, trailing_breaks, start_mark)

      # Scan the block scalar content.
      cache(4)

      # (A top level block scalar may be indented by zero spaces; a document
      # indicator ends it then.)
      while @mark_column == indent && !z? && !(indent == 0 && document_indicator?)
        # We are at the beginning of a non-empty line.

        # Is it a trailing whitespace?
        trailing_blank = blank?

        # Check if we need to fold the leading line break.
        if !literal && first_octet(leading_break) == 0x0A_u8 && !leading_blank && !trailing_blank
          # Do we need to join the lines by space?
          if first_octet(trailing_breaks) == 0_u8
            string.write_byte(0x20_u8)
          end

          leading_break.clear
        else
          string.write(leading_break.to_slice)
          leading_break.clear
        end

        # Append the remaining line breaks.
        string.write(trailing_breaks.to_slice)
        trailing_breaks.clear

        # Is it a leading whitespace?
        leading_blank = blank?

        # Consume the current line.
        until breakz?
          read_char(string)
          cache(1)
        end

        # Consume the line break. The end of the stream ends the line too.
        # (The C library gives no line break to a last line that lacks one.)
        cache(2)

        if z?
          leading_break.write_byte(0x0A_u8)
          @block_scalar_eof_line = true
        else
          read_line(leading_break)
        end

        # Eat the following indentation spaces and line breaks.
        indent, end_mark = scan_block_scalar_breaks(indent, false, trailing_breaks, start_mark)
        cache(4)
      end

      # A block scalar ends at the beginning of a line (or after its
      # indentation): a comment may follow.
      @space_before = true

      # Chomp the tail.
      if chomping != -1
        string.write(leading_break.to_slice)
      end
      if chomping == 1
        string.write(trailing_breaks.to_slice)
      end

      # Create a token.
      Token.new(TokenType::Scalar, start_mark, end_mark,
        value: String.new(string.to_slice),
        style: literal ? ScalarStyle::Literal : ScalarStyle::Folded)
    end

    # Scans indentation spaces and line breaks for a block scalar.
    # Determines the indentation level if needed. Returns the indentation
    # level and the end mark.
    #
    # *detect* tells that the indentation level is not known yet. It is then
    # the indentation of the first non-empty line, which may be zero for a
    # top level scalar (the C library requires at least one space).
    private def scan_block_scalar_breaks(indent : Int32, detect : Bool, breaks : IO::Memory, start_mark : Mark) : {Int32, Mark}
      max_indent = 0

      end_mark = mark

      # Eat the indentation spaces and line breaks.
      loop do
        # Eat the indentation spaces.
        cache(1)

        spaces = false
        while (detect || @mark_column < indent) && space?
          skip_char
          cache(1)
          spaces = true
        end

        # In the leading empty lines, none may have more spaces than the
        # first non-empty line. (Not checked by the C library.)
        if detect && !breakz? && @mark_column < max_indent && @mark_column > @indent
          scanner_error("while scanning a block scalar", start_mark,
            "found a leading empty line with more spaces than the first non-empty line")
        end

        max_indent = @mark_column if @mark_column > max_indent

        # Check for a tab character messing the indentation.
        if !detect && @mark_column < indent && tab?
          scanner_error("while scanning a block scalar", start_mark,
            "found a tab character where an indentation space is expected")
        end

        # A last line made of spaces only, without a line break, is an
        # empty line. (The C library drops it.)
        if z? && spaces && !@block_scalar_eof_line
          @block_scalar_eof_line = true
          breaks.write_byte(0x0A_u8)
          end_mark = mark
        end

        # Have we found a non-empty line?
        break unless break?

        # Consume the line break.
        cache(2)
        read_line(breaks)
        end_mark = mark
      end

      # Determine the indentation level if needed.
      if detect
        indent = max_indent
        indent = @indent + 1 if indent < @indent + 1

        # A tab cannot stand for the indentation of the first line.
        if @mark_column < indent && tab?
          scanner_error("while scanning a block scalar", start_mark,
            "found a tab character where an indentation space is expected")
        end
      end

      {indent, end_mark}
    end

    # Scans a quoted scalar.
    private def scan_flow_scalar(single : Bool) : Token
      string = @scan_string
      leading_break = @scan_leading_break
      trailing_breaks = @scan_trailing_breaks
      whitespaces = @scan_whitespaces
      string.clear
      leading_break.clear
      trailing_breaks.clear
      whitespaces.clear

      quote = single ? 0x27_u8 : 0x22_u8

      # Eat the left quote.
      start_mark = mark

      skip_char

      # Consume the content of the quoted scalar.
      loop do
        # Check that there are no document indicators at the beginning of
        # the line.
        cache(4)

        if @mark_column == 0 &&
           ((check?('-', 0) && check?('-', 1) && check?('-', 2)) ||
           (check?('.', 0) && check?('.', 1) && check?('.', 2))) &&
           blankz?(3)
          scanner_error("while scanning a quoted scalar", start_mark,
            "found unexpected document indicator")
        end

        # Check for EOF.
        if z?
          scanner_error("while scanning a quoted scalar", start_mark,
            "found unexpected end of stream")
        end

        # Consume non-blank characters.
        cache(2)

        leading_blanks = false

        until blankz?
          if single && check?('\'', 0) && check?('\'', 1)
            # An escaped single quote.
            string.write_byte(0x27_u8)
            skip_char
            skip_char
          elsif octet == quote
            # The right quote.
            break
          elsif !single && check?('\\') && break?(1)
            # An escaped line break.
            cache(3)
            skip_char
            skip_line
            leading_blanks = true
            break
          elsif !single && check?('\\')
            # An escape sequence.
            code_length = 0

            # Check the escape character.
            case octet(1).unsafe_chr
            when '0'
              string.write_byte(0x00_u8)
            when 'a'
              string.write_byte(0x07_u8)
            when 'b'
              string.write_byte(0x08_u8)
            when 't', '\t'
              string.write_byte(0x09_u8)
            when 'n'
              string.write_byte(0x0A_u8)
            when 'v'
              string.write_byte(0x0B_u8)
            when 'f'
              string.write_byte(0x0C_u8)
            when 'r'
              string.write_byte(0x0D_u8)
            when 'e'
              string.write_byte(0x1B_u8)
            when ' '
              string.write_byte(0x20_u8)
            when '"'
              string.write_byte(0x22_u8)
            when '/'
              string.write_byte(0x2F_u8)
            when '\\'
              string.write_byte(0x5C_u8)
            when 'N' # NEL (#x85)
              string.write_byte(0xC2_u8)
              string.write_byte(0x85_u8)
            when '_' # #xA0
              string.write_byte(0xC2_u8)
              string.write_byte(0xA0_u8)
            when 'L' # LS (#x2028)
              string.write_byte(0xE2_u8)
              string.write_byte(0x80_u8)
              string.write_byte(0xA8_u8)
            when 'P' # PS (#x2029)
              string.write_byte(0xE2_u8)
              string.write_byte(0x80_u8)
              string.write_byte(0xA9_u8)
            when 'x'
              code_length = 2
            when 'u'
              code_length = 4
            when 'U'
              code_length = 8
            else
              scanner_error("while parsing a quoted scalar", start_mark,
                "found unknown escape character")
            end

            skip_char
            skip_char

            # Consume an arbitrary escape code.
            if code_length != 0
              value = 0_u32

              # Scan the character value.
              cache(code_length)

              code_length.times do |k|
                unless hex?(k)
                  scanner_error("while parsing a quoted scalar", start_mark,
                    "did not find expected hexdecimal number")
                end
                value = (value << 4) &+ as_hex(k).to_u32
              end

              # Check the value and write the character.
              if (0xD800 <= value <= 0xDFFF) || value > 0x10FFFF
                scanner_error("while parsing a quoted scalar", start_mark,
                  "found invalid Unicode character escape code")
              end

              write_code_point(string, value)

              # Advance the pointer.
              code_length.times { skip_char }
            end
          else
            # It is a non-escaped non-blank character.
            read_char(string)
          end

          cache(2)
        end

        # Check if we are at the end of the scalar.
        cache(1)
        break if octet == quote

        # Consume blank characters.
        cache(1)

        tab_column = -1

        while blank? || break?
          if blank?
            # Consume a space or a tab character.
            if leading_blanks
              tab_column = @mark_column if tab_column < 0 && tab?
              skip_char
            else
              read_char(whitespaces)
            end
          else
            cache(2)

            # Check if it is a first line break.
            if leading_blanks
              read_line(trailing_breaks)
            else
              whitespaces.clear
              read_line(leading_break)
              leading_blanks = true
            end
            tab_column = -1
          end
          cache(1)
        end

        # The continuation lines must be indented (with spaces) more than the
        # enclosing block collection. (Not checked by the C library.)
        if leading_blanks && (tab_column >= 0 ? tab_column : @mark_column) <= @indent && !z?
          scanner_error("while scanning a quoted scalar", start_mark,
            "found a line that is not indented enough")
        end

        # Join the whitespaces or fold line breaks.
        if leading_blanks
          # Do we need to fold line breaks?
          if first_octet(leading_break) == 0x0A_u8
            if first_octet(trailing_breaks) == 0_u8
              string.write_byte(0x20_u8)
            else
              string.write(trailing_breaks.to_slice)
              trailing_breaks.clear
            end
            leading_break.clear
          else
            string.write(leading_break.to_slice)
            string.write(trailing_breaks.to_slice)
            leading_break.clear
            trailing_breaks.clear
          end
        else
          string.write(whitespaces.to_slice)
          whitespaces.clear
        end
      end

      # Eat the right quote.
      skip_char

      end_mark = mark

      # Create a token.
      Token.new(TokenType::Scalar, start_mark, end_mark,
        value: String.new(string.to_slice),
        style: single ? ScalarStyle::SingleQuoted : ScalarStyle::DoubleQuoted)
    end

    # Scans a plain scalar.
    private def scan_plain_scalar : Token
      string = @scan_string
      leading_break = @scan_leading_break
      trailing_breaks = @scan_trailing_breaks
      whitespaces = @scan_whitespaces
      string.clear
      leading_break.clear
      trailing_breaks.clear
      whitespaces.clear

      leading_blanks = false
      indent = @indent + 1
      flow = @flow_level != 0

      start_mark = end_mark = mark

      # Consume the content of the plain scalar.
      loop do
        # Check for a document indicator.
        cache(4)

        if @mark_column == 0 &&
           ((check?('-', 0) && check?('-', 1) && check?('-', 2)) ||
           (check?('.', 0) && check?('.', 1) && check?('.', 2))) &&
           blankz?(3)
          break
        end

        # Check for a comment.
        break if check?('#')

        # Consume non-blank characters.
        until blankz?
          # Check for indicators that may end a plain scalar. In the flow
          # context a ':' followed by a flow indicator is a value indicator
          # (`{a:,}`); the C library reports an error there.
          if (check?(':') && (blankz?(1) || (flow && flow_indicator?(1)))) ||
             (flow && flow_indicator?)
            break
          end

          # Check if we need to join whitespaces and breaks.
          if leading_blanks || whitespaces.bytesize != 0
            if leading_blanks
              # Do we need to fold line breaks?
              if first_octet(leading_break) == 0x0A_u8
                if first_octet(trailing_breaks) == 0_u8
                  string.write_byte(0x20_u8)
                else
                  string.write(trailing_breaks.to_slice)
                  trailing_breaks.clear
                end
                leading_break.clear
              else
                string.write(leading_break.to_slice)
                string.write(trailing_breaks.to_slice)
                leading_break.clear
                trailing_breaks.clear
              end

              leading_blanks = false
            else
              string.write(whitespaces.to_slice)
              whitespaces.clear
            end
          end

          # Copy the character.
          read_char(string)

          end_mark = mark

          cache(2)
        end

        # Is it the end?
        break unless blank? || break?

        # Consume blank characters.
        cache(1)

        tab_column = -1

        while blank? || break?
          if blank?
            # Consume a space or a tab character. A tab does not count as
            # indentation: remember where the spaces of the line end.
            if leading_blanks
              tab_column = @mark_column if tab_column < 0 && tab?
              skip_char
            else
              read_char(whitespaces)
            end
          else
            cache(2)

            # Check if it is a first line break.
            if leading_blanks
              read_line(trailing_breaks)
            else
              whitespaces.clear
              read_line(leading_break)
              leading_blanks = true
            end
            tab_column = -1
          end
          cache(1)
        end

        # Check indentation level. (In the flow context too: the scalar ends
        # there and the next token is reported as badly indented.)
        if (tab_column >= 0 ? tab_column : @mark_column) < indent
          if tab_column >= 0
            # The next token follows a tab used as indentation.
            @tab_carry = !flow
            @tab_carry_column = tab_column
          end
          break
        end
      end

      # Note that we change the 'simple_key_allowed' flag.
      @simple_key_allowed = true if leading_blanks

      # A comment may follow the white space consumed above.
      @space_before = leading_blanks || whitespaces.bytesize != 0

      # Create a token.
      Token.new(TokenType::Scalar, start_mark, end_mark,
        value: String.new(string.to_slice), style: ScalarStyle::Plain)
    end
  end
end
