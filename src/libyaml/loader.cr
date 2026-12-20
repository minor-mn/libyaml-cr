module Libyaml
  class Parser
    private record AliasData, index : Int32, mark : Mark

    # Parses the input stream and produces the next YAML document.
    #
    # Returns `nil` when the end of the stream is reached.
    #
    # Raises `ReaderError`, `ScannerError`, `ParserError` or `ComposerError`.
    def load : Document?
      # No documents after an error.
      return nil if @parse_failed

      unless @stream_start_produced
        event = parse
        return nil unless event
        raise "BUG: STREAM-START is expected" unless event.type.stream_start?
      end

      return nil if @stream_end_produced

      event = parse
      return nil if event.nil? || event.type.stream_end?
      raise "BUG: DOCUMENT-START is expected" unless event.type.document_start?

      document = Document.new(event.version_directive, event.tag_directives.dup, event.implicit?)
      document.start_mark = event.start_mark

      begin
        load_nodes(document)
      rescue ex : Error
        @parse_failed = true
        raise ex
      end
      document
    end

    # Yields every remaining document of the stream.
    def each_document(& : Document ->) : Nil
      while document = load
        yield document
      end
    end

    # Composes a node tree.
    private def load_nodes(document : Document) : Nil
      aliases = {} of String => AliasData
      # The ids of the collections being composed.
      ctx = [] of Int32

      loop do
        event = parse || raise "BUG: unexpected end of events"

        case event.type
        when .alias?          then load_alias(document, aliases, ctx, event)
        when .scalar?         then load_scalar(document, aliases, ctx, event)
        when .sequence_start? then load_sequence(document, aliases, ctx, event)
        when .mapping_start?  then load_mapping(document, aliases, ctx, event)
        when .sequence_end?, .mapping_end?
          document.nodes[ctx.pop - 1].end_mark = event.end_mark
        when .document_end?
          document.end_implicit = event.implicit?
          document.end_mark = event.end_mark
          break
        else
          raise "BUG: unexpected event #{event.type}"
        end
      end
    end

    # Adds an anchor.
    private def register_anchor(document, aliases, index : Int32, anchor : String?) : Nil
      return unless anchor

      mark = document.nodes[index - 1].start_mark
      if existing = aliases[anchor]?
        raise ComposerError.new("second occurrence", mark,
          "found duplicate anchor; first occurrence", existing.mark)
      end
      aliases[anchor] = AliasData.new(index, mark)
    end

    # Composes a node into its parent in the tree.
    private def load_node_add(document, ctx : Array(Int32), index : Int32) : Nil
      # This is the root node, there's no tree to add it to.
      return if ctx.empty?

      case parent = document.nodes[ctx.last - 1]
      when SequenceNode
        parent.items << index
      when MappingNode
        pairs = parent.pairs
        if (last = pairs.last?) && last.key != 0 && last.value == 0
          pairs[-1] = NodePair.new(last.key, index)
        else
          pairs << NodePair.new(index, 0)
        end
      else
        raise "BUG: the parent node is not a collection"
      end
    end

    # Composes a node corresponding to an alias.
    private def load_alias(document, aliases, ctx, event : Event) : Nil
      if data = aliases[event.anchor.not_nil!]?
        load_node_add(document, ctx, data.index)
      else
        raise ComposerError.new("found undefined alias", event.start_mark)
      end
    end

    private def node_tag(tag : String?, default : String) : String
      tag.nil? || tag == "!" ? default : tag
    end

    # Composes a scalar node.
    private def load_scalar(document, aliases, ctx, event : Event) : Nil
      document.nodes << ScalarNode.new(node_tag(event.tag, DEFAULT_SCALAR_TAG), event.value.not_nil!,
        event.scalar_style, event.start_mark, event.end_mark)
      index = document.nodes.size
      register_anchor(document, aliases, index, event.anchor)
      load_node_add(document, ctx, index)
    end

    # Composes a sequence node.
    private def load_sequence(document, aliases, ctx, event : Event) : Nil
      document.nodes << SequenceNode.new(node_tag(event.tag, DEFAULT_SEQUENCE_TAG),
        event.sequence_style, event.start_mark, event.end_mark)
      index = document.nodes.size
      register_anchor(document, aliases, index, event.anchor)
      load_node_add(document, ctx, index)
      ctx << index
    end

    # Composes a mapping node.
    private def load_mapping(document, aliases, ctx, event : Event) : Nil
      document.nodes << MappingNode.new(node_tag(event.tag, DEFAULT_MAPPING_TAG),
        event.mapping_style, event.start_mark, event.end_mark)
      index = document.nodes.size
      register_anchor(document, aliases, index, event.anchor)
      load_node_add(document, ctx, index)
      ctx << index
    end
  end
end
