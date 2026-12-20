# Reference programs

The C programs used to produce the reference outputs in `spec/fixtures`.
They are not part of the library or of the specs; they are kept so that the
fixtures can be regenerated. Build them against the sources of LibYAML 0.2.5
(`c_emit.c` includes `src/yaml_private.h`, adjust the include path):

- `cparse.c` — `cparse FILE`: events with marks, or the error
  (`spec/fixtures/parser/*/events`).
- `cload.c` — `cload FILE`: nodes of every loaded document followed by the
  document as written by `yaml_emitter_dump` (`spec/fixtures/parser/*/load`).
- `c_emit.c` — `c_emit [options] FILE`: emits a `test.event` file
  (`spec/fixtures/emitter/*/<config>.out`, and `.err` when it fails). The
  options of each `<config>` are listed in `spec/emitter_fixtures_spec.cr`.
