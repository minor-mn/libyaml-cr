module Libyaml
  enum EventType
    StreamStart
    StreamEnd
    DocumentStart
    DocumentEnd
    Alias
    Scalar
    SequenceStart
    SequenceEnd
    MappingStart
    MappingEnd
  end

  # An event produced by `Parser#parse` and consumed by `Emitter#emit`.
  struct Event
    getter type : EventType
    getter start_mark : Mark
    getter end_mark : Mark

    # The document encoding (`StreamStart`).
    getter encoding : Encoding
    # The version directive (`DocumentStart`).
    getter version_directive : VersionDirective?
    @tag_directives : Array(TagDirective)?
    # Is the document start/end indicator, or the tag of a sequence or a
    # mapping, implicit? (`DocumentStart`, `DocumentEnd`, `SequenceStart`,
    # `MappingStart`)
    getter? implicit : Bool
    # The anchor (`Alias`, `Scalar`, `SequenceStart`, `MappingStart`).
    getter anchor : String?
    # The tag (`Scalar`, `SequenceStart`, `MappingStart`).
    getter tag : String?
    # The scalar value (`Scalar`).
    getter value : String?
    # Is the tag optional for the plain style? (`Scalar`)
    getter? plain_implicit : Bool
    # Is the tag optional for any non-plain style? (`Scalar`)
    getter? quoted_implicit : Bool
    getter scalar_style : ScalarStyle
    getter sequence_style : SequenceStyle
    getter mapping_style : MappingStyle

    def initialize(@type : EventType, @start_mark : Mark = Mark.new, @end_mark : Mark = Mark.new, *,
                   @encoding : Encoding = Encoding::Any,
                   @version_directive : VersionDirective? = nil,
                   @tag_directives : Array(TagDirective)? = nil,
                   @implicit : Bool = false,
                   @anchor : String? = nil, @tag : String? = nil, @value : String? = nil,
                   @plain_implicit : Bool = false, @quoted_implicit : Bool = false,
                   @scalar_style : ScalarStyle = ScalarStyle::Any,
                   @sequence_style : SequenceStyle = SequenceStyle::Any,
                   @mapping_style : MappingStyle = MappingStyle::Any)
    end

    # The tag directives (`DocumentStart`).
    def tag_directives : Array(TagDirective)
      @tag_directives || [] of TagDirective
    end

    def self.stream_start(encoding : Encoding = Encoding::Any,
                          start_mark : Mark = Mark.new, end_mark : Mark = Mark.new) : Event
      new(EventType::StreamStart, start_mark, end_mark, encoding: encoding)
    end

    def self.stream_end(start_mark : Mark = Mark.new, end_mark : Mark = Mark.new) : Event
      new(EventType::StreamEnd, start_mark, end_mark)
    end

    # The *implicit* argument is considered as a stylistic parameter and may
    # be ignored by the emitter.
    def self.document_start(version_directive : VersionDirective? = nil,
                            tag_directives : Array(TagDirective)? = nil,
                            implicit : Bool = true,
                            start_mark : Mark = Mark.new, end_mark : Mark = Mark.new) : Event
      new(EventType::DocumentStart, start_mark, end_mark,
        version_directive: version_directive, tag_directives: tag_directives, implicit: implicit)
    end

    def self.document_end(implicit : Bool = true,
                          start_mark : Mark = Mark.new, end_mark : Mark = Mark.new) : Event
      new(EventType::DocumentEnd, start_mark, end_mark, implicit: implicit)
    end

    def self.alias(anchor : String,
                   start_mark : Mark = Mark.new, end_mark : Mark = Mark.new) : Event
      new(EventType::Alias, start_mark, end_mark, anchor: anchor)
    end

    # Either the *tag* attribute or one of the *plain_implicit* and
    # *quoted_implicit* flags must be set.
    def self.scalar(value : String, anchor : String? = nil, tag : String? = nil,
                    plain_implicit : Bool = true, quoted_implicit : Bool = true,
                    style : ScalarStyle = ScalarStyle::Any,
                    start_mark : Mark = Mark.new, end_mark : Mark = Mark.new) : Event
      new(EventType::Scalar, start_mark, end_mark, anchor: anchor, tag: tag, value: value,
        plain_implicit: plain_implicit, quoted_implicit: quoted_implicit, scalar_style: style)
    end

    # Either the *tag* attribute or the *implicit* flag must be set.
    def self.sequence_start(anchor : String? = nil, tag : String? = nil, implicit : Bool = true,
                            style : SequenceStyle = SequenceStyle::Any,
                            start_mark : Mark = Mark.new, end_mark : Mark = Mark.new) : Event
      new(EventType::SequenceStart, start_mark, end_mark, anchor: anchor, tag: tag,
        implicit: implicit, sequence_style: style)
    end

    def self.sequence_end(start_mark : Mark = Mark.new, end_mark : Mark = Mark.new) : Event
      new(EventType::SequenceEnd, start_mark, end_mark)
    end

    # Either the *tag* attribute or the *implicit* flag must be set.
    def self.mapping_start(anchor : String? = nil, tag : String? = nil, implicit : Bool = true,
                           style : MappingStyle = MappingStyle::Any,
                           start_mark : Mark = Mark.new, end_mark : Mark = Mark.new) : Event
      new(EventType::MappingStart, start_mark, end_mark, anchor: anchor, tag: tag,
        implicit: implicit, mapping_style: style)
    end

    def self.mapping_end(start_mark : Mark = Mark.new, end_mark : Mark = Mark.new) : Event
      new(EventType::MappingEnd, start_mark, end_mark)
    end
  end
end
