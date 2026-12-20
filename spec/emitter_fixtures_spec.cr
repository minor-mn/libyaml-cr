require "./spec_helper"

private alias Flow = Libyaml::SpecSupport::Flow

private record EmitterConfig, name : String, flow : Flow, setup : Libyaml::Emitter ->

private CONFIGS = [
  EmitterConfig.new("default", Flow::Off, ->(e : Libyaml::Emitter) { }),
  EmitterConfig.new("canonical", Flow::Off, ->(e : Libyaml::Emitter) { e.canonical = true }),
  EmitterConfig.new("unicode", Flow::Off, ->(e : Libyaml::Emitter) { e.unicode = true }),
  EmitterConfig.new("indent4-width20", Flow::Off, ->(e : Libyaml::Emitter) { e.indent = 4; e.width = 20 }),
  EmitterConfig.new("crln", Flow::Off, ->(e : Libyaml::Emitter) { e.line_break = Libyaml::LineBreak::CRLN }),
  EmitterConfig.new("utf16le", Flow::Off, ->(e : Libyaml::Emitter) { e.encoding = Libyaml::Encoding::UTF16LE }),
  EmitterConfig.new("utf16be-unicode", Flow::Off, ->(e : Libyaml::Emitter) { e.encoding = Libyaml::Encoding::UTF16BE; e.unicode = true }),
  EmitterConfig.new("flow-keep", Flow::Keep, ->(e : Libyaml::Emitter) { }),
  EmitterConfig.new("flow-on-width-unlimited", Flow::On, ->(e : Libyaml::Emitter) { e.width = -1 }),
]

# The event streams of the YAML test suite must be emitted byte for byte as
# the C LibYAML 0.2.5 emits them (or fail with the same error), under
# several emitter settings.
describe Libyaml::Emitter do
  describe "#emit (reference outputs of the C library)" do
    fixture_dirs("emitter").each do |dir|
      it dir.basename do
        text = File.read(dir / "test.event")
        CONFIGS.each do |config|
          events = Libyaml::SpecSupport.parse_test_events(text, config.flow)
          io = IO::Memory.new
          emitter = Libyaml::Emitter.new(io)
          config.setup.call(emitter)
          error = ""
          begin
            events.each { |event| emitter.emit(event) }
          rescue ex : Libyaml::EmitterError
            error = "Emitter error: #{ex.problem}\n"
          end

          expected_error = File.exists?(dir / "#{config.name}.err") ? File.read(dir / "#{config.name}.err") : ""
          error.should eq(expected_error), "error mismatch for #{config.name}"
          expected = File.read(dir / "#{config.name}.out").to_slice
          unless io.to_slice == expected
            fail "output mismatch for #{config.name}:\n#{String.new(io.to_slice).scrub.inspect}\nexpected:\n#{String.new(expected).scrub.inspect}"
          end
        end
      end
    end
  end
end
