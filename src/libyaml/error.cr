module Libyaml
  # Base class of every error raised by the library.
  #
  # `problem` / `problem_mark` describe what went wrong and where;
  # `context` / `context_mark` describe what was being processed.
  class Error < Exception
    getter problem : String
    getter problem_mark : Mark?
    getter context : String?
    getter context_mark : Mark?

    def initialize(@problem : String, @problem_mark : Mark? = nil,
                   @context : String? = nil, @context_mark : Mark? = nil,
                   cause : Exception? = nil)
      super(build_message, cause)
    end

    private def build_message : String
      String.build do |io|
        if context = @context
          io << context
          if mark = @context_mark
            io << " at line " << mark.line + 1 << ", column " << mark.column + 1
          end
          io << ": "
        end
        io << @problem
        if mark = @problem_mark
          io << " at line " << mark.line + 1 << ", column " << mark.column + 1
        end
      end
    end
  end

  # Cannot read or decode the input stream.
  class ReaderError < Error
    # The byte offset about which the problem occurred.
    getter offset : Int64
    # The problematic value (`-1` is none).
    getter value : Int32

    def initialize(problem : String, @offset : Int64, @value : Int32 = -1)
      super(problem)
    end

    private def build_message : String
      if @value == -1
        "#{@problem} at byte offset #{@offset}"
      else
        "#{@problem}: ##{@value.to_s(16).upcase} at byte offset #{@offset}"
      end
    end
  end

  # Cannot scan the input stream.
  class ScannerError < Error
  end

  # Cannot parse the input stream.
  class ParserError < Error
  end

  # Cannot compose a YAML document.
  class ComposerError < Error
  end

  # Cannot write to the output stream.
  class WriterError < Error
  end

  # Cannot emit a YAML stream.
  class EmitterError < Error
  end
end
