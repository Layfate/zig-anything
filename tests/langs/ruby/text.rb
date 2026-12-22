# Sample functions, the same in every language under tests/langs.

class EmptyInput < StandardError; end

# ASCII letters and digits in lower case; everything else becomes one dash.
def slugify(text)
  text.downcase(:ascii).gsub(/[^a-z0-9]+/, "-").gsub(/\A-|-\z/, "")
end

module Stats
  # @param xs [Array<Float>]
  def self.mean(xs)
    raise EmptyInput, "no values" if xs.empty?

    sum = 0.0
    xs.each { |x| sum += x }
    sum / xs.length
  end

  def self.scale(values, by = 2.0)
    values.map! { |x| x * by }
    nil
  end
end

def longest(words)
  words.reduce(nil) { |best, w| best.nil? || w.bytesize > best.bytesize ? w : best }
end

def palindrome?(text)
  puts "checking"
  text == text.reverse
end
