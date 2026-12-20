require "./spec_helper"

# Conformance with YAML 1.2: every case of the YAML test suite
# (https://github.com/yaml/yaml-test-suite) must produce the expected events,
# or be rejected when the suite says it is invalid.
describe "YAML test suite" do
  fixture_dirs("parser").each do |dir|
    next unless File.exists?(dir / "test.event")

    it dir.basename do
      actual = Libyaml::SpecSupport.suite_events(File.read(dir / "in.yaml").to_slice)
      if File.exists?(dir / "error")
        actual.should be_nil
      else
        actual.should eq(File.read(dir / "test.event"))
      end
    end
  end
end
