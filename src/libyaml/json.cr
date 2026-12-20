require "json"

module Libyaml
  # Converts a YAML stream or `Document` into `JSON::Any` / JSON using the
  # YAML 1.2.2 Core Schema.
  module JsonConverter
    DEFAULT_MAX_NODES = 100_000
    DEFAULT_MAX_DEPTH =     128

    private NULL_VALUES  = {"", "null", "Null", "NULL", "~"}
    private TRUE_VALUES  = {"true", "True", "TRUE"}
    private FALSE_VALUES = {"false", "False", "FALSE"}

    private DEC_INT_REGEX = /\A[-+]?[0-9]+\z/
    private OCT_INT_REGEX = /\A0o[0-7]+\z/
    private HEX_INT_REGEX = /\A0x[0-9a-fA-F]+\z/
    private FLOAT_REGEX   = /\A[-+]?(?:\.[0-9]+|[0-9]+(?:\.[0-9]*)?)(?:[eE][-+]?[0-9]+)?\z/

    private class Frame
      getter anchor : String?
      getter array : Array(JSON::Any)?
      getter hash : Hash(String, JSON::Any)?
      property pending_key : String?

      def initialize(@anchor : String?, @array : Array(JSON::Any)? = nil, @hash : Hash(String, JSON::Any)? = nil)
        @pending_key = nil
      end

      def mapping? : Bool
        !@hash.nil?
      end
    end

    # Parses the first document of *input* from its event stream so that
    # explicit `!!str` tags are preserved accurately and duplicate anchors
    # behave consistently with Crystal's `YAML.parse`.
    def self.to_json_any(
      input : String | Bytes | IO,
      encoding : Encoding = Encoding::Any,
      max_nodes : Int32 = DEFAULT_MAX_NODES,
      max_depth : Int32 = DEFAULT_MAX_DEPTH,
    ) : JSON::Any
      parser = Parser.new(input, encoding)
      anchors = {} of String => JSON::Any
      frames = [] of Frame
      root : JSON::Any = JSON::Any.new(nil)
      done = false
      nodes = 0

      push_value = ->(value : JSON::Any, anchor : String?) do
        anchors[anchor] = value if anchor
        if frame = frames.last?
          if arr = frame.array
            arr << value
          elsif h = frame.hash
            if key = frame.pending_key
              h[key] = value
              frame.pending_key = nil
            else
              frame.pending_key = key_to_string(value)
            end
          end
        else
          root = value
        end
      end

      count_node = ->(delta : Int32) do
        nodes += delta
        raise Error.new("YAML expanded node count exceeded limit") if nodes > max_nodes
      end

      while !done && (event = parser.parse)
        case event.type
        when .stream_start?, .document_start?
          next
        when .document_end?, .stream_end?
          done = true
        when .scalar?
          count_node.call(1)
          value = resolve_scalar_event(event)
          push_value.call(value, event.anchor)
        when .alias?
          name = event.anchor || raise ComposerError.new("missing alias name", event.start_mark)
          target = anchors[name]? || raise ComposerError.new("found undefined alias", event.start_mark)
          count_node.call(count_json_nodes(target, max_nodes - nodes))
          push_value.call(target, nil)
        when .sequence_start?
          raise Error.new("YAML nesting depth exceeded limit (#{max_depth})") if frames.size >= max_depth
          count_node.call(1)
          frames << Frame.new(event.anchor, array: [] of JSON::Any)
        when .sequence_end?
          frame = frames.pop
          push_value.call(JSON::Any.new(frame.array.not_nil!), frame.anchor)
        when .mapping_start?
          raise Error.new("YAML nesting depth exceeded limit (#{max_depth})") if frames.size >= max_depth
          count_node.call(1)
          frames << Frame.new(event.anchor, hash: {} of String => JSON::Any)
        when .mapping_end?
          frame = frames.pop
          push_value.call(JSON::Any.new(frame.hash.not_nil!), frame.anchor)
        end
      end

      root
    end

    def self.to_json(
      input : String | Bytes | IO,
      encoding : Encoding = Encoding::Any,
      max_nodes : Int32 = DEFAULT_MAX_NODES,
      max_depth : Int32 = DEFAULT_MAX_DEPTH,
    ) : String
      to_json_any(input, encoding: encoding, max_nodes: max_nodes, max_depth: max_depth).to_json
    end

    def self.to_json_any(
      document : Document?,
      max_nodes : Int32 = DEFAULT_MAX_NODES,
      max_depth : Int32 = DEFAULT_MAX_DEPTH,
    ) : JSON::Any
      return JSON::Any.new(nil) unless document && !document.nodes.empty?

      visiting = Set(Int32).new
      remaining = max_nodes
      convert_node(document, 1, visiting, pointerof(remaining), 0, max_depth)
    end

    def self.to_json(
      document : Document?,
      max_nodes : Int32 = DEFAULT_MAX_NODES,
      max_depth : Int32 = DEFAULT_MAX_DEPTH,
    ) : String
      to_json_any(document, max_nodes: max_nodes, max_depth: max_depth).to_json
    end

    private def self.count_json_nodes(any : JSON::Any, budget : Int32) : Int32
      count = 0
      stack = [any]
      while current = stack.pop?
        count += 1
        raise Error.new("YAML expanded node count exceeded limit") if count > budget
        case raw = current.raw
        when Array(JSON::Any)
          stack.concat(raw)
        when Hash(String, JSON::Any)
          raw.each_value { |v| stack << v }
        end
      end
      count
    end

    private def self.convert_node(
      document : Document,
      node_id : Int32,
      visiting : Set(Int32),
      remaining : Pointer(Int32),
      depth : Int32,
      max_depth : Int32,
    ) : JSON::Any
      raise Error.new("YAML nesting depth exceeded limit (#{max_depth})") if depth > max_depth
      raise Error.new("YAML expanded node count exceeded limit") if remaining.value <= 0
      raise Error.new("YAML contains a cyclic alias reference") if visiting.includes?(node_id)

      node = document.node(node_id) || raise Error.new("YAML document refers to a nonexistent node (id #{node_id})")
      remaining.value -= 1

      case node
      when ScalarNode
        resolve_scalar(node.value, node.tag, node.style, plain_implicit: node.style.plain? && node.tag == STR_TAG)
      when SequenceNode
        visiting.add(node_id)
        begin
          items = Array(JSON::Any).new(node.items.size)
          node.items.each do |item_id|
            items << convert_node(document, item_id, visiting, remaining, depth + 1, max_depth)
          end
          JSON::Any.new(items)
        ensure
          visiting.delete(node_id)
        end
      when MappingNode
        visiting.add(node_id)
        begin
          hash = Hash(String, JSON::Any).new
          node.pairs.each do |pair|
            key_any = convert_node(document, pair.key, visiting, remaining, depth + 1, max_depth)
            key_str = key_to_string(key_any)
            hash[key_str] = convert_node(document, pair.value, visiting, remaining, depth + 1, max_depth)
          end
          JSON::Any.new(hash)
        ensure
          visiting.delete(node_id)
        end
      else
        raise Error.new("unsupported YAML node type")
      end
    end

    private def self.key_to_string(key : JSON::Any) : String
      raw = key.raw
      case raw
      when String then raw
      when Nil    then ""
      else             raw.to_s
      end
    end

    private def self.resolve_scalar_event(event : Event) : JSON::Any
      resolve_scalar(event.value || "", event.tag, event.scalar_style, event.plain_implicit?)
    end

    # Resolves a scalar according to the YAML 1.2.2 Core Schema.
    private def self.resolve_scalar(
      value : String,
      tag : String?,
      style : ScalarStyle,
      plain_implicit : Bool,
    ) : JSON::Any
      if style.plain? && (plain_implicit || tag.nil? || tag == "?")
        return resolve_plain(value)
      end

      case tag
      when NULL_TAG
        JSON::Any.new(NULL_VALUES.includes?(value) ? nil : value)
      when BOOL_TAG
        return JSON::Any.new(true) if TRUE_VALUES.includes?(value)
        return JSON::Any.new(false) if FALSE_VALUES.includes?(value)
        JSON::Any.new(value)
      when INT_TAG
        if n = parse_int(value)
          JSON::Any.new(n)
        else
          JSON::Any.new(value)
        end
      when FLOAT_TAG
        if f = parse_float(value)
          JSON::Any.new(f)
        else
          JSON::Any.new(value)
        end
      else
        JSON::Any.new(value)
      end
    end

    private def self.resolve_plain(value : String) : JSON::Any
      return JSON::Any.new(nil) if NULL_VALUES.includes?(value)
      return JSON::Any.new(true) if TRUE_VALUES.includes?(value)
      return JSON::Any.new(false) if FALSE_VALUES.includes?(value)
      if n = parse_int(value)
        return JSON::Any.new(n)
      end
      if f = parse_float(value)
        return JSON::Any.new(f)
      end
      JSON::Any.new(value)
    end

    private def self.parse_int(value : String) : Int64?
      if value.matches?(DEC_INT_REGEX)
        value.to_i64?(base: 10)
      elsif value.matches?(OCT_INT_REGEX)
        value[2..].to_i64?(base: 8)
      elsif value.matches?(HEX_INT_REGEX)
        value[2..].to_i64?(base: 16)
      end
    end

    private def self.parse_float(value : String) : Float64?
      return nil unless value.matches?(FLOAT_REGEX)
      f = value.to_f64?
      return nil unless f && f.finite?
      f
    end
  end

  # Parses *input* with YAML 1.2.2 Core Schema resolution and returns a `JSON::Any`.
  def self.to_json_any(
    input : String | Bytes | IO,
    encoding : Encoding = Encoding::Any,
    max_nodes : Int32 = JsonConverter::DEFAULT_MAX_NODES,
    max_depth : Int32 = JsonConverter::DEFAULT_MAX_DEPTH,
  ) : JSON::Any
    JsonConverter.to_json_any(input, encoding: encoding, max_nodes: max_nodes, max_depth: max_depth)
  end

  # Parses *input* with YAML 1.2.2 Core Schema resolution and returns a JSON string.
  def self.to_json(
    input : String | Bytes | IO,
    encoding : Encoding = Encoding::Any,
    max_nodes : Int32 = JsonConverter::DEFAULT_MAX_NODES,
    max_depth : Int32 = JsonConverter::DEFAULT_MAX_DEPTH,
  ) : String
    JsonConverter.to_json(input, encoding: encoding, max_nodes: max_nodes, max_depth: max_depth)
  end
end
