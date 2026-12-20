module Libyaml
  enum TokenType
    StreamStart
    StreamEnd
    VersionDirective
    TagDirective
    DocumentStart
    DocumentEnd
    BlockSequenceStart
    BlockMappingStart
    BlockEnd
    FlowSequenceStart
    FlowSequenceEnd
    FlowMappingStart
    FlowMappingEnd
    BlockEntry
    FlowEntry
    Key
    Value
    Alias
    Anchor
    Tag
    Scalar
  end

  # A token produced by `Parser#scan`.
  struct Token
    getter type : TokenType
    getter start_mark : Mark
    getter end_mark : Mark

    # The alias name (`Alias`), the anchor name (`Anchor`) or the scalar
    # value (`Scalar`).
    getter value : String?
    # The tag handle (`Tag`, `TagDirective`).
    getter handle : String?
    # The tag suffix (`Tag`).
    getter suffix : String?
    # The tag prefix (`TagDirective`).
    getter prefix : String?
    # The scalar style (`Scalar`).
    getter style : ScalarStyle
    # The stream encoding (`StreamStart`).
    getter encoding : Encoding
    # The major version number (`VersionDirective`).
    getter major : Int32
    # The minor version number (`VersionDirective`).
    getter minor : Int32

    def initialize(@type : TokenType, @start_mark : Mark, @end_mark : Mark, *,
                   @value : String? = nil, @handle : String? = nil,
                   @suffix : String? = nil, @prefix : String? = nil,
                   @style : ScalarStyle = ScalarStyle::Any,
                   @encoding : Encoding = Encoding::Any,
                   @major : Int32 = 0, @minor : Int32 = 0)
    end
  end
end
