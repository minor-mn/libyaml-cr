# A pure Crystal port of LibYAML 0.2.5.
#
# The library has no dependency on the C libyaml (nor on Crystal's `yaml`
# standard library, which binds to it).
module Libyaml
  VERSION = "0.1.0"

  # The version of the C library this port tracks.
  LIBYAML_VERSION = "0.2.5"

  # Parses *input* and returns all the events of the stream.
  def self.parse(input : String | Bytes | IO, encoding : Encoding = Encoding::Any) : Array(Event)
    events = [] of Event
    Parser.new(input, encoding).each_event { |event| events << event }
    events
  end

  # Loads the first document of *input*, or `nil` if the stream is empty.
  def self.load(input : String | Bytes | IO, encoding : Encoding = Encoding::Any) : Document?
    Parser.new(input, encoding).load
  end

  # Loads all the documents of *input*.
  def self.load_all(input : String | Bytes | IO, encoding : Encoding = Encoding::Any) : Array(Document)
    documents = [] of Document
    Parser.new(input, encoding).each_document { |document| documents << document }
    documents
  end

  # Writes the YAML stream made of *events* to *io*.
  #
  # The block, if given, receives the emitter before any event is emitted,
  # so that it can be configured.
  def self.emit(events : Enumerable(Event), io : IO) : Nil
    emit(events, io) { }
  end

  # :ditto:
  def self.emit(events : Enumerable(Event), io : IO, & : Emitter ->) : Nil
    emitter = Emitter.new(io)
    yield emitter
    events.each { |event| emitter.emit(event) }
    emitter.flush
  end

  # Returns the YAML stream made of *events* as a string (UTF-8 only).
  def self.emit(events : Enumerable(Event)) : String
    String.build { |io| emit(events, io) }
  end

  # Writes *documents* to *io* as a YAML stream.
  def self.dump(documents : Document | Enumerable(Document), io : IO) : Nil
    dump(documents, io) { }
  end

  # :ditto:
  def self.dump(documents : Document | Enumerable(Document), io : IO, & : Emitter ->) : Nil
    emitter = Emitter.new(io)
    yield emitter
    emitter.open
    case documents
    in Document   then emitter.dump(documents)
    in Enumerable then documents.each { |document| emitter.dump(document) }
    end
    emitter.close
    emitter.flush
  end

  # Returns *documents* as a YAML stream (UTF-8 only).
  def self.dump(documents : Document | Enumerable(Document)) : String
    String.build { |io| dump(documents, io) }
  end
end

require "./libyaml/types"
require "./libyaml/error"
require "./libyaml/token"
require "./libyaml/event"
require "./libyaml/document"
require "./libyaml/parser"
require "./libyaml/reader"
require "./libyaml/scanner"
require "./libyaml/loader"
require "./libyaml/emitter"
require "./libyaml/writer"
require "./libyaml/dumper"
require "./libyaml/json"
