require "../../src/libyaml/types"
require "../../src/libyaml/event"

module Libyaml
  # Helpers shared by the specs.
  module SpecSupport
    # How collection styles are chosen (`--flow` of `run-emitter-test-suite`).
    enum Flow
      # Always block style.
      Off
      # Always flow style.
      On
      # Flow style for collections marked `{}` / `[]`.
      Keep
    end

    # Converts the text of a yaml-test-suite `test.event` file into events.
    #
    # The lines are interpreted exactly as `tests/run-emitter-test-suite.c`
    # of LibYAML does, including its quirks (the anchor is whatever follows
    # the first `&` / `*` of the line, the tag is whatever is between the
    # first `<` and the first `>`), with two exceptions: a `\0` escape does
    # not truncate the scalar value, and `\xHH` stands for a raw octet.
    #
    # *version_minor* (1 or 2) adds a `%YAML 1.x` directive to every
    # document (`--directive`).
    def self.parse_test_events(text : String, flow : Flow = Flow::Off,
                               version_minor : Int32? = nil) : Array(Event)
      version_directive = version_minor ? VersionDirective.new(1, version_minor) : nil
      events = [] of Event

      text.each_line do |line|
        events << if line.starts_with?("+STR")
          Event.stream_start(Encoding::UTF8)
        elsif line.starts_with?("-STR")
          Event.stream_end
        elsif line.starts_with?("+DOC")
          Event.document_start(version_directive, implicit: !rest_starts_with?(line, 4, " ---"))
        elsif line.starts_with?("-DOC")
          Event.document_end(implicit: !rest_starts_with?(line, 4, " ..."))
        elsif line.starts_with?("+MAP")
          style = MappingStyle::Block
          if flow.on? || (flow.keep? && rest_starts_with?(line, 5, "{}"))
            style = MappingStyle::Flow
          end
          Event.mapping_start(anchor(line, '&'), tag(line), false, style)
        elsif line.starts_with?("-MAP")
          Event.mapping_end
        elsif line.starts_with?("+SEQ")
          style = SequenceStyle::Block
          if flow.on? || (flow.keep? && rest_starts_with?(line, 5, "[]"))
            style = SequenceStyle::Flow
          end
          Event.sequence_start(anchor(line, '&'), tag(line), false, style)
        elsif line.starts_with?("-SEQ")
          Event.sequence_end
        elsif line.starts_with?("=VAL")
          value, style = value(line)
          tag = tag(line)
          implicit = tag.nil?
          Event.scalar(value, anchor(line, '&'), tag, implicit, implicit, style)
        elsif line.starts_with?("=ALI")
          Event.alias(anchor(line, '*') || "")
        else
          raise ArgumentError.new("Unknown event: '#{line}'")
        end
      end

      events
    end

    private def self.rest_starts_with?(line : String, offset : Int32, prefix : String) : Bool
      bytes = line.to_slice
      return false if bytes.size < offset + prefix.bytesize
      bytes[offset, prefix.bytesize] == prefix.to_slice
    end

    private def self.anchor(line : String, sigil : Char) : String?
      start = line.byte_index(sigil)
      return nil unless start
      start += 1
      stop = line.byte_index(' ', start) || line.bytesize
      line.byte_slice(start, stop - start)
    end

    private def self.tag(line : String) : String?
      start = line.byte_index('<')
      return nil unless start
      stop = line.byte_index('>')
      return nil unless stop
      raise ArgumentError.new("Malformed tag: '#{line}'") if stop < start
      line.byte_slice(start + 1, stop - start - 1)
    end

    private def self.value(line : String) : {String, ScalarStyle}
      bytes = line.to_slice
      start = nil
      style = ScalarStyle::Any

      c = 4
      while c < bytes.size
        if bytes[c] == 0x20
          style = case c + 1 < bytes.size ? bytes[c + 1].unsafe_chr : '\0'
                  when ':'  then ScalarStyle::Plain
                  when '\'' then ScalarStyle::SingleQuoted
                  when '"'  then ScalarStyle::DoubleQuoted
                  when '|'  then ScalarStyle::Literal
                  when '>'  then ScalarStyle::Folded
                  else
                    c += 1
                    next
                  end
          start = c + 2
          break
        end
        c += 1
      end
      raise ArgumentError.new("Missing value: '#{line}'") unless start

      value = String.build do |io|
        c = start
        while c < bytes.size
          byte = bytes[c]
          if byte == 0x5C # '\\'
            c += 1
            case c < bytes.size ? bytes[c].unsafe_chr : '\0'
            when '\\' then io.write_byte 0x5C_u8
            when '0'  then io.write_byte 0x00_u8
            when 'b'  then io.write_byte 0x08_u8
            when 'n'  then io.write_byte 0x0A_u8
            when 'r'  then io.write_byte 0x0D_u8
            when 't'  then io.write_byte 0x09_u8
            when 'x'
              # Extension (the C program aborts here): a raw octet.
              raise ArgumentError.new("Unknown escape: '#{line}'") if c + 2 >= bytes.size
              io.write_byte String.new(bytes[c + 1, 2]).to_u8(16)
              c += 2
            else
              raise ArgumentError.new("Unknown escape: '#{line}'")
            end
          else
            io.write_byte byte
          end
          c += 1
        end
      end

      {value, style}
    end
  end
end
