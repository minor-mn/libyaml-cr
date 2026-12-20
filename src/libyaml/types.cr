module Libyaml
  # The stream encoding.
  enum Encoding
    # Let the parser choose the encoding.
    Any
    UTF8
    # UTF-16-LE with BOM.
    UTF16LE
    # UTF-16-BE with BOM.
    UTF16BE
  end

  # Line break types.
  enum LineBreak
    # Let the emitter choose the break type.
    Any
    # Use CR for line breaks (Mac style).
    CR
    # Use LN for line breaks (Unix style).
    LN
    # Use CR LN for line breaks (DOS style).
    CRLN
  end

  enum ScalarStyle
    # Let the emitter choose the style.
    Any
    Plain
    SingleQuoted
    DoubleQuoted
    Literal
    Folded
  end

  enum SequenceStyle
    # Let the emitter choose the style.
    Any
    Block
    Flow
  end

  enum MappingStyle
    # Let the emitter choose the style.
    Any
    Block
    Flow
  end

  # A position in the input stream. All fields are zero based; `index` and
  # `column` count characters, not bytes.
  record Mark, index : Int32 = 0, line : Int32 = 0, column : Int32 = 0

  # The `%YAML` directive data.
  record VersionDirective, major : Int32, minor : Int32

  # The `%TAG` directive data.
  record TagDirective, handle : String, prefix : String

  # The tag `!!null` with the only possible value: `null`.
  NULL_TAG = "tag:yaml.org,2002:null"
  # The tag `!!bool` with the values: `true` and `false`.
  BOOL_TAG = "tag:yaml.org,2002:bool"
  # The tag `!!str` for string values.
  STR_TAG = "tag:yaml.org,2002:str"
  # The tag `!!int` for integer values.
  INT_TAG = "tag:yaml.org,2002:int"
  # The tag `!!float` for float values.
  FLOAT_TAG = "tag:yaml.org,2002:float"
  # The tag `!!timestamp` for date and time values.
  TIMESTAMP_TAG = "tag:yaml.org,2002:timestamp"
  # The tag `!!seq` is used to denote sequences.
  SEQ_TAG = "tag:yaml.org,2002:seq"
  # The tag `!!map` is used to denote mapping.
  MAP_TAG = "tag:yaml.org,2002:map"

  DEFAULT_SCALAR_TAG   = STR_TAG
  DEFAULT_SEQUENCE_TAG = SEQ_TAG
  DEFAULT_MAPPING_TAG  = MAP_TAG
end
