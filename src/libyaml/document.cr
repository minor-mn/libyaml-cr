module Libyaml
  # A node of a `Document`.
  #
  # Nodes do not reference each other directly: a collection holds the ids
  # of its children. A node id is the 1-based position of the node in
  # `Document#nodes`, exactly as in LibYAML.
  abstract class Node
    # The node tag.
    getter tag : String
    # The beginning of the node.
    getter start_mark : Mark
    # The end of the node.
    property end_mark : Mark

    def initialize(@tag : String, @start_mark : Mark = Mark.new, @end_mark : Mark = Mark.new)
    end
  end

  class ScalarNode < Node
    getter value : String
    getter style : ScalarStyle

    def initialize(tag : String, @value : String, @style : ScalarStyle = ScalarStyle::Any,
                   start_mark : Mark = Mark.new, end_mark : Mark = Mark.new)
      super(tag, start_mark, end_mark)
    end
  end

  class SequenceNode < Node
    # The ids of the sequence items.
    getter items : Array(Int32)
    getter style : SequenceStyle

    def initialize(tag : String, @style : SequenceStyle = SequenceStyle::Any,
                   start_mark : Mark = Mark.new, end_mark : Mark = Mark.new)
      super(tag, start_mark, end_mark)
      @items = [] of Int32
    end
  end

  # An element of a mapping node: the ids of the key and of the value.
  record NodePair, key : Int32, value : Int32

  class MappingNode < Node
    getter pairs : Array(NodePair)
    getter style : MappingStyle

    def initialize(tag : String, @style : MappingStyle = MappingStyle::Any,
                   start_mark : Mark = Mark.new, end_mark : Mark = Mark.new)
      super(tag, start_mark, end_mark)
      @pairs = [] of NodePair
    end
  end

  # A YAML document: a flat list of nodes, the first of which is the root.
  #
  # Produced by `Parser#load` and consumed by `Emitter#dump`.
  class Document
    # The document nodes. The id of a node is its index in this array plus one.
    getter nodes : Array(Node)
    property version_directive : VersionDirective?
    property tag_directives : Array(TagDirective)
    # Is the document start indicator implicit?
    property? start_implicit : Bool
    # Is the document end indicator implicit?
    property? end_implicit : Bool
    property start_mark : Mark
    property end_mark : Mark

    def initialize(@version_directive : VersionDirective? = nil,
                   @tag_directives : Array(TagDirective) = [] of TagDirective,
                   @start_implicit : Bool = true, @end_implicit : Bool = true)
      @nodes = [] of Node
      @start_mark = Mark.new
      @end_mark = Mark.new
    end

    # Returns the node with the given id, or `nil` if the id is out of range.
    def node(id : Int32) : Node?
      id > 0 ? @nodes[id - 1]? : nil
    end

    # Returns the root node, or `nil` if the document is empty.
    def root : Node?
      @nodes.first?
    end

    # Creates a scalar node and returns its id.
    def add_scalar(value : String, tag : String? = nil,
                   style : ScalarStyle = ScalarStyle::Any) : Int32
      check_utf8(value)
      add ScalarNode.new(checked_tag(tag, DEFAULT_SCALAR_TAG), value, style)
    end

    # Creates an empty sequence node and returns its id.
    def add_sequence(tag : String? = nil, style : SequenceStyle = SequenceStyle::Any) : Int32
      add SequenceNode.new(checked_tag(tag, DEFAULT_SEQUENCE_TAG), style)
    end

    # Creates an empty mapping node and returns its id.
    def add_mapping(tag : String? = nil, style : MappingStyle = MappingStyle::Any) : Int32
      add MappingNode.new(checked_tag(tag, DEFAULT_MAPPING_TAG), style)
    end

    # Adds the node *item* to the sequence node *sequence*.
    def append_sequence_item(sequence : Int32, item : Int32) : Nil
      node = node(sequence).as?(SequenceNode) || raise ArgumentError.new("node #{sequence} is not a sequence")
      raise ArgumentError.new("node #{item} does not exist") unless node(item)
      node.items << item
    end

    # Adds the pair *key*, *value* to the mapping node *mapping*.
    def append_mapping_pair(mapping : Int32, key : Int32, value : Int32) : Nil
      node = node(mapping).as?(MappingNode) || raise ArgumentError.new("node #{mapping} is not a mapping")
      raise ArgumentError.new("node #{key} does not exist") unless node(key)
      raise ArgumentError.new("node #{value} does not exist") unless node(value)
      node.pairs << NodePair.new(key, value)
    end

    private def add(node : Node) : Int32
      @nodes << node
      @nodes.size
    end

    private def checked_tag(tag : String?, default : String) : String
      tag ||= default
      check_utf8(tag)
      tag
    end

    private def check_utf8(value : String) : Nil
      raise ArgumentError.new("invalid UTF-8 string") unless value.valid_encoding?
    end
  end
end
