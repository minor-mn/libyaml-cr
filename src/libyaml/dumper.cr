module Libyaml
  class Emitter
    private class AnchorData
      # The number of references.
      property references = 0
      # The anchor id.
      property anchor = 0
      # If the node has been emitted?
      property? serialized = false
    end

    # Has the stream been started by `#open` (or `#dump`)?
    getter? opened : Bool = false
    # Has the stream been finished by `#close`?
    getter? closed : Bool = false
    @last_anchor_id = 0

    # Starts a YAML stream.
    #
    # This method should be used in conjunction with `#dump` and `#close`.
    def open : Nil
      raise EmitterError.new("emitter is already opened") if @opened

      emit Event.stream_start(Encoding::Any)
      @opened = true
    end

    # Finishes a YAML stream.
    #
    # This method should be used in conjunction with `#open` and `#dump`.
    def close : Nil
      raise EmitterError.new("emitter is not opened") unless @opened
      return if @closed

      emit Event.stream_end
      @closed = true
    end

    # Emits a YAML document.
    #
    # The stream is opened automatically if needed. Dumping an empty
    # document (one without nodes) closes the stream.
    def dump(document : Document) : Nil
      open unless @opened

      if document.nodes.empty?
        close
        return
      end

      anchors = Array(AnchorData).new(document.nodes.size) { AnchorData.new }
      @last_anchor_id = 0

      begin
        emit Event.document_start(document.version_directive, document.tag_directives,
          document.start_implicit?)

        anchor_nodes(document, anchors)
        dump_nodes(document, anchors)

        emit Event.document_end(document.end_implicit?)
      ensure
        @last_anchor_id = 0
      end
    end

    # The id of the child number *position* of a collection node (the keys
    # and the values of a mapping alternate), or `nil` if there is none.
    private def child_at(node : Node, position : Int32) : Int32?
      case node
      when SequenceNode
        node.items[position]?
      when MappingNode
        if pair = node.pairs[position // 2]?
          position.even? ? pair.key : pair.value
        end
      end
    end

    # Walks the document depth first from the root. *enter* is called for
    # every reference to a node and tells whether to descend into it;
    # *leave* is called once all the children of a node have been visited.
    #
    # The C library does this recursively; an explicit stack keeps deeply
    # nested documents from overflowing the call stack.
    private def walk(document : Document, enter : Int32 -> Bool, leave : Int32 ->) : Nil
      stack = [] of {Int32, Int32}
      stack << {1, 0} if enter.call(1)

      until stack.empty?
        index, position = stack.last
        if child = child_at(document.nodes[index - 1], position)
          stack[-1] = {index, position + 1}
          stack << {child, 0} if enter.call(child)
        else
          stack.pop
          leave.call(index)
        end
      end
    end

    # Checks the references of the nodes and assigns the anchor ids if needed.
    private def anchor_nodes(document : Document, anchors : Array(AnchorData)) : Nil
      enter = ->(index : Int32) do
        unless 1 <= index <= anchors.size
          raise EmitterError.new("document refers to a nonexistent node (id #{index})")
        end

        data = anchors[index - 1]
        data.references += 1
        data.anchor = (@last_anchor_id += 1) if data.references == 2
        data.references == 1 && !document.nodes[index - 1].is_a?(ScalarNode)
      end

      walk(document, enter, ->(index : Int32) { })
    end

    # Generates a textual representation for an anchor.
    private def generate_anchor(anchor_id : Int32) : String
      "id%03d" % anchor_id
    end

    # Serializes the nodes.
    private def dump_nodes(document : Document, anchors : Array(AnchorData)) : Nil
      enter = ->(index : Int32) do
        node = document.nodes[index - 1]
        data = anchors[index - 1]
        anchor = data.anchor != 0 ? generate_anchor(data.anchor) : nil

        if data.serialized?
          emit Event.alias(anchor.not_nil!)
          false
        else
          data.serialized = true

          case node
          when ScalarNode
            implicit = node.tag == DEFAULT_SCALAR_TAG
            emit Event.scalar(node.value, anchor, node.tag, implicit, implicit, node.style)
            false
          when SequenceNode
            emit Event.sequence_start(anchor, node.tag, node.tag == DEFAULT_SEQUENCE_TAG, node.style)
            true
          when MappingNode
            emit Event.mapping_start(anchor, node.tag, node.tag == DEFAULT_MAPPING_TAG, node.style)
            true
          else
            false
          end
        end
      end

      leave = ->(index : Int32) do
        if document.nodes[index - 1].is_a?(SequenceNode)
          emit Event.sequence_end
        else
          emit Event.mapping_end
        end
      end

      walk(document, enter, leave)
    end
  end
end
