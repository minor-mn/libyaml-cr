require "spec"
require "../src/libyaml"
require "./support/*"

FIXTURES = Path[__DIR__] / "fixtures"

def fixture_dirs(kind : String) : Array(Path)
  Dir.children(FIXTURES / kind).sort.map { |name| FIXTURES / kind / name }
end
