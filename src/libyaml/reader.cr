module Libyaml
  # The reader: decodes the input stream (UTF-8, UTF-16LE or UTF-16BE) into a
  # buffer of validated UTF-8 characters. A port of `reader.c`.
  class Parser
    # The size of the raw (undecoded) input buffer.
    private INPUT_RAW_BUFFER_SIZE = 16384

    # The size of the decoded buffer. It should be possible to decode the
    # whole raw buffer.
    private INPUT_BUFFER_SIZE = INPUT_RAW_BUFFER_SIZE * 3

    # The raw input buffer and its read/fill positions.
    @raw_buffer : Bytes = Bytes.new(INPUT_RAW_BUFFER_SIZE)
    @raw_pos : Int32 = 0
    @raw_last : Int32 = 0

    # The working buffer (UTF-8) and its read/fill positions. A few spare
    # bytes are kept after the nominal end so that lookahead never leaves the
    # allocation.
    @buffer : Bytes = Bytes.new(INPUT_BUFFER_SIZE + 8)
    @buffer_pos : Int32 = 0
    @buffer_last : Int32 = 0

    # The number of unread characters in the working buffer.
    @unread : Int32 = 0

    # EOF flag.
    @eof : Bool = false

    # The byte offset of the current position in the input.
    @offset : Int64 = 0_i64

    # Determines the input stream encoding by checking the BOM. If no BOM is
    # found, UTF-8 is assumed.
    private def determine_encoding : Nil
      # Ensure that we had enough bytes in the raw buffer.
      while !@eof && @raw_last - @raw_pos < 3
        update_raw_buffer
      end

      available = @raw_last - @raw_pos
      raw = @raw_buffer
      pos = @raw_pos

      if available >= 2 && raw[pos] == 0xFF_u8 && raw[pos + 1] == 0xFE_u8
        @encoding = Encoding::UTF16LE
        @raw_pos += 2
        @offset += 2
      elsif available >= 2 && raw[pos] == 0xFE_u8 && raw[pos + 1] == 0xFF_u8
        @encoding = Encoding::UTF16BE
        @raw_pos += 2
        @offset += 2
      elsif available >= 3 && raw[pos] == 0xEF_u8 && raw[pos + 1] == 0xBB_u8 && raw[pos + 2] == 0xBF_u8
        @encoding = Encoding::UTF8
        @raw_pos += 3
        @offset += 3
      else
        @encoding = Encoding::UTF8
      end
    end

    # Fills the raw buffer from the input.
    private def update_raw_buffer : Nil
      # Return if the raw buffer is full.
      return if @raw_pos == 0 && @raw_last == @raw_buffer.size

      # Return on EOF.
      return if @eof

      # Move the remaining bytes in the raw buffer to the beginning.
      if 0 < @raw_pos < @raw_last
        (@raw_buffer + @raw_pos)[0, @raw_last - @raw_pos].move_to(@raw_buffer)
      end
      @raw_last -= @raw_pos
      @raw_pos = 0

      # Read from the input to fill the buffer.
      size_read =
        begin
          @input.read(@raw_buffer + @raw_last)
        rescue IO::Error
          raise ReaderError.new("input error", @offset, -1)
        end
      @raw_last += size_read
      @eof = true if size_read == 0
    end

    # Ensures that the buffer contains at least *length* characters (unless
    # the end of the input is reached).
    #
    # *length* is supposed to be significantly less than the buffer size.
    protected def update_buffer(length : Int32) : Nil
      # If the EOF flag is set and the raw buffer is empty, do nothing.
      return if @eof && @raw_pos == @raw_last

      # Return if the buffer contains enough characters.
      return if @unread >= length

      # Determine the input encoding if it is not known yet.
      determine_encoding if @encoding.any?

      # Move the unread characters to the beginning of the buffer.
      if 0 < @buffer_pos < @buffer_last
        size = @buffer_last - @buffer_pos
        (@buffer + @buffer_pos)[0, size].move_to(@buffer)
        @buffer_pos = 0
        @buffer_last = size
      elsif @buffer_pos == @buffer_last
        @buffer_pos = 0
        @buffer_last = 0
      end

      raw = @raw_buffer
      buffer = @buffer
      utf8 = @encoding.utf8?
      low = @encoding.utf16_le? ? 0 : 1
      high = @encoding.utf16_le? ? 1 : 0
      first = true

      # Fill the buffer until it has enough characters.
      while @unread < length
        # Fill the raw buffer if necessary.
        if !first || @raw_pos == @raw_last
          update_raw_buffer
        end
        first = false

        # Decode the raw buffer.
        while @raw_pos != @raw_last
          pos = @raw_pos
          raw_unread = @raw_last - pos
          value = 0_u32
          width = 0

          if utf8
            # Decode a UTF-8 character (RFC 3629).

            # Determine the length of the UTF-8 sequence.
            octet = raw.unsafe_fetch(pos)
            width = if octet & 0x80 == 0x00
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

            # Check if the leading octet is valid.
            if width == 0
              raise ReaderError.new("invalid leading UTF-8 octet", @offset, octet.to_i32)
            end

            # Check if the raw buffer contains an incomplete character.
            if width > raw_unread
              if @eof
                raise ReaderError.new("incomplete UTF-8 octet sequence", @offset, -1)
              end
              break
            end

            # Decode the leading octet.
            value = case width
                    when 1 then (octet & 0x7F).to_u32
                    when 2 then (octet & 0x1F).to_u32
                    when 3 then (octet & 0x0F).to_u32
                    else        (octet & 0x07).to_u32
                    end

            # Check and decode the trailing octets.
            k = 1
            while k < width
              octet = raw.unsafe_fetch(pos + k)

              # Check if the octet is valid.
              if octet & 0xC0 != 0x80
                raise ReaderError.new("invalid trailing UTF-8 octet", @offset + k, octet.to_i32)
              end

              # Decode the octet.
              value = (value << 6) + (octet & 0x3F)
              k += 1
            end

            # Check the length of the sequence against the value.
            unless width == 1 ||
                   (width == 2 && value >= 0x80) ||
                   (width == 3 && value >= 0x800) ||
                   (width == 4 && value >= 0x10000)
              raise ReaderError.new("invalid length of a UTF-8 sequence", @offset, -1)
            end

            # Check the range of the value.
            if (0xD800 <= value <= 0xDFFF) || value > 0x10FFFF
              raise ReaderError.new("invalid Unicode character", @offset, value.to_i32)
            end
          else
            # Decode a UTF-16 character (RFC 2781).

            # Check for an incomplete UTF-16 character.
            if raw_unread < 2
              if @eof
                raise ReaderError.new("incomplete UTF-16 character", @offset, -1)
              end
              break
            end

            # Get the character.
            value = raw.unsafe_fetch(pos + low).to_u32 + (raw.unsafe_fetch(pos + high).to_u32 << 8)

            # Check for an unexpected low surrogate area.
            if value & 0xFC00 == 0xDC00
              raise ReaderError.new("unexpected low surrogate area", @offset, value.to_i32)
            end

            # Check for a high surrogate area.
            if value & 0xFC00 == 0xD800
              width = 4

              # Check for an incomplete surrogate pair.
              if raw_unread < 4
                if @eof
                  raise ReaderError.new("incomplete UTF-16 surrogate pair", @offset, -1)
                end
                break
              end

              # Get the next character.
              value2 = raw.unsafe_fetch(pos + low + 2).to_u32 + (raw.unsafe_fetch(pos + high + 2).to_u32 << 8)

              # Check for a low surrogate area.
              if value2 & 0xFC00 != 0xDC00
                raise ReaderError.new("expected low surrogate area", @offset + 2, value2.to_i32)
              end

              # Generate the value of the surrogate pair.
              value = 0x10000_u32 + ((value & 0x3FF) << 10) + (value2 & 0x3FF)
            else
              width = 2
            end
          end

          # Check if the character is in the allowed range:
          #      #x9 | #xA | #xD | [#x20-#x7E]               (8 bit)
          #      | #x85 | [#xA0-#xD7FF] | [#xE000-#xFFFD]    (16 bit)
          #      | [#x10000-#x10FFFF]                        (32 bit)
          unless value == 0x09 || value == 0x0A || value == 0x0D ||
                 (0x20 <= value <= 0x7E) ||
                 value == 0x85 || (0xA0 <= value <= 0xD7FF) ||
                 (0xE000 <= value <= 0xFFFD) ||
                 (0x10000 <= value <= 0x10FFFF)
            raise ReaderError.new("control characters are not allowed", @offset, value.to_i32)
          end

          # Move the raw pointers.
          @raw_pos = pos + width
          @offset += width

          # Finally put the character into the buffer.
          last = @buffer_last
          if value <= 0x7F
            buffer.unsafe_put(last, value.to_u8!)
            last += 1
          elsif value <= 0x7FF
            buffer.unsafe_put(last, (0xC0_u32 + (value >> 6)).to_u8!)
            buffer.unsafe_put(last + 1, (0x80_u32 + (value & 0x3F)).to_u8!)
            last += 2
          elsif value <= 0xFFFF
            buffer.unsafe_put(last, (0xE0_u32 + (value >> 12)).to_u8!)
            buffer.unsafe_put(last + 1, (0x80_u32 + ((value >> 6) & 0x3F)).to_u8!)
            buffer.unsafe_put(last + 2, (0x80_u32 + (value & 0x3F)).to_u8!)
            last += 3
          else
            buffer.unsafe_put(last, (0xF0_u32 + (value >> 18)).to_u8!)
            buffer.unsafe_put(last + 1, (0x80_u32 + ((value >> 12) & 0x3F)).to_u8!)
            buffer.unsafe_put(last + 2, (0x80_u32 + ((value >> 6) & 0x3F)).to_u8!)
            buffer.unsafe_put(last + 3, (0x80_u32 + (value & 0x3F)).to_u8!)
            last += 4
          end
          @buffer_last = last

          @unread += 1
        end

        # On EOF, put NUL into the buffer and return.
        if @eof
          buffer[@buffer_last] = 0_u8
          @buffer_last += 1
          @unread += 1
          return
        end
      end
    end
  end
end
