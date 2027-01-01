class AdvisoryMatcher
  WIDTH = 8

  attr_reader :identifiers

  def initialize(identifiers)
    @identifiers = identifiers.freeze
    @short = []
    @suffixes = {}
    identifiers.each_with_index do |identifier, index|
      if identifier.bytesize < WIDTH
        @short << index
      else
        # CVEs share prefixes. Index the last eight bytes as a single integer.
        suffix = identifier.unpack1('Q<', offset: identifier.bytesize - WIDTH)
        (@suffixes[suffix] ||= []) << index
      end
    end
  end

  def matches(text)
    hits = {}
    unless @suffixes.empty?
      0.upto(text.bytesize - WIDTH) do |offset|
        suffix = text.unpack1('Q<', offset: offset)
        hits[suffix] = @suffixes[suffix] if @suffixes.key?(suffix)
      end
    end
    (@short + hits.values.flatten(1)).sort.filter_map do |index|
      identifier = @identifiers[index]
      identifier if text.include?(identifier)
    end
  end
end
