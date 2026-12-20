require "./spec_helper"

# Detailed reference outputs (events with marks, loaded documents and their
# dump, or the error) for every input of the YAML test suite, plus encoding
# and scanner edge cases prefixed with `x-`.
#
# `events` and `load` are the outputs of the C LibYAML 0.2.5. Where the port
# deliberately differs from the C library (YAML 1.2 instead of 1.1, and the
# bugs it fixes), the expected output is in a `*.fixed` file next to them.
private def reference(dir : Path, name : String) : Bytes
  fixed = dir / "#{name}.fixed"
  File.read(File.exists?(fixed) ? fixed : dir / name).to_slice
end

describe Libyaml::Parser do
  describe "#parse (reference outputs)" do
    fixture_dirs("parser").each do |dir|
      it dir.basename do
        actual = Libyaml::SpecSupport.dump_events(File.read(dir / "in.yaml").to_slice)
        expected = reference(dir, "events")
        String.new(actual).scrub.should eq(String.new(expected).scrub)
        actual.should eq(expected)
      end
    end
  end

  describe "#load and Emitter#dump (reference outputs)" do
    fixture_dirs("parser").each do |dir|
      it dir.basename do
        actual = Libyaml::SpecSupport.dump_documents(File.read(dir / "in.yaml").to_slice)
        expected = reference(dir, "load")
        String.new(actual).scrub.should eq(String.new(expected).scrub)
        actual.should eq(expected)
      end
    end
  end
end
