# A third opinion on tests/yaml/conformance.tsv and whole documents, from Ruby's psych, which is libyaml and reads YAML 1.1: its `yes` and `no` are
# flags, `012` is ten, `1_000` a thousand, `1:30` ninety, a date a date, and `0o17` text. Run as `ruby cross.rb conformance.tsv conformance.expect
# FILE...`: it reads each case and file, and says where that differs from what `conform.slop` made of it, which is the line in conformance.expect.
# A case with a fifth column, where the YAML 1.2 reader differs, or a sixth, where a YAML 1.1 one does, is left out.
#
# Its other use is on what `conform rewrite` writes, which has no such columns: whatever `import std/yaml` writes has to read back the same here too,
# as it quotes what YAML 1.1 would read as another type.
require "date"
require "json"
require "psych"

cases_path, expect_path, *files = ARGV

def unescaped(text)
  out = +"".b
  at = 0
  chars = text.chars
  while at < chars.length
    c = chars[at]
    if c != "\\"
      out << c.b
      at += 1
    elsif chars[at + 1] == "x"
      out << (chars[at + 2] + chars[at + 3]).to_i(16).chr
      at += 4
    else
      out << { "n" => "\n", "r" => "\r", "t" => "\t", "\\" => "\\" }[chars[at + 1]]
      at += 2
    end
  end
  out.force_encoding("UTF-8")
end

# A document as something to compare: what JSON has, and the name of a number it hasn't.
def plain(value)
  case value
  when Float
    return { "!!float" => ".nan" } if value.nan?
    return { "!!float" => value > 0 ? ".inf" : "-.inf" } if value.infinite?
    value
  when Array then value.map { |item| plain(item) }
  when Hash then value.to_h { |key, item| [key.is_a?(String) ? key : key.inspect, plain(item)] }
  when Symbol then ":#{value}"
  when Date, Time then { "!!timestamp" => value.to_s }
  else value
  end
end

# Each document as plain data: nothing but dates, times and symbols is made of any tag.
def theirs(text)
  Psych.parse_stream(text).children.map do |document|
    loader = Psych::ClassLoader::Restricted.new(%w[Date Time Symbol], [])
    plain(Psych::Visitors::ToRuby.new(Psych::ScalarScanner.new(loader), loader).accept(document))
  end
rescue Psych::Exception, ArgumentError, RangeError
  nil
rescue SystemStackError
  ["a list or a map that holds itself"]
end

def same(a, b)
  return a == b || (a - b).abs <= 1e-9 * a.abs if a.is_a?(Numeric) && b.is_a?(Numeric)
  # YAML 1.1 wants a point in a number with an exponent, so `1e3` is text to it, and it's the same number.
  return Float(b, exception: false) == a.to_f if a.is_a?(Numeric) && b.is_a?(String) && b.match?(/\A-?\d+(\.\d+)?[eE][-+]?\d+\z/)
  return a.length == b.length && a.each_index.all? { |i| same(a[i], b[i]) } if a.is_a?(Array) && b.is_a?(Array)
  return a.length == b.length && a.all? { |key, item| b.key?(key) && same(item, b[key]) } if a.is_a?(Hash) && b.is_a?(Hash)
  a == b
end

expected = {}
File.foreach(expect_path, chomp: true) do |line|
  colon = line.index(": ")
  expected[line[0...colon]] = line[(colon + 2)..] if colon
end

counts = { read: 0, refused: 0, skipped: 0, differ: 0 }
compare = lambda do |name, text|
  ours = expected[name]
  if ours.nil?
    puts "#{name}: isn't in #{expect_path}"
    counts[:differ] += 1
    next
  end
  said = theirs(text)
  if said.nil? && !ours.start_with?("ok ")
    counts[:refused] += 1
  elsif !said.nil? && ours.start_with?("ok ") && same(JSON.parse(ours[3..]), said)
    counts[:read] += 1
  else
    counts[:differ] += 1
    puts "#{name}: DIFFERS\n  ours:   #{ours}\n  theirs: #{said.nil? ? 'invalid' : 'ok ' + JSON.generate(said)}"
  end
end

File.foreach(cases_path, chomp: true) do |line|
  next if line.empty? || line.start_with?("#")
  cells = line.split("\t", -1)
  if cells.drop(4).any? { |cell| !cell.empty? }
    counts[:skipped] += 1
    next
  end
  compare.call(cells[1], unescaped(cells[3]))
end
files.each { |file| compare.call(File.basename(file), File.read(file, encoding: "UTF-8")) }
puts "#{counts[:read]} read as the same documents, #{counts[:refused]} refused by both, #{counts[:skipped]} left out as known differences, #{counts[:differ]} differ"
exit(counts[:differ].positive? ? 1 : 0)
