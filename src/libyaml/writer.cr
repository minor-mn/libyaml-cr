module Libyaml
  class Emitter
    # Flushes the accumulated characters to the output.
    #
    # The working buffer is UTF-8; for the UTF-16 encodings it is recoded
    # before it is written.
    def flush : Nil
      # Check if the buffer is empty.
      return if @buffer_pos == 0

      data = @buffer[0, @buffer_pos]

      # If the output encoding is UTF-8, we don't need to recode the buffer.
      if @encoding.utf8? || @encoding.any?
        write_output(data)
        @buffer_pos = 0
        return
      end

      # Recode the buffer into the raw buffer.
      low = @encoding.utf16_le? ? 0 : 1
      high = @encoding.utf16_le? ? 1 : 0

      raw = Bytes.new(data.size * 2 + 2)
      last = 0
      pointer = 0

      while pointer < data.size
        # Read the next UTF-8 character. Note that we assume that the buffer
        # contains a valid UTF-8 sequence.
        octet = data.unsafe_fetch(pointer)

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
          width = 1
          value = 0_u32
        end

        k = 1
        while k < width && pointer + k < data.size
          value = (value << 6) + (data.unsafe_fetch(pointer + k) & 0x3F)
          k += 1
        end

        pointer += width

        # Write the character.
        if value < 0x10000
          raw[last + high] = (value >> 8).to_u8!
          raw[last + low] = (value & 0xFF).to_u8!

          last += 2
        else
          # Write the character using a surrogate pair. (The C library
          # miscomputes the high octet of the low surrogate; this code is
          # unreachable there and here, since the emitter escapes every
          # character outside the BMP.)
          value &-= 0x10000
          raw[last + high] = (0xD8_u32 &+ (value >> 18)).to_u8!
          raw[last + low] = ((value >> 10) & 0xFF).to_u8!
          raw[last + high + 2] = (0xDC_u32 &+ ((value >> 8) & 0x03)).to_u8!
          raw[last + low + 2] = (value & 0xFF).to_u8!

          last += 4
        end
      end

      # Write the raw buffer.
      write_output(raw[0, last])
      @buffer_pos = 0
    end

    private def write_output(data : Bytes) : Nil
      begin
        @output.write(data)
      rescue ex : IO::Error
        raise WriterError.new("write error", cause: ex)
      end
    end
  end
end
