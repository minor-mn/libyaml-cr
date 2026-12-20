# libyaml (Crystal)

A pure Crystal port of [LibYAML](https://github.com/yaml/libyaml) 0.2.5:
scanner, parser, loader, emitter and dumper. It does not bind to the C
library and has no dependency (not even Crystal's `yaml` standard library,
which links against the C LibYAML).

It reads and writes **YAML 1.2.2**: all the cases of the
[YAML test suite](https://github.com/yaml/yaml-test-suite) pass (the valid
ones give the expected events, the invalid ones are rejected). JSON is
accepted as is.

The API, the tokens, the events, the marks, the error messages and the
emitter's output style are those of the C library. Where YAML 1.2 and
LibYAML (a YAML 1.1 implementation) disagree, the port follows YAML 1.2; see
[Differences from the C library](#differences-from-the-c-library).

This is the syntax layer only, as LibYAML: scalars are strings with a style
and an optional tag. Resolving them to booleans, numbers or null (the YAML
1.2 Core Schema) is left to the layer above.

## Installation

```yaml
dependencies:
  libyaml:
    github: <user>/libyaml-cr
```

```crystal
require "libyaml"
```

## Usage

### Events

```crystal
parser = Libyaml::Parser.new("a: [1, 2]\n") # String, Bytes or IO
parser.each_event do |event|
  case event.type
  when .scalar?         then puts event.value
  when .sequence_start? then puts "sequence (#{event.sequence_style})"
  end
end

events = Libyaml.parse(File.read("in.yaml"))

emitter = Libyaml::Emitter.new(STDOUT)
emitter.indent = 4
events.each { |event| emitter.emit(event) }
emitter.flush
```

`Libyaml::Event.stream_start`, `.document_start`, `.scalar`, `.sequence_start`,
... build events by hand, as the `yaml_*_event_initialize` functions do.

### Documents

```crystal
doc = Libyaml.load("a: &x [1, 2]\nb: *x\n").not_nil!
root = doc.root.as(Libyaml::MappingNode)
root.pairs.each do |pair|
  key = doc.node(pair.key).as(Libyaml::ScalarNode)
  puts key.value
end

doc = Libyaml::Document.new
seq = doc.add_sequence
doc.append_sequence_item(seq, doc.add_scalar("hello"))
puts Libyaml.dump(doc) # => "- hello\n"
```

As in LibYAML, the nodes of a document live in a flat array and refer to each
other by 1-based ids.

### Tokens

```crystal
parser = Libyaml::Parser.new(input)
while token = parser.scan
  p token.type
end
```

### Errors

Failures raise a subclass of `Libyaml::Error` (`ReaderError`, `ScannerError`,
`ParserError`, `ComposerError`, `EmitterError`, `WriterError`) carrying the
`problem`, `problem_mark`, `context` and `context_mark` of LibYAML.

## Mapping from the C API

| C | Crystal |
|---|---|
| `yaml_parser_set_input_*`, `yaml_parser_set_encoding` | `Parser.new(input, encoding)` |
| `yaml_parser_scan` / `_parse` / `_load` | `Parser#scan` / `#parse` / `#load` (`nil` at the end of the stream) |
| `yaml_emitter_set_output*` | `Emitter.new(io)` |
| `yaml_emitter_set_encoding` / `_canonical` / `_indent` / `_width` / `_unicode` / `_break` | `Emitter#encoding=` / `#canonical=` / `#indent=` / `#width=` / `#unicode=` / `#line_break=` |
| `yaml_emitter_emit` / `_flush` | `Emitter#emit` / `#flush` |
| `yaml_emitter_open` / `_close` / `_dump` | `Emitter#open` / `#close` / `#dump` |
| `yaml_*_event_initialize` | `Event.stream_start`, `Event.scalar`, ... |
| `yaml_document_*` | `Document` |
| error codes and `parser->problem` ... | exceptions |

## Differences from the C library

API:

- Errors are exceptions. After an error `Parser#scan`, `#parse` and `#load`
  return `nil`.
- `Emitter#dump` does not destroy the document.
- Memory-related limits and errors (`YAML_MEMORY_ERROR`) do not exist.
- Strings handed to the emitter must be valid UTF-8 (`EmitterError` otherwise;
  the C library rejects them when the event is created). Surrogates and code
  points above U+10FFFF, which the C library lets through, are rejected too.

Bugs of LibYAML 0.2.5 that are fixed here (so the behaviour differs):

- Parser: an empty key in a flow sequence (`[?]`, `[? : v]`, `[? , a]`) is
  accepted, and `[? ] ]` is rejected. The C library does the opposite.
- Scanner: URI escapes in a tag must decode to valid UTF-8 (no overlong
  forms, surrogates or out-of-range code points).
- Scanner and emitter: a NUL in a tag (`%00`) is kept and written back as
  `%00`. The C library cuts the tag there. A NUL in an anchor or a tag handle
  is an `EmitterError`.
- Emitter: `,`, `[` and `]` are URI-escaped in shorthand tags (`!!a%2Cb`).
  The C library writes them as is, which breaks the tag inside a flow
  collection.
- Emitter: the more-indented lines of a folded scalar (lines starting with a
  space) are not wrapped. The C library wraps them, which changes the value.
- Emitter: an event that failed is dropped instead of failing again on every
  later `#emit`.
- Emitter: `width = -1` (unlimited) also works after the stream is started.
- Dumper: documents are walked iteratively, and a node id that does not
  exist is an `EmitterError`.
- Scanner: nested flow collections are scanned in linear time (the C library
  is quadratic in the nesting depth). The tokens are the same.

YAML 1.2 (LibYAML implements YAML 1.1 and accepts or rejects these
differently):

- Line breaks are CR and LF only. NEL, LS and PS (U+0085, U+2028, U+2029)
  are ordinary characters on input, and the emitter always escapes them
  (`\N`, `\L`, `\P` in a double-quoted scalar), so the output reads the
  same under YAML 1.1 and 1.2.
- `%YAML 1.x` is accepted for any `x` (LibYAML: 1.1 and 1.2 only), by the
  parser and the emitter. Reserved directives (`%FOO ...`) are ignored
  instead of rejected.
- A directive must follow a document ended by `...`, and a bare document
  may follow `...` without `---`. Only a comment may follow `...` on its
  line.
- Flow collections: `:` needs no space after a quoted scalar or a flow
  collection (`{"a":1}`); `:`, `?` and `-` start a plain scalar unless
  followed by white space or a flow indicator (`[:x, ?y]`); a `:` inside a
  plain scalar is not an error (`{a:b}` is the scalar `a:b`); the implicit
  keys of a flow mapping may span lines; keys may be empty (`{: a}`,
  `: a` in a block mapping).
- Anchors and aliases are made of any characters but white space and flow
  indicators (`&a:b!`). Note that `*a: b` is therefore the alias `a:`, not a
  mapping.
- Tabs separate tokens anywhere (`a:\tb`, `-\ta`), but cannot indent a block
  collection (`-\t- a`, a key after a tab at the start of a line). LibYAML
  rejects most tabs in the block context.
- `#` starts a comment only at the start of a line or after white space
  (`"a"# b` is rejected).
- Indentation: the lines of a flow collection and the continuation lines
  of a quoted scalar must be indented more than the enclosing block
  collection (a closing `]` or `}` is tolerated at any column).
- Block scalars: a top level one may have no indentation; a leading empty
  line cannot have more spaces than the first text line; the end of the
  stream ends the last line like a line break (`|\n a` is `a\n`, as the
  test suite expects; LibYAML gives `a`).

## Tests
## Tests

```sh
crystal spec
```

`spec/fixtures` holds the inputs of the
[YAML test suite](https://github.com/yaml/yaml-test-suite) (MIT license) and
a set of encoding and scanner edge cases.

- `spec/yaml_test_suite_spec.cr` checks YAML 1.2 conformance against the
  expected events of the test suite (`test.event`, or `error` for the
  inputs that must be rejected).
- The fixture specs compare the detailed output (events with marks, loaded
  documents, emitted text under several emitter settings, or the error)
  with the output of the C LibYAML 0.2.5 (`events`, `load`, `*.out`). Where
  the port deliberately differs, the expected output is in a `*.fixed` file
  next to the output of the C library. The C programs that produced the
  reference outputs are in `spec/reference`.

## License

MIT, the same as LibYAML. See `LICENSE`.
